// What an ACP agent may do beyond one prompt, one turn (crow#2044): take a
// prompt into the turn that runs, begin turns by itself, leave a call running
// after its turn, end one that failed as if it hadn't, and send a subagent's
// calls as its own. The agent is the mock (fixtures/acp/mock-agent.mjs), so
// nothing here is one vendor's. Antigravity does all of it
// (antigravity-profile.test.mjs).

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, existsSync, rmSync, writeFileSync } from 'node:fs';
import { spawn } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { SELF_TURN_CODE, SELF_TURN_QUIET_MS, SELF_TURN_STOPPED_MS, failureOf } from './acp-events.mjs';
import { createAgentOwner } from './agent-owner.mjs';
import { RETIRED_EXIT_WAIT_MS } from './codex-bridge.mjs';
import { INTERRUPT_TIMEOUT_MS } from './bridge.mjs';
import { contractErrors, quiet, startBridge, until, uuid } from './fixtures/acp/harness.mjs';
import { PERMISSION_OPTIONS } from './fixtures/acp/mock-agent.mjs';
import { mockProfile } from './fixtures/acp/profiles.mjs';

const usage = (a) => (a.usage ? { input: a.usage.in, output: a.usage.out } : null);
const profile = (more) => mockProfile({
  promptsJoin: true, startsTurns: true, oneProcess: true, rejectionEndsTurn: true, usage, leftRunning: (call) => !!(call.rawInput && call.rawInput.daemon),
  turnEnd: ({ lastChunk, declined }) => (lastChunk.startsWith('ERROR ') ? { failure: failureOf({ status: Number(lastChunk.slice(6)), message: lastChunk }) } : declined ? { declined: true } : null),
  ...more,
});

async function loaded({ config = {}, more = {}, ...rest } = {}) {
  const t = startBridge({ profile: profile(more), config: Array.isArray(config) ? config : { joins: true, ...config }, ...rest });
  await t.bridge.load();
  /** An update with no prompt behind it, or anywhere else. */
  t.say = async (update) => { t.agent.update('s1', update); await quiet(5); };
  t.text = (text, more2 = {}) => t.say({ sessionUpdate: 'agent_message_chunk', content: { type: 'text', text }, ...more2 });
  t.call = (id, status, more2 = {}) => t.say({ sessionUpdate: 'tool_call_update', toolCallId: id, title: `make ${id}`, kind: 'execute', status, ...more2 });
  t.statuses = () => t.ofType('turn.completed').map((p) => p.status);
  t.quiet = async (ms = SELF_TURN_QUIET_MS) => { t.clock.advance(ms); await quiet(); };
  return t;
}
const texts = (t) => t.rows.filter((r) => r.kind === 'assistant_message').map((r) => r.text);
const valid = (t) => assert.deepEqual(t.events.map(contractErrors).filter(Boolean), []);

// --- A prompt into the running turn ------------------------------------------------

test('a steer goes into the turn as a prompt of its own: one turn, both usages, the call goes on', async () => {
  const t = await loaded({ config: { usage: { in: 100, out: 5 } } });
  t.send('run');
  const r = await t.request();
  t.send('use yarn', { mode: 'steer' });
  await until(() => t.agent.got('session/prompt').length === 2);
  await quiet();
  assert.equal(t.row('tool_call').status, 'waiting', 'the first prompt\'s answer is not the turn\'s end');
  assert.deepEqual(t.statuses(), []);
  assert.deepEqual([t.row('user_message').status, t.row('user_message').delivery, t.row('user_message').turn_id], ['completed', 'steer', `turn:mock:${uuid(1)}`]);
  assert.equal(t.bridge.waitingMessages, 0);
  t.respond(r, { decision: 'accept' });
  await t.ended(1);
  await quiet();
  const [end] = t.ofType('turn.completed');
  assert.deepEqual([end.status, end.usage.total_input_tokens, end.usage.output_tokens], ['completed', 200, 10]);
  assert.equal(t.row('tool_call').status, 'completed');
  assert.equal(t.ofType('turn.started').length, 1);
  assert.equal((await t.turn('say on')).usage.total_input_tokens, 100, 'the next turn starts from nothing');
  assert.equal(t.agent.got('session/prompt').length, 3, 'the steer ran once');
  valid(t);
});

test('two steers go into one turn, and it can still be interrupted', async () => {
  const t = await loaded();
  t.send('wait');
  await until(() => texts(t).length || t.agent.got('session/prompt').length);
  await quiet();
  t.send('one', { mode: 'steer' });
  t.send('two', { mode: 'steer' });
  await until(() => t.agent.got('session/prompt').length === 3);
  await quiet();
  assert.deepEqual(t.rows.filter((r) => r.kind === 'user_message').map((r) => r.status), ['completed', 'completed', 'completed']);
  t.bridge.handle({ op: 'interrupt' });
  await t.ended(1);
  await quiet();
  assert.deepEqual(t.statuses(), ['interrupted']);
  assert.equal(t.agent.got('session/prompt').length, 3);
  valid(t);
});

test('a steer the agent refuses runs next; one it had taken fails the turn', async () => {
  const t = await loaded({ config: { joins: 'refused' } });
  t.send('run');
  const r = await t.request();
  t.send('say mine', { mode: 'steer' });
  await until(() => t.row('user_message').delivery === 'queue');
  assert.equal(t.row('tool_call').status, 'waiting');
  t.respond(r, { decision: 'accept' });
  await t.ended(2);
  assert.deepEqual(t.statuses(), ['completed', 'completed']);
  assert.equal(texts(t).at(-1), 'mine');
  valid(t);

  const taken = await loaded({ config: { ignore: ['session/prompt'] } });
  taken.send('say one');
  await until(() => taken.agent.received.filter((m) => m.method === 'session/prompt').length === 1);
  taken.send('say two', { mode: 'steer' });
  await until(() => taken.agent.received.filter((m) => m.method === 'session/prompt').length === 2);
  const [first, second] = taken.agent.received.filter((m) => m.method === 'session/prompt');
  taken.agent.send({ id: first.id, result: { stopReason: 'end_turn' } });
  await quiet();
  assert.deepEqual(taken.statuses(), []);
  taken.agent.send({ id: second.id, error: { code: -32603, message: 'gone wrong' } });
  await taken.ended(1);
  assert.equal(taken.ofType('turn.completed')[0].failure.message, 'gone wrong');
  valid(taken);
});

test('an earlier prompt that fails is named, and the turn goes on under the later one', async () => {
  const t = await loaded({ config: { ignore: ['session/prompt'] } });
  t.send('say one');
  await until(() => t.bridge.translator.openTurnId);
  t.send('say two', { mode: 'steer' });
  await until(() => t.agent.received.filter((m) => m.method === 'session/prompt').length === 2);
  const [first, second] = t.agent.received.filter((m) => m.method === 'session/prompt');
  t.agent.send({ id: first.id, error: { code: -32603, message: 'odd' } });
  await quiet();
  assert.deepEqual(t.statuses(), []);
  assert.equal(t.notices('prompt_failed').length, 1);
  t.agent.send({ id: second.id, result: { stopReason: 'end_turn' } });
  await t.ended(1);
  assert.deepEqual(t.statuses(), ['completed']);
  valid(t);
});

test('a steer the agent hadn\'t answered: force stop runs it in the next process, a crash and a close cancel it', async () => {
  const stuck = { ignore: ['session/prompt'] };
  const begin = async (config) => {
    const t = await loaded({ config });
    t.send('say one');
    await until(() => t.bridge.translator.openTurnId);
    t.send('say mine', { mode: 'steer' });
    await quiet();
    assert.equal(t.bridge.waitingMessages, 1);
    return t;
  };
  const stopped = await begin([stuck, {}]);
  stopped.bridge.forceStop();
  await stopped.ended(2);
  assert.deepEqual(stopped.statuses(), ['interrupted', 'completed']);
  assert.equal(texts(stopped).at(-1), 'mine');
  const crashed = await begin(stuck);
  crashed.mock.last.end(1);
  await until(() => crashed.fatal.length);
  const closed = await begin(stuck);
  await closed.bridge.close();
  for (const t of [crashed, closed]) {
    assert.equal(t.row('user_message').status, 'cancelled');
    assert.deepEqual(t.statuses(), ['interrupted']);
  }
  for (const t of [stopped, crashed, closed]) valid(t);
});

test('a steer with an image waits for an agent that takes none, and fails as its own turn', async () => {
  const t = await loaded({ config: { image: false } });
  t.send('run');
  const r = await t.request();
  t.send(undefined, { mode: 'steer', content: [{ type: 'text', text: 'look' }, { type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'iVBORw0KGgo=' } }] });
  assert.equal(t.row('user_message').delivery, 'queue');
  t.respond(r, { decision: 'accept' });
  await t.ended(2);
  assert.deepEqual(t.statuses(), ['completed', 'failed']);
});

// --- A turn the agent starts by itself -----------------------------------------------

test('text with no prompt open is a turn, which ends after a quiet time and says that this is a guess', async () => {
  const t = await loaded();
  await t.turn('say hi');
  await t.text('The build ended.');
  const [, self] = t.ofType('turn.started');
  assert.equal(self.user_item_id, undefined);
  await t.quiet(SELF_TURN_QUIET_MS - 1);
  assert.equal(t.bridge.translator.openTurnId, self.turn_id);
  await t.quiet(1);
  assert.deepEqual(t.statuses(), ['completed', 'completed']);
  assert.equal(t.row('assistant_message').turn_id, self.turn_id);
  const [notice] = t.notices(SELF_TURN_CODE);
  assert.equal(notice.turn_id, self.turn_id);
  assert.match(notice.text, /doesn't say when such a turn ends.*quiet for 30 s.*may still be working/);
  assert.equal(t.ofType('turn.completed')[1].duration_ms, 0, 'the quiet time isn\'t work');
  // It goes on after all: another turn, with an id of its own.
  await t.text('And more.');
  await t.quiet();
  assert.equal(new Set(t.ofType('turn.started').map((p) => p.turn_id)).size, 3);
  assert.equal(t.clock.pendingTimers, 0);
  valid(t);
});

test('one before the first message of a session, too', async () => {
  const t = await loaded({ options: { resume: 's1' } });
  await t.text('A schedule fired.');
  await t.quiet();
  assert.deepEqual(t.statuses(), ['completed']);
  assert.deepEqual(texts(t), ['A schedule fired.']);
});

test('each word, a running call and an open request put its end off', async () => {
  const t = await loaded();
  for (let i = 0; i < 4; i += 1) { await t.text(`${i}`, { messageId: 'm1' }); await t.quiet(SELF_TURN_QUIET_MS - 1); }
  await t.call('a', 'in_progress');
  await t.quiet(10 * SELF_TURN_QUIET_MS);
  assert.deepEqual(t.statuses(), [], 'the call still runs');
  const answered = t.agent.request('session/request_permission', { sessionId: 's1', toolCall: { toolCallId: 'a' }, options: PERMISSION_OPTIONS });
  const r = await t.request();
  await t.quiet(100 * SELF_TURN_QUIET_MS);
  assert.deepEqual(t.statuses(), [], 'the operator hasn\'t answered');
  assert.equal(t.respond(r, { decision: 'accept' }), null);
  await answered;
  await t.call('a', 'completed');
  await t.quiet(SELF_TURN_QUIET_MS - 1);
  assert.deepEqual(t.statuses(), []);
  await t.quiet(1);
  assert.deepEqual(t.statuses(), ['completed']);
  assert.equal(t.ofType('turn.started').length, 1);
  valid(t);
});

test('a request with nothing before it opens one', async () => {
  const t = await loaded();
  await t.turn('say hi');
  t.agent.request('session/request_permission', { sessionId: 's1', toolCall: { toolCallId: 'z', title: 'rm', kind: 'execute' }, options: PERMISSION_OPTIONS });
  const r = await t.request();
  assert.equal(r.turn_id, t.ofType('turn.started')[1].turn_id);
  t.respond(r, { decision: 'decline' });
  await t.call('z', 'failed');
  await t.quiet(SELF_TURN_STOPPED_MS);
  assert.deepEqual(t.statuses(), ['completed', 'interrupted']);
  assert.equal(t.notices('turn_ended_by_decline').length, 1);
  assert.equal(t.notices(SELF_TURN_CODE).length, 0);
  valid(t);
});

test('what isn\'t work opens none: a title, a repeat, more of a row that is over, and an agent that never starts turns', async () => {
  const t = await loaded();
  t.send('run');
  t.respond(await t.request(), { decision: 'accept' });
  await t.ended(1);
  await t.say({ sessionUpdate: 'session_info_update', title: 'x' });
  await t.say({ sessionUpdate: 'usage_update', used: 5, size: 10 });
  await t.call('call_1', 'completed');
  await t.text('');
  assert.equal(t.ofType('turn.started').length, 1);
  const plain = await loaded({ more: { startsTurns: false } });
  await plain.turn('say hi');
  await plain.text('late');
  assert.equal(plain.ofType('turn.started').length, 1);
  assert.equal(plain.row('assistant_message').turn_id, `turn:mock:${uuid(1)}`, 'it goes with the last turn, as before');
});

test('a message waits for it, or goes into it and ends it', async () => {
  const waits = await loaded();
  await waits.text('Woken.');
  waits.send('say mine');
  assert.deepEqual([waits.row('user_message').status, waits.row('user_message').delivery], ['pending', 'queue']);
  await quiet();
  assert.equal(waits.agent.got('session/prompt').length, 0);
  await waits.quiet();
  await waits.ended(2);
  assert.equal(texts(waits).at(-1), 'mine');

  const joins = await loaded();
  await joins.text('Woken.');
  await joins.call('a', 'in_progress');
  joins.send('run', { mode: 'steer' });
  const r = await joins.request();
  await joins.quiet(10 * SELF_TURN_QUIET_MS);
  assert.deepEqual(joins.statuses(), [], 'its end is the answer now, not the clock');
  await joins.call('a', 'completed');
  joins.respond(r, { decision: 'accept' });
  await joins.ended(1);
  assert.equal(joins.ofType('turn.started').length, 1);
  assert.deepEqual(joins.rows.map((x) => x.turn_id), joins.rows.map(() => joins.ofType('turn.started')[0].turn_id));
  assert.deepEqual([joins.statuses(), joins.notices(SELF_TURN_CODE).length], [['completed'], 0]);
  assert.equal((await joins.turn('say on')).status, 'completed');
  valid(waits); valid(joins);
});

test('a message that goes into it runs with the mode, model and effort chosen since', async () => {
  const t = await loaded({ options: { permissionMode: 'acceptEdits' } });
  await t.text('Woken.');
  const before = t.agent.received.length;
  t.bridge.setOptions({ permission_mode: 'default', model: 'big', effort: 'high' });
  await quiet();
  assert.equal(t.agent.received.length, before, 'the turn goes on as it began');
  t.send('say mine', { mode: 'steer' });
  await t.ended(1);
  const sent = t.agent.received.slice(before);
  const at = sent.findIndex((m) => m.method === 'session/prompt');
  assert.ok(at > 0);
  assert.deepEqual(sent.slice(at + 1), [], 'nothing is left for after it');
  assert.deepEqual(sent.slice(0, at).map((m) => m.params.modeId || m.params.value), ['default', 'big', 'high', 'default']);
  assert.equal(t.ofType('turn.started').length, 1);
  assert.equal(t.row('user_message').delivery, 'steer');
  valid(t);
});

test('an agent that refuses the mode never gets the message', async () => {
  const t = await loaded({ config: { errors: { 'session/set_mode': { code: -32001, message: 'busy' } } } });
  await t.text('Woken.');
  t.bridge.setOptions({ permission_mode: 'plan' });
  t.send('say mine', { mode: 'steer' });
  await t.ended(2);
  assert.deepEqual(t.statuses(), ['completed', 'failed']);
  assert.equal(t.agent.got('session/prompt').length, 0);
  valid(t);
});

test('a Stop while a message is on its way into it stops both, and what waits runs after', async () => {
  const t = await loaded({ config: { ignore: ['session/set_mode'] } });
  await t.text('Woken.');
  t.bridge.setOptions({ permission_mode: 'plan' });
  t.send('say mine', { mode: 'steer' });
  await until(() => t.agent.received.some((m) => m.method === 'session/set_mode'));
  t.bridge.handle({ op: 'interrupt' });
  const [asked] = t.agent.received.filter((m) => m.method === 'session/set_mode');
  t.agent.send({ id: asked.id, result: {} });
  await quiet();
  assert.equal(t.agent.received.filter((m) => m.method === 'session/cancel').length, 1);
  assert.equal(t.row('user_message').status, 'cancelled');
  t.send('say next');
  await t.quiet(SELF_TURN_STOPPED_MS);
  await t.ended(2);
  assert.deepEqual(t.statuses(), ['interrupted', 'completed']);
  assert.equal(t.agent.got('session/prompt').length, 1);
  assert.equal(texts(t).at(-1), 'next');
  assert.equal(t.clock.pendingTimers, 0);
  valid(t);
});

test('one that begins while a message is on its way takes the message in', async () => {
  const t = await loaded();
  const { translator } = t.bridge;
  t.send('say mine');
  t.agent.update('s1', { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'Woken.' }, messageId: 'w' });
  await t.ended(1);
  await quiet();
  assert.equal(translator.openTurnId, null);
  assert.equal(t.ofType('turn.started').length, 1);
  assert.equal(t.row('user_message').status, 'completed');
  assert.equal(t.agent.got('session/prompt').length, 1);
  valid(t);
});

test('a message that can\'t start while one is open gets a turn of its own, and the open one is closed', async () => {
  const t = await loaded({ config: { image: false } });
  t.send(undefined, { content: [{ type: 'text', text: 'look' }, { type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'iVBORw0KGgo=' } }] });
  t.agent.update('s1', { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'Woken.' } });
  await t.ended(2);
  assert.deepEqual(t.statuses(), ['completed', 'failed']);
  assert.equal(t.clock.pendingTimers, 0);
  valid(t);
});

test('interrupted, it is cancelled and ends soon; with a call still running it doesn\'t, and that is said', async () => {
  const t = await loaded();
  await t.text('Woken.');
  t.bridge.handle({ op: 'interrupt' });
  await quiet();
  assert.equal(t.agent.received.filter((m) => m.method === 'session/cancel').length, 1);
  await t.quiet(SELF_TURN_STOPPED_MS);
  assert.deepEqual(t.statuses(), ['interrupted']);
  assert.equal(t.notices(SELF_TURN_CODE).length, 0);
  await t.text('More.');
  await t.call('a', 'in_progress');
  t.bridge.handle({ op: 'interrupt' });
  await t.quiet(INTERRUPT_TIMEOUT_MS);
  assert.deepEqual(t.statuses(), ['interrupted']);
  assert.equal(t.notices('interrupt_unresponsive').length, 1);
  t.bridge.forceStop();
  assert.deepEqual(t.statuses(), ['interrupted', 'interrupted']);
  assert.equal(t.row('tool_call').status, 'interrupted');
  valid(t);
});

test('one that fails says so, and one cut by a crash is interrupted', async () => {
  const t = await loaded();
  await t.text('ERROR 500');
  await t.quiet(SELF_TURN_STOPPED_MS);
  assert.equal(t.ofType('turn.completed')[0].failure.class, 'provider_error');
  await t.text('Woken.');
  t.mock.last.end(1);
  await until(() => t.fatal.length);
  assert.deepEqual(t.statuses(), ['failed', 'interrupted']);
  assert.equal(t.clock.pendingTimers, 0);
  valid(t);
});

// --- Calls that go on, and turns that ended otherwise --------------------------------

test('a call that goes on after its turn stays open as a task, is named, and says how it ended later', async () => {
  const t = await loaded({ config: { ignore: ['session/prompt'] } });
  t.send('serve');
  await until(() => t.bridge.translator.openTurnId);
  const daemon = { rawInput: { command: 'serve', daemon: true } };
  await t.call('d', 'in_progress', daemon);
  await t.call('w', 'in_progress');
  t.agent.send({ id: t.agent.received.at(-1).id, result: { stopReason: 'end_turn' } });
  await t.ended(1);
  const status = (id) => t.rows.find((r) => r.item_id.endsWith(id)).status;
  const live = () => t.bridge.translator.liveTasks.map((x) => x.task_id.split(':').at(-1));
  assert.deepEqual(live(), ['d'], 'crowd and the runner see that it still runs');
  assert.deepEqual([status(':d'), status(':w')], ['running', 'interrupted']);
  assert.match(t.notices('left_running')[0].text, /Mock left this running: make d\. It can start a turn by itself/);
  await t.call('d', 'in_progress', daemon);
  await t.call('d', 'failed', { content: [{ type: 'content', content: { type: 'text', text: 'port in use' } }] });
  assert.equal(status(':d'), 'failed');
  assert.deepEqual(live(), []);
  assert.deepEqual(t.ofType('task.updated').map((x) => [x.kind, x.status, x.description, x.item_id === x.task_id, !!x.ended_at]), [['shell', 'running', 'serve', true, false], ['shell', 'failed', 'serve', true, true]]);
  assert.equal(t.rows.find((r) => r.item_id.endsWith(':d')).output_text, 'port in use');
  assert.equal(t.ofType('turn.started').length, 1, 'its end alone is no turn');
  assert.equal(t.bridge.translator.held.items, 0);
  valid(t);
});

test('a stop ends each such call and its task, once', async () => {
  const t = await loaded({ config: { ignore: ['session/prompt'] } });
  t.send('serve');
  await until(() => t.bridge.translator.openTurnId);
  for (const id of ['a', 'b']) await t.call(id, 'in_progress', { rawInput: { daemon: true } });
  t.agent.send({ id: t.agent.received.at(-1).id, result: { stopReason: 'end_turn' } });
  await t.ended(1);
  const { translator } = t.bridge;
  assert.deepEqual([translator.held.items, translator.liveTasks.length], [2, 2]);
  for (let i = 0; i < 2; i += 1) await t.call('a', 'completed');
  assert.equal(translator.liveTasks.length, 1);
  t.bridge.forceStop();
  assert.deepEqual([translator.held.items, translator.liveTasks], [0, []]);
  assert.deepEqual(t.ofType('task.updated').map((x) => [x.task_id.slice(-2), x.status]), [[':a', 'running'], [':b', 'running'], [':a', 'completed'], [':b', 'interrupted']]);
  assert.equal(t.ofType('turn.started').length, 1);
  valid(t);
});

test('such a call that the process\'s end cuts was never left running, and only the client\'s own process can be', async () => {
  const daemon = { rawInput: { command: 'serve', daemon: true } };
  for (const end of [(t) => t.bridge.forceStop(), (t) => t.mock.last.end(1), (t) => t.bridge.close()]) {
    const t = await loaded({ config: { ignore: ['session/prompt'] } });
    t.send('serve');
    await until(() => t.bridge.translator.openTurnId);
    await t.call('d', 'in_progress', daemon);
    end(t);
    await until(() => t.statuses().length);
    assert.equal(t.rows.find((r) => r.kind === 'tool_call').status, 'interrupted');
    assert.deepEqual([t.notices('left_running').length, t.ofType('task.updated').length], [0, 0]);
    valid(t);
  }
});

test('Crow can\'t stop one alone, and says so; a wait of the agent\'s is a monitor', async () => {
  const t = await loaded({ config: { ignore: ['session/prompt'] } });
  t.send('serve');
  await until(() => t.bridge.translator.openTurnId);
  await t.call('s', 'in_progress', { name: 'schedule', kind: 'other', rawInput: { daemon: true, prompt: 'secret words' } });
  t.agent.send({ id: t.agent.received.at(-1).id, result: { stopReason: 'end_turn' } });
  await t.ended(1);
  const [task] = t.bridge.translator.liveTasks;
  assert.deepEqual([task.kind, task.description], ['monitor', 'schedule']);
  assert.deepEqual(await t.bridge.stopTask(task.task_id), { task_id: task.task_id, stopped: false, reason: 'unsupported' });
  assert.equal((await t.bridge.stopTask('x')).reason, 'unknown_task');
  assert.deepEqual(await t.bridge.stopAllTasks(), [{ task_id: task.task_id, stopped: false, reason: 'unsupported' }]);
  valid(t);
});

test('end_turn after a failure or a decline isn\'t a turn that went well', async () => {
  const t = await loaded();
  assert.deepEqual((await t.turn('say ERROR 401')).failure, { class: 'permission_error', message: 'ERROR 401', retryable: false });
  assert.equal((await t.turn('say it said ERROR 401')).status, 'completed');
  const declines = async (more) => {
    const d = await loaded({ config: { ignore: ['session/prompt'] } });
    d.send('x');
    await until(() => d.bridge.translator.openTurnId);
    const { id } = d.agent.received.at(-1);
    d.agent.request('session/request_permission', { sessionId: 's1', toolCall: { toolCallId: 'c', kind: 'execute' }, options: PERMISSION_OPTIONS });
    d.respond(await d.request(), { decision: 'decline' });
    await d.call('c', 'failed');
    if (more) await d.text('I will do without.');
    d.agent.send({ id, result: { stopReason: 'end_turn' } });
    await d.ended(1);
    valid(d);
    return [d.statuses()[0], d.notices('turn_ended_by_decline').length];
  };
  assert.deepEqual(await declines(false), ['interrupted', 1]);
  assert.deepEqual(await declines(true), ['completed', 0]);
});

// --- Subagents whose calls come as the agent's own -------------------------------------

const sub = profile({
  subagentCallsReturn: true, sessionOf: (p) => (/^(sub\d):/.exec(p.update.toolCallId || '') || [])[1] || null, requestSession: (p) => (/^(sub\d):/.exec((p.toolCall || {}).toolCallId || '') || [])[1] || null,
  read: (method, p) => { const s = /^(sub\d):/.exec((p.update || {}).toolCallId || ''); return s ? [{ type: 'subagent', session: s[1], parent: p.sessionId }] : []; },
  tool: (c) => (c.title === 'spawn' ? { kind: 'task' } : {}),
});

test('a subagent\'s calls go under the one call that can have started it, else under a row that says it isn\'t known', async () => {
  const t = await loaded({ more: sub, config: { ignore: ['session/prompt'] } });
  t.send('delegate');
  await until(() => t.bridge.translator.openTurnId);
  const { id } = t.agent.received.at(-1);
  const spawnCall = (n) => t.say({ sessionUpdate: 'tool_call', toolCallId: n, title: 'spawn', kind: 'other', status: 'completed' });
  await spawnCall('one');
  await t.call('sub1:x', 'in_progress');
  await spawnCall('two');
  await spawnCall('three');
  await t.call('sub2:x', 'in_progress');
  await t.call('sub2:y', 'completed');
  await t.call('sub1:x', 'completed');
  const parent = (row) => t.rows.find((r) => r.item_id.endsWith(row)).parent_item_id;
  assert.equal(parent('sub1:x'), 'item:mock:s1:one');
  assert.equal(parent('sub2:x'), 'item:mock:sub2:subagent');
  assert.equal(parent('sub2:y'), parent('sub2:x'));
  const own = t.rows.find((r) => r.item_id === 'item:mock:sub2:subagent');
  assert.deepEqual([own.tool_kind, own.parent_item_id], ['task', undefined]);
  assert.match(own.input.description, /doesn't say which call started it/);
  t.agent.send({ id, result: { stopReason: 'end_turn' } });
  await t.ended(1);
  assert.equal(t.notices('subagent_rows_left_out').length, 0);
  assert.equal(t.rows.find((r) => r.item_id.endsWith('sub2:x')).status, 'interrupted');
  valid(t);
});

test('a subagent that asks with no turn open opens one, and the request is about its call', async () => {
  const t = await loaded({ more: sub });
  t.agent.request('session/request_permission', { sessionId: 's1', toolCall: { toolCallId: 'sub1:x', kind: 'execute' }, options: PERMISSION_OPTIONS });
  const r = await t.request();
  assert.match(r.turn_id, /-self1$/);
  t.respond(r, { decision: 'accept' });
  await t.call('sub1:z', 'completed');
  await t.quiet();
  assert.deepEqual(t.statuses(), ['completed']);
  valid(t);
});

// --- One process for one conversation -----------------------------------------------------

test('a process that won\'t end holds the next one back, and the message says why', async () => {
  const t = await loaded({ config: [{ ignoresSigterm: true, outlivesStdin: true }, {}] });
  const { end, client } = t.mock.spawns[0];
  t.send('hang');
  await until(() => t.agent.got('session/prompt').length);
  // Not even SIGKILL ends it (a process stuck in the kernel).
  client.retire = () => {};
  t.bridge.forceStop();
  t.send('say mine');
  await quiet();
  t.clock.advance(RETIRED_EXIT_WAIT_MS);
  await t.ended(2);
  assert.equal(t.mock.spawns.length, 1, 'no second process');
  assert.match(t.ofType('turn.completed')[1].failure.message, /earlier Mock process of this session is still running, and two of them must not run one conversation/);
  end(0);
  await quiet();
  assert.equal((await t.turn('say again')).status, 'completed');
  assert.equal(t.mock.spawns.length, 2);
  valid(t);
});

test('a process an earlier runner left behind is waited for, then named', async () => {
  let gone = false;
  const owner = { gone: async () => gone, claim: async () => {}, release: () => {} };
  const t = startBridge({ profile: profile(), owner });
  await assert.rejects(t.bridge.load(), /still running/);
  assert.equal(t.mock.spawns.length, 0);
  gone = true;
  await t.bridge.load();
  assert.equal(t.mock.spawns.length, 1);
});

test('the owner file names a real process, and a pid that is another process now is no owner', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'crow-owner-'));
  const file = join(dir, 'rt', 's.agent');
  const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });
  const exited = new Promise((r) => { child.on('exit', r); });
  try {
    const logs = [];
    const owner = createAgentOwner({ file, log: (l) => logs.push(l) });
    assert.equal(await owner.gone(), true, 'no file');
    await owner.claim(child.pid);
    assert.equal(await owner.gone({ timeoutMs: 150 }), false);
    assert.match(logs[0], new RegExp(`pid ${child.pid}\\) is still running`));
    owner.release(child.pid + 1);
    assert.equal(existsSync(file), true, 'only its own process\'s');
    writeFileSync(file, JSON.stringify({ pid: child.pid, start: 1 }));
    assert.equal(await owner.gone({ timeoutMs: 150 }), true, 'the pid was used again');
    await owner.claim(child.pid);
    const waiting = owner.gone();
    child.kill('SIGKILL');
    await exited;
    assert.equal(await waiting, true);
    owner.release(child.pid);
    assert.equal(existsSync(file), false);
    writeFileSync(file, 'not json');
    assert.equal(await owner.gone(), true);
  } finally {
    child.kill('SIGKILL');
    rmSync(dir, { recursive: true, force: true });
  }
});
