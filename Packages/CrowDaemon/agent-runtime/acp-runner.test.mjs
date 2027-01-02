// An ACP agent behind the runner (crow#2041), registered as runner.mjs does
// Grok Build (crow#2042): the commands crowd sends, and what the runner makes
// of the bridge.

import test from 'node:test';
import assert from 'node:assert/strict';
import { acpStartProblem, createAcpBridge } from './acp-bridge.mjs';
import { createAcpClient } from './acp-client.mjs';
import { createRunner } from './runner-core.mjs';
import { createJournal } from './runner-journal.mjs';
import { mockSpawn } from './fixtures/acp/mock-agent.mjs';
import { mockProfile } from './fixtures/acp/profiles.mjs';
import { antigravityProfile } from './antigravity-profile.mjs';
import { grokProfile } from './grok-profile.mjs';
import { quiet, until, uuid } from './fixtures/acp/harness.mjs';
import { SESSION_ID, fakeClock } from './fixtures/harness.mjs';

function rig(config = {}, profile = mockProfile()) {
  const mock = mockSpawn(createAcpClient, config);
  const clock = fakeClock();
  const exits = [];
  const frames = [];
  const runner = createRunner({
    sessionId: SESSION_ID, runnerId: 'R1', versions: { bundle: 'b1', node: 'v22' }, journal: createJournal({ path: null }),
    harnesses: { mock: async () => ({ startProblem: (o, env) => acpStartProblem(profile, o, env), createBridge: (deps) => createAcpBridge({ ...deps, profile, spawnAgent: mock.spawnAgent }) }) },
    spawnClaude: () => { throw new Error('no claude in this test'); }, killGroup: () => true,
    now: clock.now, setTimer: clock.setTimeout, clearTimer: clock.clearTimeout, cleanupFiles: () => {}, closeServer: () => {}, exit: (code) => exits.push(code),
    env: { PATH: '/bin' }, pid: 4242, chromeDefault: () => false, loadHistory: () => { throw new Error('no transcript in this test'); },
  });
  const conn = { send(f) { frames.push(JSON.parse(JSON.stringify(f))); }, close() {} };
  runner.handleFrame(conn, { type: 'hello', protocol: 1, ack_through: 0 });
  let n = 0;
  return {
    runner, mock, clock, exits, frames, conn,
    events: () => frames.filter((f) => f.type === 'event').map((f) => f.event),
    async send(type, more = {}) {
      n += 1;
      const id = uuid(100 + n);
      runner.handleFrame(conn, { type, command_id: id, ...more });
      return until(() => frames.find((f) => f.type === 'result' && f.command_id === id), `the result of ${type}`);
    },
  };
}
const start = (options) => ({ options: { cwd: '/work', harness: 'mock', binary: '/bin/mock', ...options } });

test('a start that imports sends the earlier turns, then the session, then its result', async () => {
  const update = (sessionUpdate, text) => ({ sessionUpdate, content: { type: 'text', text } });
  const r = rig({ replay: [update('user_message_chunk', 'old'), update('agent_message_chunk', 'answer')] });
  const result = await r.send('start', start({ resume: 's9', import_history: true }));
  assert.equal(result.ok, true, JSON.stringify(result));
  assert.equal(r.mock.last.agent.got('session/load')[0].sessionId, 's9');
  assert.deepEqual(r.events().map((e) => e.type), ['item.upserted', 'turn.started', 'item.upserted', 'turn.completed', 'session.started']);
  assert.deepEqual(r.events().map((e) => e.runner_seq), [1, 2, 3, 4, 5]);
  // Without an import it resumes, with no replay.
  const plain = rig();
  assert.equal((await plain.send('start', start({ resume: 's9' }))).ok, true);
  assert.equal(plain.mock.last.agent.got('session/load').length, 0);
});

test('a message runs, the agent\'s own mode change is told once, and its crash ends the runner', async () => {
  const r = rig();
  await r.send('start', start({ permission_mode: 'plan' }));
  assert.equal((await r.send('message', { text: 'mode default' })).ok, true);
  await until(() => r.events().some((e) => e.type === 'turn.completed'));
  assert.deepEqual(r.events().filter((e) => e.payload.code === 'permission_mode').map((e) => e.payload.data), [{ permission_mode: 'default', previous: 'plan' }]);
  await r.send('message', { text: 'die' });
  // The runner waits a while for crowd to have every event.
  await until(() => { r.clock.advance(1000); return r.exits.length; });
  assert.notEqual(r.exits[0], 0);
  const end = r.events().at(-1);
  assert.deepEqual([end.type, end.payload.reason], ['session.ended', 'crashed']);
});

test('a command left running keeps an idle runner: it stops once that ended, and the turn it may wake had its chance', async () => {
  const r = rig({}, mockProfile({ startsTurns: true, leftRunning: (call) => !!call.rawInput.IsDaemon }));
  await r.send('start', start());
  const turns = (n) => until(() => r.events().filter((e) => e.type === 'turn.completed').length === n);
  await r.send('message', { text: 'serve' });
  await turns(1);
  const [task] = r.events().filter((e) => e.type === 'task.updated').map((e) => e.payload);
  assert.equal(task.status, 'running');
  // What a crowd that connects now is told.
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  assert.deepEqual(r.frames.filter((f) => f.type === 'welcome').at(-1).live_tasks, [task.task_id]);
  assert.equal((await r.send('shutdown', { reason: 'upgrade', when: 'idle' })).ok, true);
  r.clock.advance(3_600_000);
  await quiet();
  assert.equal(r.mock.last.ended, false, 'an hour later it still runs');
  r.mock.last.agent.update('s1', { sessionUpdate: 'tool_call_update', toolCallId: task.item_id.split(':').at(-1), status: 'completed' });
  await until(() => r.events().filter((e) => e.type === 'task.updated').length === 2);
  assert.equal(r.mock.last.ended, false);
  await until(() => { r.clock.advance(1000); return r.mock.last.ended; });
});

test('a start that can\'t work fails with its reason, and leaves no agent', async () => {
  const old = rig({ protocolVersion: 2 });
  const refused = await old.send('start', start());
  assert.equal(refused.ok, false);
  assert.match(JSON.stringify(refused), /mock didn't start: Mock speaks version 2 of the Agent Client Protocol\. Crow speaks version 1\./);
  assert.ok(old.mock.last.ended);
  const wrong = rig();
  assert.match(JSON.stringify(await wrong.send('start', start({ gateway: { base_url: 'https://g' } }))), /can't route Mock through a gateway/);
  await quiet();
  assert.equal(wrong.mock.spawns.length, 0);
});

test('a mode the agent hasn\'t runs as default, and the notice doesn\'t blame a missing sandbox', async () => {
  const r = rig({}, mockProfile({ modes: { default: 'default', plan: 'planning' } }));
  for (const [type, asked, label] of [['start', 'auto', 'Auto'], ['set_options', 'acceptEdits', 'Auto-accept edits']]) {
    const options = { permission_mode: asked };
    assert.equal((await r.send(type, type === 'start' ? start(options) : { options })).ok, true);
    const said = r.events().filter((e) => e.payload.code === 'permission_mode').at(-1).payload;
    assert.equal(said.text, `Crow can't run mock in ${label} mode. This session's permission mode is Supervised.`);
    assert.deepEqual(said.data, { permission_mode: 'default', previous: asked });
  }
  // One it has, and that only the operator can allow, keeps the sentence that says where.
  const sandboxed = rig();
  await sandboxed.send('start', start({ permission_mode: 'auto' }));
  assert.match(sandboxed.events().find((e) => e.payload.code === 'permission_mode').payload.text, /has no sandbox, so Auto is off unless you choose it/);
});

for (const [profile, version] of [[grokProfile, '2.1.0'], [antigravityProfile, '1.6.5']]) {
  test(`warm asks nothing of ${profile.name}: its start already opened the session`, async () => {
    const r = rig({ version }, { ...profile, versionOf: undefined });
    const started = await r.send('start', start({ resume: 's9' }));
    assert.equal(started.ok, true, JSON.stringify(started));
    await quiet();
    const count = () => [r.mock.spawns.length, r.mock.last.agent.received.length, r.events().length];
    const before = count();
    assert.equal((await r.send('warm')).ok, true);
    await quiet();
    assert.deepEqual(count(), before);
  });
}
