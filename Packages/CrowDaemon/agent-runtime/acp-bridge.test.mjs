// The ACP bridge (crow#2041) over the mock agent, on a fake clock: turns, the
// queue, approvals and questions, the brief, modes, resuming, and what
// happens when the agent dies, hangs or answers wrongly.

import test from 'node:test';
import assert from 'node:assert/strict';
import { STEER_ANSWER_GRACE_MS, acpChildEnv } from './acp-bridge.mjs';
import { contractErrors, quiet, startBridge as start, until, uuid } from './fixtures/acp/harness.mjs';
import { mockProfile } from './fixtures/acp/profiles.mjs';
import { ACP_BRIEF } from './question-brief.mjs';
import { KILL_GRACE_MS } from './codex-app-server.mjs';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';

const KEY = 'sk-citadel-TESTTESTTEST';
const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
const image = { type: 'image', source: { type: 'base64', media_type: 'image/png', data: PNG } };
const texts = (t) => t.rows.filter((r) => r.kind === 'assistant_message').map((r) => r.text);
const prompts = (t) => t.agent.got('session/prompt').map((p) => p.prompt.map((b) => b.text));
const last = (t) => t.ofType('turn.completed').at(-1);
const valid = (t) => assert.deepEqual(t.events.map(contractErrors).filter(Boolean), []);

async function loaded(more) {
  const t = start(more);
  await t.bridge.load();
  return t;
}

// --- Turns -------------------------------------------------------------------------

test('a turn: the message, its answer, and the session as the agent opened it', async () => {
  const t = await loaded({ config: { answerMeta: { n: 3 } }, profile: mockProfile({ usage: (a) => ({ input: 100, read: 40, output: a._meta.n }) }) });
  assert.deepEqual(await t.turn('say hello there'), {
    turn_id: `turn:mock:${uuid(1)}`, status: 'completed', duration_ms: 0, usage: { total_input_tokens: 100, output_tokens: 3, cache_read_input_tokens: 40 },
  });
  const [started] = t.ofType('session.started');
  assert.equal(started.conversation_id, 's1');
  assert.equal(started.model, 'small');
  assert.equal(started.harness_version, '1.2.3');
  assert.deepEqual(t.rows.map((r) => [r.item_id, r.kind, r.status, r.text]), [
    [`item:mock:s1:${uuid(1)}`, 'user_message', 'completed', 'say hello there'], [`item:mock:s1:${uuid(1)}#text1`, 'assistant_message', 'completed', 'hello there'],
  ]);
  valid(t);
});

test('the client says what it can do, and nothing it doesn\'t', async () => {
  const t = await loaded({ crowVersion: '9.9.9' });
  const [asked] = t.agent.got('initialize');
  assert.equal(asked.protocolVersion, 1);
  assert.deepEqual(asked.clientInfo, { name: 'crow', title: 'Crow', version: '9.9.9' });
  assert.deepEqual(asked.clientCapabilities, { fs: { readTextFile: false, writeTextFile: false }, terminal: false, elicitation: { form: {} }, session: { compaction: {}, notices: {} } });
  assert.ok(!t.agent.received.some((m) => m.method === 'authenticate'));
});

test('messages sent while a turn runs wait, in order, one prompt at a time', async () => {
  const t = await loaded();
  t.send('run');
  await t.request();
  t.send('say two', { mode: 'queue' });
  t.send('say three');
  assert.equal(t.bridge.waitingMessages, 2);
  assert.deepEqual(t.rows.filter((r) => r.kind === 'user_message').map((r) => r.status), ['completed', 'pending', 'pending']);
  assert.equal(t.agent.got('session/prompt').length, 1);
  t.respond(t.ofType('request.opened')[0], { decision: 'accept' });
  await t.ended(3);
  assert.deepEqual(prompts(t).map((p) => p.at(-1)), ['run', 'say two', 'say three']);
  assert.equal(t.bridge.waitingMessages, 0);
  valid(t);
});

test('a message sent twice runs once', async () => {
  const t = await loaded();
  const send = () => t.bridge.handle({ op: 'message', command_id: uuid(7), text: 'say x' });
  assert.equal(send(), null);
  assert.equal(send(), null);
  await t.ended(1);
  assert.equal(send(), null);
  await quiet();
  assert.equal(t.agent.got('session/prompt').length, 1);
});

test('commands that make no sense are refused', async () => {
  const t = await loaded();
  for (const [cmd, says] of [
    [null, /must be an object/], [{ op: 'dance' }, /unknown op dance/], [{ op: 'message', command_id: 'x', text: 'a' }, /UUID/],
    [{ op: 'message', command_id: uuid(1), text: 'a', mode: 'now' }, /start, steer or queue/], [{ op: 'message', command_id: uuid(1) }, /./],
    [{ op: 'message', command_id: uuid(1), text: '' }, /./], [{ op: 'respond', request_id: 'nope', decision: 'accept' }, /no pending request nope/],
  ]) assert.match(t.bridge.handle(cmd) || '', says, JSON.stringify(cmd));
  assert.deepEqual(t.rows, []);
});

test('an image goes to an agent that takes them, and fails the turn of one that doesn\'t', async () => {
  const t = await loaded();
  await t.turn(undefined, { content: [{ type: 'text', text: 'say seen' }, image] });
  assert.deepEqual(t.agent.got('session/prompt')[0].prompt.at(-1), { type: 'image', mimeType: 'image/png', data: PNG });
  const none = await loaded({ config: { image: false } });
  await none.turn(undefined, { content: [{ type: 'text', text: 'look' }, image] });
  assert.equal(last(none).failure.message, 'Mock takes no images');
  assert.equal((await none.turn('say on')).status, 'completed');
});

test('how a turn ended, by the agent\'s stop reason', async () => {
  const t = await loaded();
  for (const [reason, status, code] of [['max_tokens', 'failed', 'max_tokens'], ['max_turn_requests', 'failed', 'max_turn_requests'], ['refusal', 'failed', 'refusal'], ['cancelled', 'interrupted'], ['tired', 'completed']]) {
    const end = await t.turn(`stop ${reason}`);
    assert.equal(end.status, status, reason);
    assert.equal(end.failure && end.failure.code, code, reason);
  }
  assert.match(t.logs.join('\n'), /a reason Crow doesn't know: "tired"/);
  const failed = await t.turn('fail');
  assert.deepEqual(failed.failure, { class: 'unknown', message: 'the model is overloaded', code: '-32603' });
  valid(t);
});

test('plans, edits and compactions', async () => {
  const t = await loaded();
  await t.turn('plan');
  assert.deepEqual(t.row('todo_list').todos, [{ content: 'Look', status: 'completed' }, { content: 'Fix', status: 'completed' }]);
  await t.turn('edit');
  const files = t.rows.filter((r) => r.tool_kind === 'file_change');
  assert.deepEqual(files.map((r) => [r.input.file_path, r.result.change, r.status]), [['/work/a.txt', 'update', 'completed'], ['/work/new.txt', 'create', 'completed']]);
  assert.equal(files[1].item_id, `${files[0].item_id}#1`);
  await t.turn('compact');
  assert.equal(t.notices('compacted').length, 1, 'said once, though it was reported twice');
  valid(t);
});

test('updates and requests nobody knows cost only themselves', async (t0) => {
  t0.mock.method(console, 'error', () => {});
  const t = await loaded();
  assert.equal((await t.turn('strange')).status, 'completed');
  assert.deepEqual(texts(t), ['Said: -32601'], 'the request was answered with an error');
  assert.ok(t.logs.some((l) => /telepathy/.test(l)));
  assert.ok(t.logs.some((l) => /asked for _vendor\/question/.test(l)));
});

// --- Approvals and questions --------------------------------------------------------

test('an approval shows the call, waits, and sends the agent its own option', async () => {
  for (const [decision, optionId, status] of [['accept', 'yes', 'completed'], ['accept_for_session', 'session', 'completed'], ['decline', 'no', 'cancelled']]) {
    const t = await loaded();
    t.send('run');
    const r = await t.request();
    assert.equal(r.kind, 'command');
    assert.equal(r.command, 'make test');
    assert.equal(r.cwd, '/work');
    assert.deepEqual(r.offered_decisions, ['accept', 'accept_for_session', 'decline', 'cancel']);
    assert.equal(r.response_capability.supports_feedback, false);
    assert.equal(t.row('tool_call').status, 'waiting');
    assert.equal(t.respond(r, { decision }), null);
    assert.match(t.respond(r, { decision }), /no pending request/);
    await t.ended(1);
    const answer = t.agent.received.find((m) => !m.method);
    assert.deepEqual(answer.result, { outcome: { outcome: 'selected', optionId } });
    assert.equal(t.row('tool_call').status, status);
    assert.equal(t.ofType('request.resolved')[0].decision, decision);
    assert.equal(last(t).status, 'completed');
    valid(t);
  }
});

test('a decline with a reason is refused: the agent would never read it', async () => {
  const t = await loaded();
  t.send('run');
  const r = await t.request();
  assert.match(t.respond(r, { decision: 'decline', feedback: 'use yarn' }), /takes no reason with a decline/);
  assert.match(t.respond(r, { decision: 'accept_always' }), /not offered/);
  assert.match(t.respond(r, { decision: 'maybe' }), /decision must be one of/);
  assert.equal(t.bridge.pendingCount, 1);
  assert.match(t.respond(r, { decision: 'accept', feedback: 'use yarn' }), /words go only with a decline/);
  assert.match(t.respond(r, { decision: 'cancel', feedback: 'use yarn' }), /words go only with a decline/);
  assert.equal(t.bridge.pendingCount, 1);
  assert.equal(t.respond(r, { decision: 'decline', feedback: '  ' }), null);
  await t.ended(1);
});

test('an agent whose rejection ends the turn: the request says so, and so does the end', async () => {
  const t = await loaded({ config: { rejectionEndsTurn: true }, profile: mockProfile({ rejectionEndsTurn: true }) });
  t.send('run');
  const r = await t.request();
  assert.match(r.reason, /Declining ends Mock's turn\. It reads your next message as the reason\./);
  t.respond(r, { decision: 'decline' });
  await t.ended(1);
  assert.equal(last(t).status, 'interrupted');
  assert.equal(t.notices('turn_ended_by_decline').length, 1);
  assert.equal(t.notices('turn_interrupted').length, 0);
});

test('cancel on an approval stops the turn', async () => {
  const t = await loaded();
  t.send('run');
  t.respond(await t.request(), { decision: 'cancel' });
  await t.ended(1);
  assert.deepEqual(t.agent.received.find((m) => !m.method).result, { outcome: { outcome: 'cancelled' } });
  assert.equal(t.agent.got('session/cancel').length, 1);
  assert.equal(last(t).status, 'interrupted');
  assert.equal(t.notices().length, 0);
});

test('a question through ACP\'s form', async () => {
  const t = await loaded();
  t.send('ask');
  const r = await t.request();
  assert.equal(r.kind, 'user_input');
  assert.deepEqual(r.questions.map((q) => [q.id, q.question, q.options.map((o) => o.label)]), [['color', 'Painting the shed.\n\nWhich color?', ['Red', 'Blue']]]);
  assert.match(t.respond(r, { answers: {} }), /unanswered/);
  assert.match(t.respond(r, { answers: { color: ['Green'] } }), /pick one of Red, Blue/);
  assert.match(t.respond(r, { decision: 'decline', feedback: 'you pick' }), /takes no reason/);
  assert.equal(t.respond(r, { answers: { color: ['Blue'] } }), null);
  await t.ended(1);
  assert.deepEqual(texts(t), ['Answer: {"action":"accept","content":{"color":"b"}}']);
  assert.deepEqual(t.ofType('request.resolved')[0].answers, { color: ['Blue'] });
  t.send('ask');
  t.respond(await t.request(2), { decision: 'decline' });
  await t.ended(2);
  assert.equal(texts(t)[1], 'Answer: {"action":"decline"}');
  valid(t);
});

test('a vendor\'s own request, answered with the operator\'s words when it has a place for them', async () => {
  const profile = mockProfile({ requests: { '_vendor/question': () => ({
    kind: 'permission', toolName: 'finish_plan', reason: 'The plan.', offered: ['accept', 'decline', 'cancel'], supportsFeedback: true,
    answer: (decision, { feedback } = {}) => ({ result: { outcome: decision, feedback }, decision }),
  }) } });
  const t = await loaded({ profile });
  t.send('strange');
  const r = await t.request();
  assert.equal(r.response_capability.supports_feedback, true);
  assert.match(t.respond(r, { decision: 'accept', feedback: 'smaller steps' }), /words go only with a decline/);
  assert.equal(t.respond(r, { decision: 'decline', feedback: 'smaller steps' }), null);
  await t.ended(1);
  assert.deepEqual(t.agent.received.find((m) => !m.method).result, { outcome: 'decline', feedback: 'smaller steps' });
  assert.equal(t.ofType('request.resolved')[0].feedback, 'smaller steps');
  valid(t);
});

test('a vendor request its handler can\'t read is answered with an error', async () => {
  const t = await loaded({ profile: mockProfile({ requests: { '_vendor/question': (p) => p.none.at } }) });
  await t.turn('strange');
  assert.deepEqual(texts(t), ['Said: -32602']);
});

// --- The brief -----------------------------------------------------------------------

test('the brief goes in systemPrompt when the agent advertises it: on create, load and resume', async () => {
  const systemPrompt = { mode: 'append', content: [{ type: 'text', text: ACP_BRIEF }] };
  const made = await loaded({ config: { systemPrompt: true } });
  assert.deepEqual(made.agent.got('session/new')[0].systemPrompt, systemPrompt);
  await made.turn('say hi');
  assert.deepEqual(prompts(made), [['say hi']]);
  const resumed = await loaded({ config: { systemPrompt: true }, options: { resume: 's9' } });
  assert.deepEqual(resumed.agent.got('session/resume')[0].systemPrompt, systemPrompt);
  const reloaded = await loaded({ config: { systemPrompt: true, resume: false }, options: { resume: 's9' } });
  assert.deepEqual(reloaded.agent.got('session/load')[0].systemPrompt, systemPrompt);
});

test('else it is a block of its own in the first message after each, and never the operator\'s words', async () => {
  const block = `<crow-brief>\n${ACP_BRIEF}\n</crow-brief>`;
  for (const [options, method, config] of [[{}, 'session/new', {}], [{ resume: 's9' }, 'session/resume', {}], [{ resume: 's9' }, 'session/load', { resume: false }]]) {
    const t = await loaded({ options, config });
    assert.equal('systemPrompt' in t.agent.got(method)[0], false, method);
    await t.turn('say one');
    await t.turn('say two');
    assert.deepEqual(prompts(t), [[block, 'say one'], ['say two']], method);
    assert.doesNotMatch(JSON.stringify(t.events), /crow-brief|Crow's Inbox/);
  }
});

test('the block goes again after a compaction, a failed or refused prompt and a new process', async () => {
  const t = await loaded({ config: [{}, {}] });
  const has = () => prompts(t).map((p) => p.length === 2);
  await t.turn('compact');
  await t.turn('say after');
  assert.deepEqual(has(), [true, true]);
  t.send('hang');
  await until(() => t.agent.got('session/prompt').length === 3);
  t.bridge.forceStop();
  await t.turn('say again');
  assert.deepEqual(has(), [true], 'the new process');
  const f = await loaded();
  await f.turn('fail');
  await f.turn('stop refusal');
  await f.turn('say x');
  await f.turn('say y');
  assert.deepEqual(prompts(f).map((p) => p.length), [2, 2, 2, 1]);
});

test('a profile\'s own field comes before both, and says when it hasn\'t one', async () => {
  const seen = [];
  const profile = mockProfile({ brief: (text, how) => { seen.push(how); return how === 'load' ? null : { _meta: { rules: text } }; } });
  const t = await loaded({ profile, config: { systemPrompt: true } });
  assert.deepEqual(t.agent.got('session/new')[0]._meta, { rules: ACP_BRIEF });
  assert.equal(t.agent.got('session/new')[0].systemPrompt, undefined);
  await t.turn('say hi');
  assert.deepEqual(prompts(t), [['say hi']]);
  const r = await loaded({ profile, config: { resume: false }, options: { resume: 's9' } });
  await r.turn('say hi');
  assert.equal(prompts(r)[0].length, 2);
  assert.deepEqual(seen, ['new', 'load']);
});

// --- Mode, model, effort -------------------------------------------------------------

test('the mode is set before the first turn, and changed ones before the next', async () => {
  const t = await loaded({ options: { permissionMode: 'plan', model: 'big', effort: 'high' } });
  assert.deepEqual([t.agent.mode, t.agent.chosen], ['planning', { model: 'big', effort: 'high' }]);
  assert.deepEqual(await t.bridge.optionsInEffect(), { model: 'big', effort: 'high' });
  t.send('run');
  const r = await t.request();
  t.bridge.setOptions({ permission_mode: 'default', model: null, effort: null });
  await quiet();
  assert.equal(t.agent.mode, 'planning', 'not in the middle of a turn');
  t.respond(r, { decision: 'accept' });
  await t.ended(1);
  await until(() => t.agent.chosen.effort === 'low');
  assert.deepEqual([t.agent.mode, t.agent.chosen], ['default', { model: 'small', effort: 'low' }]);
  assert.equal(t.bridge.permissionMode, 'default');
});

// Each model with levels of its own, the first its default.
const EFFORTS = { small: ['low', 'high'], big: ['medium', 'high', 'max'], plain: [] };
const perModel = (more = {}) => ({ models: ['small', 'big', 'plain'], efforts: EFFORTS, ...more });
const sets = (t) => t.agent.got('session/set_config_option').map((p) => p.value);

test('with no effort chosen, a new model runs at its own default, from the start or later', async () => {
  const first = await loaded({ config: perModel(), options: { model: 'big' } });
  assert.deepEqual([first.agent.chosen, sets(first)], [{ model: 'big', effort: 'medium' }, ['big']]);
  const t = await loaded({ config: perModel() });
  for (const [change, chosen] of [[{ model: 'big' }, ['big', 'medium']], [{ model: 'small', effort: null }, ['small', 'low']], [{ model: 'plain' }, ['plain', undefined]],
    [{ model: 'big', effort: null }, ['big', 'medium']], [{ model: null }, ['small', 'low']]]) {
    t.bridge.setOptions(change);
    assert.equal((await t.turn('say hi')).status, 'completed', JSON.stringify(change));
    assert.deepEqual(Object.values(t.agent.chosen), chosen, JSON.stringify(change));
  }
  assert.deepEqual(sets(t), ['big', 'small', 'plain', 'big', 'small'], 'no effort was ever sent');
  assert.deepEqual(t.notices('options_failed'), []);
});

test('a model that has the old one\'s default level still starts at its own', async () => {
  const t = await loaded({ config: perModel({ efforts: { small: ['low', 'high'], big: ['high', 'low'] }, resetsEffort: true }) });
  t.bridge.setOptions({ model: 'big' });
  await t.turn('say hi');
  assert.deepEqual([t.agent.chosen, sets(t)], [{ model: 'big', effort: 'high' }, ['big']]);
});

test('an effort the operator chose stays with the session, and clearing it gives the default of the model it is on', async () => {
  const t = await loaded({ config: perModel(), options: { effort: 'high' } });
  t.bridge.setOptions({ model: 'big' });
  await t.turn('say hi');
  assert.deepEqual(t.agent.chosen, { model: 'big', effort: 'high' });
  t.bridge.setOptions({ effort: null });
  await t.turn('say hi');
  assert.deepEqual(t.agent.chosen, { model: 'big', effort: 'medium' });
  // Both at once: the level chosen for one model doesn't follow to the next.
  t.bridge.setOptions({ effort: 'max' });
  await t.turn('say hi');
  t.bridge.setOptions({ model: 'small', effort: null });
  await t.turn('say hi');
  assert.deepEqual([t.agent.chosen, t.notices('options_failed')], [{ model: 'small', effort: 'low' }, []]);
  // One the operator did choose, and the model lacks, is named.
  t.bridge.setOptions({ effort: 'max' });
  assert.match((await t.turn('say hi')).failure.message, /no effort level max\. It has: low, high/);
});

test('a resumed session\'s model and effort aren\'t taken for the defaults', async () => {
  const t = await loaded({ config: perModel(), options: { resume: 's1', effort: 'high' } });
  t.bridge.setOptions({ effort: null });
  assert.match(t.notices('options_failed')[0].text, /doesn't name its default effort level, so the session stays on high/);
  // Another model takes it along: that isn't its default either.
  t.bridge.setOptions({ model: 'big', effort: null });
  await t.turn('say hi');
  assert.deepEqual(t.agent.chosen, { model: 'big', effort: 'high' });
  t.bridge.setOptions({ effort: 'max' });
  t.bridge.setOptions({ effort: null });
  assert.match(t.notices('options_failed')[1].text, /stays on max/);
});

test('a default the agent no longer takes is said once, and fails no turn', async () => {
  const later = perModel({ models: ['big'], startMode: 'default' });
  const t = await loaded({ config: [perModel(), later], options: { model: 'big', effort: 'max' } });
  t.bridge.forceStop();
  t.bridge.setOptions({ model: null, effort: null });
  assert.equal((await t.turn('say hi')).status, 'completed');
  assert.equal((await t.turn('say hi')).status, 'completed');
  assert.deepEqual(t.notices('options_failed').map((n) => n.text),
    ['Mock didn\'t go back to its default model small: Mock has no model small. It has: big. The session runs on big.']);
});

test('a refused model leaves the effort the agent has', async () => {
  const t = await loaded({ config: perModel({ errors: { 'session/set_config_option': { code: -32001, message: 'busy' } } }) });
  t.bridge.setOptions({ model: 'big' });
  await until(() => t.notices('options_failed').length);
  t.bridge.setOptions({ model: null });
  assert.equal((await t.turn('say hi')).status, 'completed');
  assert.deepEqual(await t.bridge.optionsInEffect(), { model: 'small', effort: 'low' });
});

test('a model set through the profile\'s own request: the old effort isn\'t sent after it', async () => {
  const own = { optionRequests: ({ sessionId, kind, value }) => [`_mock/${kind}`, { sessionId, value }] };
  for (const [more, effort] of [[{}, null], [{ currentOptions: (a) => (a.now ? { effort: a.now } : {}) }, 'medium']]) {
    const t = await loaded({ profile: mockProfile({ ...own, ...more }), config: perModel({ answers: { '_mock/model': { now: 'medium' }, '_mock/effort': {} } }) });
    t.bridge.setOptions({ model: 'big' });
    assert.equal((await t.turn('say hi')).status, 'completed');
    assert.deepEqual([t.agent.got('_mock/model').length, t.agent.got('_mock/effort').length], [1, 0]);
    assert.deepEqual(await t.bridge.optionsInEffect(), { model: 'big', effort });
  }
});

for (const noticeFirst of [true, false]) {
  const order = noticeFirst ? 'before' : 'after';
  test(`a mode that changes with the model is put back before the turn: named ${order} the answer`, async () => {
    for (const [permissionMode, own, modelMode] of [['plan', 'planning', 'default'], ['plan', 'planning', 'yolo'], ['default', 'default', 'yolo'], ['default', 'default', 'planning']]) {
      const config = perModel({ modelMode, noticeFirst });
      const note = `${permissionMode}, ${modelMode}`;
      const prompted = (t) => { const modes = []; t.agent.received.forEach((m, i) => { if (m.method === 'session/prompt') modes.push(t.agent.received.slice(0, i).filter((x) => /set_/.test(x.method)).at(-1)); }); return modes; };
      const kept = (t) => {
        assert.deepEqual([t.agent.mode, t.bridge.permissionMode, t.modes], [own, permissionMode, []], note);
        const at = prompted(t).at(-1);
        assert.deepEqual([at.method, at.params.modeId], ['session/set_mode', own], note);
      };
      // Idle, and the next message later.
      const idle = await loaded({ config, options: { permissionMode } });
      idle.bridge.setOptions({ model: 'big' });
      await quiet();
      await idle.turn('say hi');
      kept(idle);
      // The next message is there already.
      const now = await loaded({ config, options: { permissionMode } });
      now.bridge.setOptions({ model: 'big' });
      await now.turn('say hi');
      kept(now);
      // Changed in a turn, with a message waiting.
      const queued = await loaded({ config, options: { permissionMode } });
      queued.send('run');
      const r = await queued.request();
      queued.bridge.setOptions({ model: 'big' });
      queued.send('say hi');
      queued.respond(r, { decision: 'accept' });
      await queued.ended(2);
      kept(queued);
      // Chosen from the start.
      const first = await loaded({ config, options: { permissionMode, model: 'big' } });
      await quiet();
      await first.turn('say hi');
      kept(first);
    }
  });

  test(`a mode the agent goes into as a turn ends, with a message waiting: named ${order} the answer`, async () => {
    for (const [endMode, permissionMode, own] of [['yolo', 'plan', 'planning'], ['default', 'default', 'default']]) {
      const t = await loaded({ config: { endMode, noticeFirst }, options: { permissionMode: 'plan' } });
      t.send('run');
      const r = await t.request();
      t.send('run');
      t.respond(r, { decision: 'accept' });
      await t.request(2);
      assert.deepEqual([t.agent.mode, t.bridge.permissionMode], [own, permissionMode], endMode);
    }
  });
}

test('with nothing changed, no mode is sent again', async () => {
  const t = await loaded({ options: { permissionMode: 'plan' } });
  await t.turn('say hi');
  await t.turn('say hi');
  assert.equal(t.agent.got('session/set_mode').length, 1);
});

test('a mode that is a config option: one the agent stays out of starts no turn', async () => {
  const config = perModel({ modes: null, modeOptions: [['default', 'planning']] });
  const t = await loaded({ config, options: { permissionMode: 'plan' } });
  assert.equal(t.agent.mode, 'planning');
  await assert.rejects(start({ config: { ...config, staysInMode: true }, options: { permissionMode: 'plan' } }).bridge.load(), /Mock stayed in its mode default/);
});

test('a mode the agent won\'t take starts no turn', async () => {
  const t = await loaded();
  const config = { errors: { 'session/set_mode': { code: -32000 - 1, message: 'busy' } } };
  await assert.rejects(start({ config, options: { permissionMode: 'plan' } }).bridge.load(), /session\/set_mode with error -32001: busy/);
  const late = await loaded({ config: { ...config, startMode: 'default' } });
  late.bridge.setOptions({ permission_mode: 'plan' });
  await until(() => late.notices('options_failed').length);
  await late.turn('say no');
  assert.equal(last(late).failure.code, 'turn_start_failed');
  assert.equal(late.agent.got('session/prompt').length, 0);
  t.bridge.setOptions({ permission_mode: 'dontAsk' });
  assert.equal(t.bridge.permissionMode, 'default');
});

test('an agent with no plan mode keeps the one it has, and says so', async () => {
  const t = await loaded({ profile: mockProfile({ modes: null }), config: { modes: null } });
  t.bridge.setOptions({ permission_mode: 'plan' });
  assert.equal(t.bridge.permissionMode, 'default');
  assert.match(t.notices('options_failed')[0].text, /no plan mode/);
  assert.equal(t.agent.got('session/set_mode').length, 0);
});

test('a mode the agent leaves by itself: plan and default are taken over, a looser one is put back', async () => {
  const t = await loaded({ options: { permissionMode: 'plan' } });
  await t.turn('mode default');
  assert.equal(t.bridge.permissionMode, 'default');
  assert.deepEqual(t.modes, ['default']);
  await t.turn('mode yolo');
  assert.equal(t.bridge.permissionMode, 'default');
  await t.turn('say hi');
  assert.equal(t.agent.mode, 'default');
  assert.deepEqual(t.modes, ['default']);
});

test('the operator\'s own change wins over one the agent makes in the same turn', async () => {
  const t = await loaded({ options: { permissionMode: 'plan' } });
  t.send('run');
  const r = await t.request();
  t.bridge.setOptions({ permission_mode: 'acceptEdits' });
  t.agent.update('s1', { sessionUpdate: 'current_mode_update', currentModeId: 'default' });
  await quiet();
  assert.equal(t.bridge.permissionMode, 'acceptEdits');
  t.respond(r, { decision: 'accept' });
  await t.ended(1);
  await until(() => t.agent.mode === 'edits');
  assert.deepEqual(t.modes, []);
});

test('a mode, model and effort through other ways: config options and the profile\'s requests', async () => {
  const profile = mockProfile({ optionRequests: ({ sessionId, kind, value }) => (kind === 'model' ? ['_mock/model', { sessionId, value }] : null) });
  await assert.rejects(start({ profile, options: { model: 'big' } }).bridge.load(), /_mock\/model with error -32601/);
  await assert.rejects(start({ options: { model: 'huge' } }).bridge.load(), /Mock has no model huge\. It has: small, big/);
  await assert.rejects(start({ config: { models: null }, options: { effort: 'high' } }).bridge.load(), /doesn't let Crow choose its effort level/);
  const t = await loaded({ config: { models: null }, profile: mockProfile({ currentOptions: () => ({ model: 'm1' }) }) });
  assert.equal(t.bridge.model, 'm1');
});

// --- Loading and resuming --------------------------------------------------------------

test('a resume is without replay; with only session/load the replay is dropped', async () => {
  const replay = [{ sessionUpdate: 'user_message_chunk', content: { type: 'text', text: 'old' } }, { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'older' } }];
  const t = await loaded({ config: { replay }, options: { resume: 's9' } });
  assert.equal(t.agent.got('session/load').length, 0);
  assert.equal(t.bridge.conversationId, 's9');
  const l = await loaded({ config: { replay, resume: false }, options: { resume: 's9' } });
  assert.equal(l.agent.got('session/load').length, 1);
  await l.turn('say new');
  assert.deepEqual(texts(l), ['new']);
  assert.equal(l.ofType('turn.started').length, 1);
});

test('a conversation that can\'t be opened fails the load, and no new one takes its place', async () => {
  const t = start({ config: { errors: { 'session/resume': { code: -32002, message: 'Resource not found' } } }, options: { resume: 's9' } });
  await assert.rejects(t.bridge.load(), /^Error: Mock couldn't resume conversation s9: Resource not found$/);
  assert.equal(t.agent.got('session/new').length, 0);
  assert.ok(t.mock.last.ended);
  await assert.rejects(start({ config: { resume: false, load: false }, options: { resume: 's9' } }).bridge.load(), /can't open an earlier one/);
});

test('another protocol version, an old agent and one not signed in are refused, and stopped', async () => {
  for (const [config, says] of [
    [{ protocolVersion: 2 }, /Mock speaks version 2 of the Agent Client Protocol/], [{ version: '1.1.0' }, /Mock 1\.1\.0 is older than 1\.2\.0/],
    [{ errors: { 'session/new': { code: -32000, message: 'Authentication required' } } }, /^Error: Mock isn't signed in\. Run `mock login`\.$/],
  ]) {
    const t = start({ config });
    await assert.rejects(t.bridge.load(), says);
    assert.ok(t.mock.last.ended);
    assert.deepEqual(t.events, []);
    assert.deepEqual(t.fatal, [], 'the start fails, and nothing crashed');
  }
  await assert.rejects(start({ profile: mockProfile({ signInProblem: () => 'Sign in first.' }) }).bridge.load(), /Sign in first\./);
  const nameless = await loaded({ config: { version: null } });
  assert.match(nameless.logs.join('\n'), /doesn't say its version/);
});

test('an agent that never answers fails the load at the deadline', async () => {
  for (const method of ['initialize', 'session/new', 'session/set_mode']) {
    const t = start({ config: { ignore: [method], startMode: 'edits' } });
    const failed = t.bridge.load().catch((e) => e);
    await until(() => t.mock.last && t.agent.got(method).length, method);
    t.clock.advance(25_000);
    assert.match((await failed).message, /Mock didn't (load the conversation|answer)/, method);
    assert.ok(t.mock.last.ended);
  }
});

test('a launch that fails, or comes too late, leaves nothing running', async () => {
  await assert.rejects(start({ profile: mockProfile({ launch: () => { throw new Error('no relay'); } }) }).bridge.load(), /no relay/);
  let disposed = 0;
  let ready;
  const profile = mockProfile({ launch: ({ env }) => new Promise((resolve) => { ready = () => resolve({ env, dispose: () => { disposed += 1; } }); }) });
  const t = start({ profile });
  const failed = t.bridge.load().catch((e) => e);
  await until(() => ready);
  t.clock.advance(25_000);
  assert.match((await failed).message, /didn't load the conversation in 25 s/);
  ready();
  await until(() => disposed === 1);
  assert.equal(t.mock.spawns.length, 0);
});

test('what launch began ends with the process', async () => {
  let disposed = 0;
  const t = await loaded({ profile: mockProfile({ launch: ({ env }) => ({ env, dispose: () => { disposed += 1; } }) }) });
  assert.equal(disposed, 0);
  await t.bridge.close();
  await until(() => disposed === 1);
});

test('an approval asked while a session loads is answered, not left waiting', async () => {
  const t = await loaded({ config: { resume: false, askOnLoad: true }, options: { resume: 's9' } });
  assert.deepEqual(t.agent.received.find((m) => !m.method).result, { outcome: { outcome: 'cancelled' } });
  assert.equal(t.ofType('request.opened').length, 0);
});

test('extra folders and MCP servers go to an agent that takes them', async () => {
  const options = { writableRoots: ['/other'], mcpServers: { crow: { command: 'crow' } } };
  const t = await loaded({ config: { additionalDirectories: true }, options });
  assert.deepEqual(t.agent.got('session/new')[0].additionalDirectories, ['/other']);
  assert.equal(t.agent.got('session/new')[0].mcpServers[0].command, 'crow');
  const none = await loaded({ options });
  assert.equal('additionalDirectories' in none.agent.got('session/new')[0], false);
});

test('the gateway\'s key and hidden variables never reach the agent', async () => {
  const env = { PATH: '/bin', [GATEWAY_KEY_ENV]: KEY, ANTHROPIC_CUSTOM_HEADERS: `x: ${KEY}`, MY_SECRET: 'abc', X_KEY: 'mine', CLAUDECODE: '1' };
  const child = acpChildEnv(env, ['MY_SECRET', 'X_KEY']);
  assert.deepEqual(child, { PATH: '/bin' });
  const options = { excludeEnv: ['MY_SECRET', 'X_KEY'] };
  let given;
  const relayed = mockProfile({ launch: (l) => { given = l; return { env: { ...l.runnerEnv, X_KEY: 'loopback-token' } }; } });
  // Copying the runner's environment back doesn't undo it; a value of the profile's own under a hidden name stays.
  const t = await loaded({ profile: relayed, env, options });
  assert.deepEqual(given.env, { PATH: '/bin' });
  assert.deepEqual(t.mock.last.env, { PATH: '/bin', CLAUDECODE: '1', X_KEY: 'loopback-token' });
  for (const launch of [() => ({ env: { OTHER: KEY } }), () => ({ env: {}, args: ['--key', KEY] })]) {
    const bad = start({ profile: mockProfile({ launch }), env, options });
    await assert.rejects(bad.bridge.load(), (e) => /key would reach the agent/.test(e.message) && !e.message.includes(KEY));
    assert.equal(bad.mock.spawns.length, 0);
  }
});

// --- Interrupts, steers, and the agent going away ---------------------------------------

test('an interrupt cancels the turn and what it asked; what waits runs next', async () => {
  const t = await loaded();
  t.send('wait');
  await until(() => texts(t).length || t.agent.got('session/prompt').length);
  t.send('say next', { mode: 'queue' });
  t.bridge.handle({ op: 'interrupt' });
  await t.ended(2);
  assert.deepEqual(t.ofType('turn.completed').map((p) => p.status), ['interrupted', 'completed']);
  const asked = await loaded();
  asked.send('run');
  await asked.request();
  asked.bridge.handle({ op: 'interrupt' });
  await asked.ended(1);
  assert.equal(asked.ofType('request.resolved')[0].status, 'cancelled');
  assert.deepEqual(asked.agent.received.find((m) => !m.method).result, { outcome: { outcome: 'cancelled' } });
  assert.equal(asked.row('tool_call').status, 'cancelled');
  assert.equal(asked.notices().length, 0);
  valid(asked);
});

test('an interrupt with nothing running does nothing; one before the prompt went out stops it', async () => {
  const t = await loaded();
  assert.equal(t.bridge.handle({ op: 'interrupt' }), null);
  t.send('say no');
  t.bridge.handle({ op: 'interrupt' });
  await until(() => t.rows[0] && t.rows[0].status === 'cancelled');
  await quiet();
  assert.equal(t.agent.got('session/prompt').length, 0);
  assert.equal((await t.turn('say yes')).status, 'completed');
});

test('an agent that ignores the cancel is named, and Force stop ends it; the next message resumes', async () => {
  const t = await loaded({ config: [{ ignoresSigterm: true, outlivesStdin: true }, {}] });
  t.send('hang');
  await until(() => t.agent.got('session/prompt').length);
  t.send('say after', { mode: 'queue' });
  t.bridge.handle({ op: 'interrupt' });
  await quiet();
  t.clock.advance(10_000);
  assert.equal(t.notices('interrupt_unresponsive').length, 1);
  assert.equal(t.bridge.forceStop(), true);
  assert.equal(last(t).status, 'interrupted');
  assert.equal(t.mock.spawns.length, 1, 'the next process waits for this one to end');
  await quiet();
  assert.equal(t.mock.spawns.length, 1);
  t.clock.advance(KILL_GRACE_MS);
  await t.ended(2);
  assert.deepEqual(t.mock.spawns[0].signals, ['SIGTERM', 'SIGKILL']);
  assert.equal(t.agent.got('session/resume')[0].sessionId, 's1');
  assert.deepEqual(texts(t).at(-1), 'after');
  assert.deepEqual(t.fatal, []);
  valid(t);
});

test('an agent that dies in a turn: the turn is cut, what waits is cancelled, the session ends', async () => {
  const t = await loaded();
  t.send('die');
  t.send('say never', { mode: 'queue' });
  await until(() => t.fatal.length);
  assert.equal(last(t).status, 'interrupted');
  assert.equal(t.row('tool_call').status, 'interrupted');
  assert.equal(t.rows.find((r) => r.text === 'say never').status, 'cancelled');
  assert.match(t.notices('agent_exited')[0].text, /Mock stopped unexpectedly: Mock exited with code 7: agent: out of memory/);
  assert.equal(t.fatal.length, 1);
  assert.match(t.bridge.handle({ op: 'message', command_id: uuid(9), text: 'x' }), /stopped unexpectedly/);
  await quiet();
  assert.equal(t.mock.spawns.length, 1);
  valid(t);
});

test('an agent that dies with a question open, or while idle', async () => {
  const t = await loaded();
  t.send('run');
  await t.request();
  t.mock.last.end(1);
  await until(() => t.fatal.length);
  assert.equal(t.ofType('request.resolved')[0].status, 'cancelled');
  assert.equal(t.bridge.pendingCount, 0);
  const idle = await loaded();
  idle.mock.last.end(0);
  await until(() => idle.fatal.length);
  assert.match(idle.fatal[0], /exited with code 0/);
});

test('a steer without a way to steer waits as a queued message', async () => {
  const t = await loaded();
  t.send('run');
  const r = await t.request();
  t.send('say later', { mode: 'steer' });
  assert.equal(t.rows.at(-1).delivery, 'queue');
  t.respond(r, { decision: 'accept' });
  await t.ended(2);
  assert.equal(texts(t).at(-1), 'later');
});

const steering = (method) => mockProfile({ steer: ({ sessionId, prompt }) => [method, { sessionId, text: prompt[0].text }] });

test('a steer the agent takes joins the turn; one it refuses runs next', async () => {
  const t = await loaded({ profile: steering('_mock/steer') });
  t.send('run');
  const r = await t.request();
  t.send('use yarn', { mode: 'steer' });
  await until(() => t.rows.filter((x) => x.kind === 'user_message').at(-1).status === 'completed');
  assert.equal(t.row('user_message').turn_id, `turn:mock:${uuid(1)}`);
  t.respond(r, { decision: 'accept' });
  await t.ended(1);
  assert.equal(t.agent.got('session/prompt').length, 1);
  assert.equal(t.bridge.waitingMessages, 0);

  const refused = await loaded({ profile: steering('_mock/none') });
  refused.send('run');
  const q = await refused.request();
  refused.send('say mine', { mode: 'steer' });
  await until(() => refused.row('user_message').delivery === 'queue');
  refused.respond(q, { decision: 'accept' });
  await refused.ended(2);
  assert.equal(texts(refused).at(-1), 'mine');
  valid(t); valid(refused);
});

test('a steer the turn ended without an answer to runs next, once', async () => {
  const t = await loaded({ profile: steering('_mock/steer'), config: { ignore: ['_mock/steer'] } });
  t.send('run');
  const r = await t.request();
  t.send('say mine', { mode: 'steer' });
  await quiet();
  t.respond(r, { decision: 'accept' });
  await t.ended(1);
  await quiet();
  assert.equal(t.agent.got('session/prompt').length, 1);
  t.clock.advance(STEER_ANSWER_GRACE_MS);
  await t.ended(2);
  assert.equal(texts(t).at(-1), 'mine');
  assert.equal(t.agent.got('session/prompt').length, 2);
  valid(t);
});

test('a steer on its way when the process is stopped runs in the next one; when it dies, it is cancelled', async () => {
  const profile = steering('_mock/steer');
  const ignoring = { ignore: ['_mock/steer'] };
  const t = await loaded({ profile, config: [ignoring, {}] });
  t.send('run');
  await t.request();
  t.send('say mine', { mode: 'steer' });
  await quiet();
  t.bridge.forceStop();
  await t.ended(2);
  assert.deepEqual(t.ofType('turn.completed').map((p) => p.status), ['interrupted', 'completed']);
  assert.equal(texts(t).at(-1), 'mine');
  const dead = await loaded({ profile, config: ignoring });
  dead.send('run');
  await dead.request();
  dead.send('say mine', { mode: 'steer' });
  await quiet();
  dead.mock.last.end(1);
  await until(() => dead.fatal.length);
  assert.equal(dead.rows.find((r) => r.text === 'say mine').status, 'cancelled');
  valid(t); valid(dead);
});

test('close stops the process, cancels what waits, and can be called twice', async () => {
  const t = await loaded({ config: { outlivesStdin: true } });
  t.send('hang');
  t.send('say never', { mode: 'queue' });
  await until(() => t.agent.got('session/prompt').length);
  const closing = t.bridge.close();
  assert.equal(t.bridge.close(), closing);
  assert.match(t.bridge.handle({ op: 'interrupt' }), /stopping/);
  assert.equal(last(t).status, 'interrupted');
  assert.equal(t.rows.find((r) => r.text === 'say never').status, 'cancelled');
  t.clock.advance(2_000);
  await closing;
  await t.bridge.done;
  assert.deepEqual(t.mock.last.signals, ['SIGTERM']);
  assert.deepEqual(t.fatal, []);
  await assert.rejects(t.bridge.load(), /stopping/);
  valid(t);
});

test('close while it loads, and before', async () => {
  const t = start({ config: { ignore: ['session/new'] } });
  const failed = t.bridge.load().catch((e) => e);
  await until(() => t.mock.last && t.agent.got('session/new').length);
  await t.bridge.close();
  assert.ok(await failed instanceof Error);
  assert.ok(t.mock.last.ended);
  await start().bridge.close();
});

test('a force stop while it loads fails the message, and the next one starts again', async () => {
  const t = start({ config: [{ ignore: ['session/new'] }, {}] });
  t.send('say one');
  await until(() => t.mock.last && t.agent.got('session/new').length);
  t.bridge.forceStop();
  await t.ended(1);
  assert.match(last(t).failure.message, /force stopped before the turn started/);
  assert.equal((await t.turn('say two')).status, 'completed');
  assert.equal(t.mock.spawns.length, 2);
});

test('there is no background work to stop', async () => {
  const t = await loaded();
  assert.deepEqual(await t.bridge.stopTask('x'), { task_id: 'x', stopped: false, reason: 'unknown_task' });
  assert.deepEqual(await t.bridge.stopAllTasks(), []);
  assert.deepEqual(t.bridge.translator.liveTasks, []);
});
