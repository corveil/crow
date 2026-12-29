// The ACP translator (crow#2041) by itself: ids, repeats, text in blocks, tool
// calls as they add up, subagents, usage, and its limits.

import test from 'node:test';
import assert from 'node:assert/strict';
import { MAX_HELD_EVENTS, MAX_KEPT_SESSIONS, MAX_REMEMBERED, contentText, createAcpTranslator, failureOf, readToolCall } from './acp-events.mjs';
import { AcpError } from './acp-client.mjs';
import { MAX_TOOL_ITEM_BYTES } from './runtime-events.mjs';
import { mockProfile } from './fixtures/acp/profiles.mjs';
import { contractErrors } from './fixtures/acp/harness.mjs';
import { SESSION_ID, fakeClock } from './fixtures/harness.mjs';

/** Facts a test sends as a notification of its own. */
const facts = (more) => mockProfile({ read: (method, p) => (method === '_facts' ? p.facts : []), tool: (call) => (call.name === 'task' ? { kind: 'task' } : {}), ...more });

function make({ profile = facts(), ...more } = {}) {
  const events = [];
  const logs = [];
  const clock = fakeClock();
  const tr = createAcpTranslator({ profile, sessionId: SESSION_ID, emit: (e) => events.push(e), clock, log: (l) => logs.push(l), ...more });
  let n = 0;
  const t = {
    tr, events, logs, clock,
    up: (update, session = 's1', params = {}) => tr.event('session/update', { sessionId: session, update, ...params }),
    say: (text, more2 = {}, session) => t.up({ sessionUpdate: 'agent_message_chunk', content: { type: 'text', text }, ...more2 }, session),
    think: (text) => t.up({ sessionUpdate: 'agent_thought_chunk', content: { type: 'text', text } }),
    call: (id, more2 = {}, session) => t.up({ sessionUpdate: 'tool_call', toolCallId: id, title: id, kind: 'execute', status: 'in_progress', ...more2 }, session),
    change: (id, more2 = {}, session) => t.up({ sessionUpdate: 'tool_call_update', toolCallId: id, ...more2 }, session),
    fact: (...list) => tr.event('_facts', { sessionId: 's1', facts: list }),
    open: () => { n += 1; tr.openTurn(tr.userMessage({ commandId: `m${n}`, text: `ask ${n}`, images: [], delivery: 'start' }), `m${n}`); },
    ofType: (type) => events.filter((e) => e.type === type).map((e) => e.payload),
    get rows() { const m = new Map(); for (const e of events) if (e.type === 'item.upserted') m.set(e.payload.item_id, e.payload); return Array.from(m.values()); },
    row: (id) => t.rows.find((r) => r.item_id === id || r.item_id.endsWith(`:${id}`)),
    valid: () => assert.deepEqual(events.map(contractErrors).filter(Boolean), []),
  };
  tr.sessionStarted({ conversationId: 's1', cwd: '/work', fresh: true });
  return t;
}
const text = (s) => [{ type: 'content', content: { type: 'text', text: s } }];

test('text and reasoning: a block for each stretch, streamed, with the reader\'s text and the row the same', () => {
  const t = make();
  t.open();
  t.think('hm '); t.think('ok');
  t.say('a'); t.say('b');
  t.call('c1');
  t.say('c');
  t.clock.advance(1000);
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  assert.deepEqual(t.rows.slice(1).map((r) => [r.item_id, r.kind, r.text]), [
    ['item:mock:s1:m1#reasoning1', 'reasoning', 'hm ok'], ['item:mock:s1:m1#text2', 'assistant_message', 'ab'], ['item:mock:s1:c1', 'tool_call', undefined],
    ['item:mock:s1:m1#text3', 'assistant_message', 'c'],
  ]);
  assert.deepEqual(t.ofType('item.delta').map((d) => [d.stream, d.text]), [['thinking', 'hm ok'], ['text', 'ab'], ['text', 'c']]);
  t.valid();
});

test('a message the agent names keeps its row across a call, and a repeat after its turn changes nothing', () => {
  const t = make();
  t.open();
  t.say('one ', { messageId: 'M 1' });
  t.call('c1');
  t.say('two', { messageId: 'M 1' });
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  assert.equal(t.row('M%201#text').text, 'one two');
  assert.equal(t.row('M%201#text').status, 'completed');
  const before = t.events.length;
  t.say('two', { messageId: 'M 1' });
  t.call('c1', { title: 'other' });
  t.change('c1', { status: 'completed' });
  t.clock.advance(1000);
  t.tr.flushAll();
  assert.equal(t.events.length, before);
  t.valid();
});

test('what comes twice lands once: calls, their ends, plans and numbered updates', () => {
  const t = make({ profile: facts({ eventId: (p) => p.n }) });
  t.open();
  const twice = (f) => { f(); f(); };
  twice(() => t.call('c1', { rawInput: { command: 'ls' } }));
  twice(() => t.change('c1', { status: 'completed', content: text('out') }));
  twice(() => t.call('c1', { rawInput: { command: 'ls' } }));
  twice(() => t.change('c1', { status: 'in_progress' }));
  twice(() => t.up({ sessionUpdate: 'plan', entries: [{ content: 'x', status: 'pending' }] }));
  twice(() => t.up({ sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'hi' } }, 's1', { n: 'e1' }));
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  assert.deepEqual(t.rows.slice(1).map((r) => [r.kind, r.status, r.output_text || r.text || '']), [['tool_call', 'completed', 'out'], ['todo_list', 'running', ''], ['assistant_message', 'completed', 'hi']]);
  assert.equal(t.events.filter((e) => e.type === 'item.upserted' && e.payload.item_id.endsWith(':c1')).length, 2);
  t.valid();
});

test('a call as its updates add up: input, kind, paths, output, and how it ended', () => {
  const t = make();
  t.open();
  t.call('r', { kind: 'read', status: 'pending', content: text('Reads it'), locations: [{ path: 'src/a.js' }] });
  assert.equal(t.row('r').output_text, undefined);
  t.change('r', { status: 'completed', rawOutput: 'file text', content: [] });
  assert.deepEqual([t.row('r').tool_kind, t.row('r').input.file_path, t.row('r').output_text], ['file_read', '/work/src/a.js', 'file text']);
  t.call('o', { kind: 'think', rawInput: 'words' });
  t.change('o', { status: 'failed', rawOutput: { why: 'no' } });
  assert.deepEqual([t.row('o').tool_kind, t.row('o').input, t.row('o').output_text, t.row('o').status, t.row('o').is_error], ['other', { input: 'words' }, '{"why":"no"}', 'failed', true]);
  // The first update can be the only one.
  t.change('late', { title: 'Late', kind: 'fetch', status: 'completed' });
  assert.deepEqual([t.row('late').tool_name, t.row('late').tool_kind, t.row('late').status], ['Late', 'web', 'completed']);
  t.change('', { status: 'completed' });
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  t.valid();
});

test('an exit code that isn\'t 0 is a failure; a call cut by the turn\'s end is interrupted', () => {
  const t = make({ profile: facts({ tool: (c) => ({ exitCode: c.rawOutput && c.rawOutput.code }) }) });
  t.open();
  t.call('bad'); t.change('bad', { status: 'completed', content: text('boom'), rawOutput: { code: 2 } });
  t.call('cut', { content: text('half'), rawOutput: { code: 0 } });
  t.tr.interruptRequested();
  t.tr.promptAnswered({ stopReason: 'cancelled' });
  assert.deepEqual([t.row('bad').status, t.row('bad').result], ['failed', { type: 'command', exit_code: 2 }]);
  assert.deepEqual([t.row('cut').status, t.row('cut').result], ['interrupted', { type: 'command', stdout: 'half', stderr: '', interrupted: true }]);
  assert.deepEqual(t.ofType('notice'), []);
  t.valid();
});

test('long input, output and files are cut to the contract\'s limits', () => {
  const t = make();
  const big = 'x'.repeat(2_000_000);
  t.open();
  t.call('c', { rawInput: { command: big } });
  t.change('c', { status: 'completed', content: text(big) });
  t.call('f', { kind: 'edit', status: 'completed', content: [{ type: 'diff', path: '/work/f', oldText: big, newText: `${big}${big}` }] });
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  assert.equal(t.row('c').input_truncated, true);
  assert.equal(t.row('c').output_truncated, true);
  assert.equal(t.row('f').result.diff_unavailable, true);
  assert.ok(t.events.every((e) => JSON.stringify(e).length <= MAX_TOOL_ITEM_BYTES));
  t.valid();
});

test('subagents: linked by the call named, by the only one running, or when it ends', () => {
  const t = make();
  t.open();
  // Before anything says whose it is, its updates wait.
  t.say('early', {}, 'k1');
  assert.equal(t.rows.length, 1);
  t.call('t1', { name: 'task' });
  t.fact({ type: 'subagent', session: 'k1' });
  t.clock.advance(1000);
  const [early] = t.ofType('item.delta');
  assert.deepEqual([early.item_id, early.parent_item_id, early.text], ['item:mock:k1:subagent#text1', 'item:mock:s1:t1', 'early']);
  // Two more at once: neither is guessed.
  t.call('t2', { name: 'task' }); t.call('t3', { name: 'task' });
  t.fact({ type: 'subagent', session: 'k2' }, { type: 'subagent', session: 'k3', call: 't3' });
  t.call('x', { title: 'in k2' }, 'k2'); t.call('x', { title: 'in k3' }, 'k3');
  assert.deepEqual(t.rows.filter((r) => /^in /.test(r.tool_name || '')).map((r) => [r.item_id, r.parent_item_id]), [['item:mock:k3:x', 'item:mock:s1:t3']]);
  t.fact({ type: 'subagent', session: 'k2', call: 't2' });
  assert.equal(t.rows.at(-1).parent_item_id, 'item:mock:s1:t2');
  // Its end ends what it left open, and not the turn.
  t.fact({ type: 'subagent_ended', session: 'k3', status: 'completed' });
  assert.equal(t.row('k3:x').status, 'interrupted');
  t.change('t2', { status: 'completed' });
  assert.equal(t.row('k2:x').status, 'interrupted');
  assert.ok(t.tr.openTurnId);
  // A subagent's plan, mode and usage aren't the session's.
  t.up({ sessionUpdate: 'usage_update', used: 5, size: 10 }, 'k1');
  assert.equal(t.ofType('usage.updated').length, 0);
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  t.tr.agentGone();
  assert.deepEqual(t.tr.held, { items: 0, coalescing: 0, streams: 0, requests: 0, children: 0, unclaimed: 0 });
  t.valid();
});

test('what nothing claims is bounded, and named when it is dropped', () => {
  const t = make();
  t.open();
  for (let i = 0; i < MAX_HELD_EVENTS + 10; i += 1) t.say('x', {}, 'ghost');
  assert.equal(t.logs.filter((l) => /ghost/.test(l)).length, 1);
  for (let i = 0; i < MAX_KEPT_SESSIONS + 10; i += 1) t.say('x', {}, `g${i}`);
  assert.equal(t.tr.held.unclaimed, MAX_KEPT_SESSIONS);
  for (let i = 0; i < MAX_KEPT_SESSIONS + 10; i += 1) t.fact({ type: 'subagent', session: `h${i}` });
  assert.ok(t.tr.held.children <= MAX_KEPT_SESSIONS + 1);
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  assert.deepEqual([t.tr.held.children, t.tr.held.unclaimed], [0, 0]);
  assert.equal(t.rows.length, 1);
  assert.equal(t.ofType('notice').length, 1);
});

test('the view says when a subagent\'s rows were left out, in the turn they belong to', () => {
  const t = make();
  t.open();
  t.call('t1', { name: 'task' }); t.call('t2', { name: 'task' });
  t.fact({ type: 'subagent', session: 'k1' }, { type: 'subagent', session: 'k2' });
  t.say('one', {}, 'k1'); t.say('two', {}, 'k2');
  const turn = t.tr.openTurnId;
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  assert.deepEqual(t.ofType('notice'), [{
    level: 'warning', code: 'subagent_rows_left_out', turn_id: turn,
    text: 'Some of what Mock\'s subagents did isn\'t shown: Mock didn\'t say in time which call started them.',
  }]);
  assert.deepEqual(t.events.slice(-2).map((e) => e.type), ['notice', 'turn.completed']);
  // One with nothing to show, and the next turn, say nothing.
  t.open();
  t.fact({ type: 'subagent', session: 'k3' });
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  assert.equal(t.ofType('notice').length, 1);
  t.valid();
});

test('ended rows remembered are bounded', () => {
  const t = make();
  t.open();
  for (let i = 0; i < MAX_REMEMBERED + 50; i += 1) t.call(`c${i}`, { status: 'completed' });
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  assert.equal(t.tr.held.items, 0);
  const before = t.events.length;
  t.change(`c${MAX_REMEMBERED + 49}`, { status: 'failed' });
  assert.equal(t.events.length, before);
});

test('what comes between turns goes under the last one, whole; before the first there is no place', () => {
  const t = make();
  t.say('hello'); t.call('c0');
  t.clock.advance(1000);
  assert.equal(t.rows.length, 0);
  t.open();
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  t.say('by the way');
  t.clock.advance(1000);
  assert.deepEqual([t.rows.at(-1).text, t.rows.at(-1).status, t.rows.at(-1).turn_id], ['by the way', 'completed', 'turn:mock:m1']);
  assert.equal(t.ofType('item.delta').length, 0);
  t.open();
  assert.equal(t.tr.held.streams, 0);
  t.valid();
});

test('context and cost: the sum the agent gives becomes each turn\'s own', () => {
  const t = make();
  const usage = (used, amount, currency = 'USD') => t.up({ sessionUpdate: 'usage_update', used, size: 1000, cost: { amount, currency } });
  t.open(); usage(10, 0.5); usage(10, 0.5);
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  t.open(); usage(20, 0.75); usage(20, 9, 'credits');
  t.tr.promptAnswered({ stopReason: 'end_turn' });
  assert.deepEqual(t.ofType('turn.completed').map((p) => p.cost_usd), [0.5, 0.25]);
  assert.deepEqual(t.ofType('usage.updated').map((p) => p.context), [{ used_tokens: 10, window_tokens: 1000 }, { used_tokens: 20, window_tokens: 1000 }]);
  // A resumed session's sum isn't its next turn's cost.
  const r = make();
  r.tr.agentGone();
  const resumed = createAcpTranslator({ profile: facts(), sessionId: SESSION_ID, emit: (e) => r.events.push(e), clock: r.clock });
  resumed.sessionStarted({ conversationId: 's9' });
  resumed.openTurn(null, 'm');
  resumed.event('session/update', { sessionId: 's9', update: { sessionUpdate: 'usage_update', used: 1, size: 2, cost: { amount: 7, currency: 'USD' } } });
  resumed.promptAnswered({ stopReason: 'end_turn' });
  assert.equal(r.ofType('turn.completed').at(-1).cost_usd, undefined);
  t.valid();
});

test('notices, from ACP and from the profile', () => {
  const t = make();
  t.up({ sessionUpdate: 'notice', severity: 'warning', title: 'Low disk', description: 'Authorization: Bearer TESTTESTTESTTESTTESTTEST' });
  t.up({ sessionUpdate: 'compaction_update', compactionId: 'c', status: 'failed', error: 'too short' });
  t.fact({ type: 'notice', level: 'loud', code: 'api_retry', text: 'Again' }, { type: 'compacted' }, { type: 'context', used: 5 }, { type: 'later' });
  assert.deepEqual(t.ofType('notice').map((n) => [n.level, n.code]), [['warning', 'agent_notice'], ['warning', 'compact_failed'], ['info', 'api_retry'], ['info', 'compacted']]);
  assert.doesNotMatch(JSON.stringify(t.events), /TESTTESTTEST/);
  assert.deepEqual(t.ofType('usage.updated'), [{ context: { used_tokens: 5 } }]);
  t.valid();
});

test('damaged updates change nothing and throw nothing', () => {
  const t = make();
  t.open();
  const before = t.events.length;
  for (const p of [null, 7, {}, { sessionId: 's1' }, { sessionId: 's1', update: null }, { sessionId: 's1', update: {} }, { sessionId: 's1', update: { sessionUpdate: 'agent_message_chunk' } },
    { sessionId: 's1', update: { sessionUpdate: 'tool_call' } }, { sessionId: 's1', update: { sessionUpdate: 'config_option_update' } }]) t.tr.event('session/update', p);
  assert.equal(t.events.length, before);
  t.up({ sessionUpdate: 'plan', entries: 'x' });
  t.call('c', { content: 'x', locations: [null], rawInput: null });
  t.tr.promptAnswered(null);
  t.valid();
});

test('text that isn\'t text is named', () => {
  assert.deepEqual([{ type: 'image' }, { type: 'audio' }, { type: 'resource_link', name: 'a', uri: 'u' }, { type: 'resource', resource: { uri: 'u' } }, { type: 'resource', resource: { text: 't' } }, { type: 'odd' }, null].map(contentText),
    ['[image]', '[audio]', '[a](u)', '[u]', 't', '', '']);
  assert.equal(readToolCall(mockProfile(), {}).name, 'tool');
});

test('failures: by status, and by what became of the request', () => {
  assert.deepEqual([429, 401, 403, 500, 400, null].map((status) => failureOf({ status }).class), ['usage_limit', 'permission_error', 'permission_error', 'provider_error', 'validation_error', 'unknown']);
  const t = make();
  for (const e of [new AcpError('rpc', 'm', { code: -32000, rpcText: 'auth' }), new AcpError('rpc', 'm', { code: -1, rpcText: 'odd' }), new AcpError('transport', 'pipe broke')]) { t.open(); t.tr.promptFailed(e); }
  assert.deepEqual(t.ofType('turn.completed').map((p) => [p.failure.class, p.failure.message]), [['permission_error', 'Mock isn\'t signed in. Run `mock login`.'], ['unknown', 'odd'], ['transport_error', 'pipe broke']]);
  t.valid();
});

test('request ids don\'t repeat when a new process counts from 0 again, or an agent uses one twice', () => {
  const t = make();
  t.open();
  const desc = { kind: 'permission', session: 's1', nativeId: 0, offered: ['accept'] };
  const a = t.tr.requestOpened(desc);
  t.tr.agentGone();
  t.clock.advance(5);
  t.tr.sessionStarted({ conversationId: 's1', cwd: '/work' });
  const b = t.tr.requestOpened(desc);
  const again = t.tr.requestOpened(desc);
  assert.equal(new Set([a, b, again].map((r) => r.request_id)).size, 3);
  assert.equal(t.tr.requestResolved(a.request_id, { status: 'cancelled' }), false);
  assert.equal(t.ofType('session.started').length, 1, 'the same session says nothing new');
  t.valid();
});
