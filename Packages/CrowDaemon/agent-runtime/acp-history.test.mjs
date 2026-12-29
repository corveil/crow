// An ACP session's earlier turns (crow#2041), from the replay of
// `session/load`: how they split, what is left out, and the import through
// the bridge and the runner.

import test from 'node:test';
import assert from 'node:assert/strict';
import { briefBlock, createReplay, replayTurns, translateReplay } from './acp-history.mjs';
import { contractErrors, startBridge } from './fixtures/acp/harness.mjs';
import { mockProfile } from './fixtures/acp/profiles.mjs';
import { SESSION_ID } from './fixtures/harness.mjs';
import { ACP_BRIEF } from './question-brief.mjs';

const NOW = Date.parse('2026-12-29T12:00:00Z');
const user = (text, more = {}) => ({ sessionUpdate: 'user_message_chunk', content: { type: 'text', text }, ...more });
const agent = (text, more = {}) => ({ sessionUpdate: 'agent_message_chunk', content: { type: 'text', text }, ...more });
const tool = (id, more = {}) => ({ sessionUpdate: 'tool_call', toolCallId: id, title: id, kind: 'execute', status: 'completed', ...more });

function recorded(updates, more) {
  const replay = createReplay(more);
  for (const u of updates) replay.add('session/update', { sessionId: 's1', update: u });
  return replay;
}
function translate(updates, { profile = mockProfile(), replay = recorded(updates), ...more } = {}) {
  const h = translateReplay({ profile, sessionId: SESSION_ID, conversationId: 's1', cwd: '/work', replay, now: NOW, ...more });
  assert.deepEqual(h.events.map(contractErrors).filter(Boolean), []);
  assert.deepEqual(h.events.map((e) => e.runner_seq), h.events.map((_, i) => i + 1));
  return h;
}
const asked = (h) => h.events.filter((e) => e.payload.kind === 'user_message').map((e) => e.payload.text);

test('each of the operator\'s messages begins a turn; a message in pieces is one', () => {
  const h = translate([agent('before'), user('one '), user('more'), agent('a'), tool('c1'), agent('b'), user('two'), agent('c')]);
  assert.deepEqual(asked(h), ['one more', 'two']);
  assert.deepEqual([h.turnsShown, h.turnsTotal, h.partial], [2, 2, false]);
  assert.deepEqual(h.events.filter((e) => e.payload.kind === 'assistant_message').map((e) => e.payload.text), ['a', 'b', 'c'], 'and each row is there once');
  assert.ok(h.events.filter((e) => e.type.startsWith('turn.')).every((e) => e.payload.imported === true && e.payload.status === 'completed'));
  assert.equal(h.events.filter((e) => e.type === 'item.delta' || e.type === 'session.started').length, 0);
});

test('two messages with their own ids are two turns, also with nothing between', () => {
  assert.deepEqual(asked(translate([user('one', { messageId: 'a' }), user('two', { messageId: 'b' })])), ['one', 'two']);
});

test('Crow\'s brief isn\'t the operator\'s words, as a block of its own or joined to the text', () => {
  assert.deepEqual(asked(translate([{ ...user(''), content: briefBlock(ACP_BRIEF) }, user('do it'), agent('ok'), user(`${briefBlock('x').text}\nagain`)])), ['do it', 'again']);
});

test('how a turn ended, and when, if the profile can tell', () => {
  const profile = mockProfile({ timeOf: (p) => p.update.at, read: (m, p) => (p.update.cut ? [{ type: 'turn_ended', status: 'interrupted' }] : []) });
  const h = translate([user('one', { at: NOW - 5000 }), agent('a', { at: NOW - 4000 }), user('two', { at: NOW - 6000 }), agent('b', { at: NOW + 9000, cut: true })], { profile });
  assert.deepEqual(h.events.filter((e) => e.type === 'turn.completed').map((e) => e.payload.status), ['completed', 'interrupted']);
  assert.deepEqual([h.events[0].at, h.events.at(-1).at], ['2026-12-29T11:59:55.000Z', '2026-12-29T12:00:00.000Z']);
  for (let i = 1; i < h.events.length; i += 1) assert.ok(h.events[i].at >= h.events[i - 1].at);
  assert.equal(translate([user('x')]).events[0].at, '2026-12-29T12:00:00.000Z', 'with no times, now');
});

test('over the limits, the newest whole turns stay, and a notice comes first', () => {
  const many = Array.from({ length: 10 }, (_, i) => [user(`q${i}`), agent(`a${i}`)]).flat();
  const h = translate(many, { maxEvents: 9 });
  assert.deepEqual(asked(h), ['q8', 'q9']);
  assert.deepEqual([h.events[0].type, h.events[0].payload.code, h.events[0].payload.data], ['notice', 'history_partial', { turns_shown: 2, turns_total: 10 }]);
  assert.ok(h.events.length <= 9);
});

test('one turn too long alone keeps its message, its end and its newest rows', () => {
  const h = translate([user('old'), user('go', { messageId: 'g' }), ...Array.from({ length: 50 }, (_, i) => tool(`c${i}`))], { maxEvents: 10 });
  assert.ok(h.events.length <= 10);
  assert.deepEqual(asked(h), ['go']);
  assert.equal(h.events.at(-1).type, 'turn.completed');
  assert.equal(h.events.at(-2).payload.tool_name, 'c49');
  assert.equal(h.partial, true);
});

test('a replay over its own limit loses its oldest updates and says so', () => {
  const updates = Array.from({ length: 3000 }, (_, i) => [user(`q${i}`), agent('x'.repeat(50))]).flat();
  const replay = recorded(updates, { maxBytes: 20_000 });
  assert.equal(replay.older, true);
  const h = translate(null, { replay });
  assert.equal(h.turnsTotal, null);
  assert.equal(asked(h).at(-1), 'q2999');
  assert.deepEqual(Object.keys(h.events[0].payload.data), ['turns_shown']);
});

test('a turn whose subagent rows have no place says so, in that turn and only there', () => {
  const profile = mockProfile({ tool: (call) => (call.title === 'task' ? { kind: 'task' } : {}), read: (m, p) => (p.update.child ? [{ type: 'subagent', session: p.update.child }] : []) });
  const replay = recorded([user('one'), tool('t1', { title: 'task', status: 'in_progress' }), tool('t2', { title: 'task', status: 'in_progress' }), { sessionUpdate: 'x', child: 'k1' }]);
  replay.add('session/update', { sessionId: 'k1', update: agent('lost') });
  for (const u of [user('two'), agent('b')]) replay.add('session/update', { sessionId: 's1', update: u });
  const h = translate([], { profile, replay });
  const notices = h.events.filter((e) => e.type === 'notice').map((e) => e.payload);
  assert.deepEqual(notices.map((n) => [n.code, n.turn_id]), [['subagent_rows_left_out', h.events[0].payload.turn_id]]);
  assert.deepEqual([h.partial, asked(h)], [false, ['one', 'two']]);
  // It stays when the turn is cut to its newest rows.
  const cut = translate([], { profile, replay: { ...replay, updates: replay.updates.slice(0, -2) }, maxEvents: 5 });
  assert.deepEqual(cut.events.filter((e) => e.type === 'notice').map((e) => e.payload.code), ['history_partial', 'subagent_rows_left_out']);
});

test('an empty or damaged replay is no turns', () => {
  assert.deepEqual(translate([]), { events: [], turnsShown: 0, turnsTotal: 0, partial: false });
  const replay = createReplay();
  replay.add('session/update', undefined); replay.add('x', null); replay.add('session/update', { sessionId: 's1' });
  assert.deepEqual(replayTurns(mockProfile(), 's1', replay.updates), []);
});

test('a bridge asked to import loads the session, gives its turns once, and goes on live', async () => {
  const replay = [user('old'), agent('answer'), tool('c1')];
  const t = startBridge({ config: { replay }, options: { resume: 's1', importHistory: true } });
  await t.bridge.load();
  assert.equal(t.agent.got('session/load').length, 1);
  assert.equal(t.agent.got('session/resume').length, 0);
  assert.deepEqual(t.events.map((e) => e.type), ['session.started']);
  const h = await t.bridge.importHistory();
  assert.deepEqual(asked(h), ['old']);
  await assert.rejects(t.bridge.importHistory(), /doesn't send a conversation's earlier turns/);
  await t.turn('say new');
  // The next process has nothing to import.
  t.bridge.forceStop();
  await t.turn('say newer');
  assert.equal(t.agent.got('session/load').length, 0);
  assert.equal(t.agent.got('session/resume').length, 1);
});

test('an agent that can\'t replay resumes, and the import fails with a reason', async () => {
  const t = startBridge({ config: { load: false }, options: { resume: 's1', importHistory: true } });
  await t.bridge.load();
  await assert.rejects(t.bridge.importHistory(), /Mock doesn't send a conversation's earlier turns/);
  assert.equal((await t.turn('say on')).status, 'completed');
});
