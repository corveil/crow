// Google Antigravity's profile (crow#2044): what `agy acp` does its own way,
// and its sign-in probe. Its recorded sessions (fixtures/antigravity, crow#2043)
// run through the whole bridge here. The other agent is the mock
// (fixtures/acp/mock-agent.mjs), or a stand-in executable.

import test from 'node:test';
import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { chmodSync, existsSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { createConnection } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { acpStartProblem } from './acp-bridge.mjs';
import { SELF_TURN_CODE } from './acp-events.mjs';
import { acpMode, acpVersionProblem } from './acp-profile.mjs';
import { probeAntigravityAccount } from './antigravity-account.mjs';
import { ANTIGRAVITY_SIGN_IN_HELP, antigravityProfile as profile } from './antigravity-profile.mjs';
import { ANTIGRAVITY_VERSION_FLOOR } from './antigravity-versions.mjs';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';
import { ACP_BRIEF } from './question-brief.mjs';
import { ANTIGRAVITY_GOLDENS, ANTIGRAVITY_RECORDINGS, contractErrors, playRecording, quiet, readRecording, recordings, startBridge } from './fixtures/acp/harness.mjs';
import { CONTRACT_FIXTURES, readContractFixture } from './fixtures/harness.mjs';

const FAKE_KEY = 'sk-citadel-TESTTESTTEST';
const FINAL = ['completed', 'failed', 'cancelled', 'interrupted'];
const VERSIONS = ['1.6.1', '1.6.5'];
const play = (file, more) => playRecording(file, { profile, from: ANTIGRAVITY_RECORDINGS, ...more });
const both = (scenario) => VERSIONS.map((v) => `${v}/${scenario}.ndjson`);
const statuses = (t) => t.ofType('turn.completed').map((p) => p.status);
const all = recordings(ANTIGRAVITY_RECORDINGS);

// --- The recordings ----------------------------------------------------------------

test('every antigravity-* golden is what its recording gives', async () => {
  const files = readdirSync(CONTRACT_FIXTURES).filter((f) => /^antigravity-.*\.json$/.test(f)).map((f) => f.replace('.json', '')).sort();
  assert.deepEqual(files, Object.keys(ANTIGRAVITY_GOLDENS).sort());
  for (const [name, file] of Object.entries(ANTIGRAVITY_GOLDENS)) assert.deepEqual((await play(file)).events, readContractFixture(`${name}.json`), name);
});

test('every recording: valid events, each turn over once, and nothing left open', async () => {
  assert.equal(all.length, 28);
  for (const { file } of all) {
    const t = await play(file);
    assert.deepEqual(t.events.map(contractErrors).filter(Boolean), [], file);
    assert.deepEqual(t.events.map((e) => e.runner_seq), t.events.map((_, i) => i + 1), file);
    const started = t.ofType('turn.started').map((p) => p.turn_id);
    assert.deepEqual(t.ofType('turn.completed').map((p) => p.turn_id).sort(), [...started].sort(), file);
    assert.equal(new Set(started).size, started.length, file);
    assert.deepEqual(t.rows.filter((r) => !FINAL.includes(r.status)), [], file);
    assert.equal(t.bridge.pendingCount, 0, file);
    assert.deepEqual(t.bridge.translator.liveTasks, [], file);
    assert.deepEqual(t.bridge.translator.held, { items: 0, coalescing: 0, streams: 0, requests: 0, children: 0, unclaimed: 0 }, file);
  }
});

test('both versions give the same rows, turns and requests', async () => {
  const shown = (t) => ({ turns: statuses(t), rows: t.rows.map((r) => [r.kind, r.status, r.tool_kind, !!r.parent_item_id]), asked: t.ofType('request.resolved').map((r) => [r.kind, r.decision, r.outcome]) });
  for (const { scenario } of all.filter((r) => r.version === '1.6.1')) {
    const [old, now] = await Promise.all(both(scenario).map((f) => play(f)));
    assert.deepEqual(shown(now), shown(old), scenario);
  }
});

test('a turn: an approval, two edits, a question on ACP\'s form, a steer and two interrupts', async () => {
  for (const file of both('turn')) {
    const t = await play(file);
    const tools = t.rows.filter((r) => r.kind === 'tool_call');
    const command = tools.find((r) => r.tool_kind === 'command');
    assert.equal(command.input.command, 'python3 -c "print(41+1)"');
    assert.deepEqual([command.output_text, command.result.exit_code], ['42\n', 0], 'without what `agy` puts before the output');
    assert.deepEqual(tools.filter((r) => r.tool_kind === 'file_change').map((r) => r.result.change), ['create', 'update']);
    // One card for the question, not a second one for its "Other" field.
    const [asked] = t.ofType('request.opened').filter((r) => r.kind === 'user_input');
    assert.equal(asked.questions.length, 1);
    assert.deepEqual(asked.questions[0].options.map((o) => o.label), ['Red', 'Blue']);
    assert.deepEqual(Object.values(t.ofType('request.resolved').find((r) => r.request_id === asked.request_id).answers), [['Blue']]);
    const steer = t.rows.find((r) => r.delivery === 'steer');
    assert.equal(steer.status, 'completed');
    assert.equal(t.rows.filter((r) => r.kind === 'user_message' && r.turn_id === steer.turn_id).length, 2, 'it is in a turn that has another message');
    assert.deepEqual(statuses(t).slice(-3), ['interrupted', 'interrupted', 'completed'], file);
    assert.ok(t.ofType('turn.completed').filter((p) => p.status === 'completed').every((p) => p.usage.total_input_tokens > 0));
  }
});

test('a turn that failed says so, though `agy` ends it with end_turn', async () => {
  for (const file of both('failed-requests')) {
    const ends = readRecording(file, ANTIGRAVITY_RECORDINGS).filter((l) => l.frame && l.frame.result && l.frame.result.stopReason);
    assert.ok(ends.length && ends.every((l) => ['end_turn', 'cancelled'].includes(l.frame.result.stopReason)), 'the recording names no failure');
    const failures = (await play(file)).ofType('turn.completed').map((p) => (p.failure ? [p.status, p.failure.class, /Error (\d+)/.exec(p.failure.message)[1]] : [p.status]));
    assert.deepEqual(failures, [
      ['failed', 'validation_error', '400'], ['failed', 'permission_error', '401'], ['failed', 'permission_error', '403'],
      // The rate limit, which `agy` retried without a word until the client gave up.
      ['interrupted'], ['failed', 'provider_error', '500'], ['failed', 'provider_error', '500'], ['completed'],
    ], file);
  }
});

test('a turn `agy` starts by itself ends in the view, and says how sure that is', async () => {
  for (const file of both('self-started')) {
    const t = await play(file);
    const own = t.ofType('turn.started').filter((p) => p.user_item_id === undefined);
    assert.equal(own.length, 2, file);
    const [notice] = t.notices(SELF_TURN_CODE);
    assert.equal(notice.turn_id, own[0].turn_id);
    assert.equal(t.ofType('turn.completed').find((p) => p.turn_id === own[0].turn_id).status, 'completed');
    assert.ok(t.rows.some((r) => r.turn_id === own[0].turn_id && r.tool_kind === 'command' && r.status === 'completed'));
  }
});

test('a subagent\'s calls that asked are under the call that started it', async () => {
  for (const file of [...both('subagent'), ...both('subagent-tools')]) {
    const t = await play(file);
    const tasks = t.rows.filter((r) => r.tool_kind === 'task');
    const under = t.rows.filter((r) => r.parent_item_id);
    assert.ok(tasks.length && under.length, file);
    for (const row of under) assert.ok(tasks.some((task) => task.item_id === row.parent_item_id), file);
    for (const task of tasks) assert.ok(task.input.prompt && task.input.description, file);
  }
});

test('an update that comes twice changes no row', async () => {
  for (const file of ['subagent', 'rejection', 'turn', 'plan-mode'].flatMap(both)) {
    const [once, twice] = [await play(file), await play(file, { twice: true })];
    // Text has no id of its own, so more of it can't be told from a repeat.
    const shown = (t) => t.rows.map((r) => (r.kind === 'assistant_message' ? { ...r, text: '' } : r));
    assert.deepEqual(shown(twice), shown(once), file);
  }
});

test('session/load gives the earlier turns once', async () => {
  for (const file of both('load')) {
    const t = await play(file);
    const h = await t.bridge.importHistory();
    assert.deepEqual(h.events.map(contractErrors).filter(Boolean), [], file);
    const turns = h.events.filter((e) => e.type === 'turn.completed');
    assert.ok(turns.length && turns.length === h.turnsTotal, file);
    assert.ok(turns.every((e) => e.payload.imported === true));
    assert.doesNotMatch(JSON.stringify(h.events), /Crow's Inbox/);
  }
});

// --- Starting ----------------------------------------------------------------------

test('a start: `agy acp`, and it doesn\'t update itself', async () => {
  const env = { PATH: '/bin', GEMINI_API_KEY: 'mine', AGY_CLI_DISABLE_AUTO_UPDATE: 'false' };
  const launched = await profile.launch({ env, runnerEnv: env, options: {} });
  assert.deepEqual(launched.args, ['acp']);
  assert.deepEqual(launched.env, { PATH: '/bin', GEMINI_API_KEY: 'mine', AGY_CLI_DISABLE_AUTO_UPDATE: 'true' }, 'the operator\'s own key is theirs to use');
});

test('the versions the probe ran and newer ones start; an older one doesn\'t, with the floor named', () => {
  assert.deepEqual(profile.versionFloors, [ANTIGRAVITY_VERSION_FLOOR]);
  for (const v of ['1.6.1', '1.6.5', '1.7.0', '2.0.0']) assert.equal(acpVersionProblem(profile, v), null, v);
  for (const v of ['1.6.0', '1.5.9', '0.9.9']) assert.match(acpVersionProblem(profile, v), /^Antigravity \S+ is older than 1\.6\.1/, v);
});

test('default, plan and accept-edits; the modes that ask nothing are default', () => {
  assert.deepEqual(['default', 'plan', 'acceptEdits'].map((m) => profile.modes[acpMode(profile, m)]), ['default', 'plan', 'accept-edits']);
  for (const m of ['auto', 'dontAsk', 'bypassPermissions']) assert.equal(acpMode(profile, m, true), 'default', m);
});

test('a gateway and a review are refused, each with a reason', () => {
  assert.match(acpStartProblem(profile, { gateway: { base_url: 'https://gw.example.test' } }, { [GATEWAY_KEY_ENV]: FAKE_KEY }), /can't route Antigravity through a gateway/);
  assert.match(acpStartProblem(profile, { review_isolation: true }, {}), /doesn't run reviews on Antigravity/);
  assert.equal(acpStartProblem(profile, {}, {}), null);
});

test('the brief goes on a new session, a resume and a load, and in no message', async () => {
  for (const [options, method] of [[{}, 'session/new'], [{ resume: 's9' }, 'session/resume'], [{ resume: 's9', importHistory: true }, 'session/load']]) {
    const t = startBridge({ profile, config: { version: '1.6.5' }, options });
    await t.bridge.load();
    assert.deepEqual(t.agent.got(method)[0]._meta, { antigravity: { systemPrompt: { append: ACP_BRIEF } } }, method);
    assert.equal(t.agent.got(method)[0].systemPrompt, undefined);
    await t.turn('say hi');
    assert.doesNotMatch(JSON.stringify(t.agent.got('session/prompt')), /Crow's Inbox/);
    assert.deepEqual(t.events.map(contractErrors).filter(Boolean), []);
  }
});

test('a resume gets the session\'s mode again: `agy` starts it in its default', async () => {
  const t = startBridge({ profile, config: { version: '1.6.5', modes: ['default', 'plan', 'accept-edits'] }, options: { resume: 's9', permissionMode: 'acceptEdits' } });
  await t.bridge.load();
  await t.turn('say hi');
  assert.match(JSON.stringify(t.agent.received.filter((m) => /^session\/set_/.test(m.method))), /accept-edits/);
});

test('Auto-accept edits turned off during a turn `agy` started: the message sent into it runs supervised', async () => {
  const t = startBridge({ profile, config: { version: '1.6.5', joins: true, modes: ['default', 'plan', 'accept-edits'] }, options: { permissionMode: 'acceptEdits' } });
  await t.bridge.load();
  t.agent.update('s1', { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'Woken.' } });
  await quiet();
  t.clock.advance(5_000);
  t.bridge.setOptions({ permission_mode: 'default' });
  t.send('say hi', { mode: 'steer' });
  await t.ended(1);
  const sent = t.agent.received.filter((m) => /^session\/(set_mode|prompt)$/.test(m.method)).map((m) => m.params.modeId || 'prompt');
  assert.deepEqual(sent, ['accept-edits', 'default', 'prompt']);
});

test('signed out, the message fails and says how to sign in', async () => {
  const t = startBridge({ profile, config: { version: '1.6.5', errors: { 'session/new': { code: -32000, message: 'Authentication required' } } } });
  const said = await t.bridge.load().then(() => '', (e) => e.message);
  assert.ok(said.includes(ANTIGRAVITY_SIGN_IN_HELP), said);
});

// --- The secrets --------------------------------------------------------------------

test('Crow asks `agy` only for these, in the recordings and by the source: never for a token, a key or its database', async () => {
  const allowed = new Set(['initialize', 'session/new', 'session/load', 'session/resume', 'session/prompt', 'session/cancel', 'session/set_mode', 'session/set_config_option']);
  for (const { file } of all) {
    const t = await play(file);
    assert.deepEqual(t.agent.received.map((m) => m.method).filter((m) => m && !allowed.has(m)), [], file);
  }
  const here = fileURLToPath(new URL('.', import.meta.url));
  for (const f of readdirSync(here).filter((n) => /^(acp|agent|antigravity|runner)[a-z-]*\.mjs$/.test(n))) {
    const code = readFileSync(join(here, f), 'utf8').split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
    assert.doesNotMatch(code, /oauth_creds|antigravity-cli|\.gemini|\.db\b|sqlite|keychain|session\/(authenticate|logout)|'authenticate'/i, f);
  }
});

// --- What it says --------------------------------------------------------------------

test('how a turn ended: an error in the last words, a decline, or neither', () => {
  const end = (lastChunk, declined = false) => profile.turnEnd({ lastChunk, declined });
  const limit = end('\n⚠ agent executor error: generating and executing: Error 429, Message: slow down, Status: RESOURCE_EXHAUSTED').failure;
  assert.deepEqual([limit.class, limit.message], ['usage_limit', 'generating and executing: Error 429, Message: slow down, Status: RESOURCE_EXHAUSTED']);
  const bare = end('⚠ agent executor error:').failure;
  assert.equal(bare.message, 'Antigravity gave no reason.');
  assert.ok(end('⚠ agent executor error: the disk is full', true).failure, 'an error wins over a decline');
  // The agent may write about one.
  assert.equal(end('The log says "⚠ agent executor error: Error 500".'), null);
  assert.equal(end(''), null);
  assert.deepEqual(end('', true), { declined: true });
});

test('a call\'s fields in Crow\'s words, and one it doesn\'t know as it came', () => {
  assert.deepEqual(profile.tool({ name: 'view_file', rawInput: { Path: '/a', StartLine: 2 } }), { input: { StartLine: 2, file_path: '/a' } });
  assert.deepEqual(profile.tool({ name: 'x', rawInput: { CommandLine: 'ls' } }), { input: { command: 'ls' } });
  for (const call of [{}, { rawInput: null, rawOutput: 'text' }, { rawInput: { CommandLine: 7, Path: [] }, rawOutput: { exit_code: '0' } }]) assert.deepEqual(profile.tool(call), {});
  const out = (output) => profile.tool({ rawOutput: { exit_code: 1, output } }).output;
  assert.equal(out('Duration: 2s\nCommand exited with code 1.\n\nCommand output:\nno\r\n'), 'no\n');
  assert.equal(out('Command exited with code 1.'), 'Command exited with code 1.', 'only the whole head goes');
});

test('only a call that names its conversation is a subagent\'s', () => {
  const child = '11111111-2222-3333-4444-555555555555';
  assert.equal(profile.sessionOf({ sessionId: 's', update: { toolCallId: `${child}:call_1` } }), child);
  for (const toolCallId of [undefined, 7, 'call_1', child, `${child}:`, `x${child}:call_1`]) assert.equal(profile.sessionOf({ sessionId: 's', update: { toolCallId } }), null, String(toolCallId));
  assert.equal(profile.sessionOf({}), null);
});

// --- The runner's own process ---------------------------------------------------------------

test('runner.mjs runs Antigravity: its process is on file while it has the conversation, and a daemon counts as live work', { timeout: 60_000 }, async (t) => {
  // Short: a socket's path has a limit.
  const dir = mkdtempSync(join(tmpdir(), 'cra-'));
  const file = (name) => join(dir, name);
  const mock = fileURLToPath(new URL('fixtures/acp/mock-agent.mjs', import.meta.url));
  const modes = ['default', 'plan', 'accept-edits'].map((id) => ({ id, name: id }));
  writeFileSync(file('agy'), `#!/bin/sh\nexec '${process.execPath}' '${mock}' '${JSON.stringify({ version: '1.6.5', modes })}' "$@"\n`);
  chmodSync(file('agy'), 0o755);
  writeFileSync(file('s.json'), JSON.stringify({ session_id: 's', runner_id: 'r1' }));
  const runner = spawn(process.execPath, [fileURLToPath(new URL('runner.mjs', import.meta.url)), '--session', 's', '--socket', file('s.sock'), '--record', file('s.json')],
    { stdio: 'ignore', env: { PATH: process.env.PATH, HOME: dir } });
  const exited = new Promise((resolve) => { runner.on('exit', resolve); });
  t.after(() => { runner.kill('SIGKILL'); rmSync(dir, { recursive: true, force: true }); });
  const soon = async (got, what) => { for (let i = 0; i < 1500; i += 1) { const v = got(); if (v) return v; await new Promise((r) => { setTimeout(r, 20); }); } throw new Error(`${what} didn't come`); };
  await soon(() => existsSync(file('s.sock')), 'the socket');
  const connect = () => {
    const frames = [];
    let rest = '';
    const socket = createConnection(file('s.sock')).setEncoding('utf8').on('error', () => {});
    socket.on('data', (d) => { const lines = (rest + d).split('\n'); rest = lines.pop(); frames.push(...lines.map((l) => JSON.parse(l))); });
    const send = (frame) => socket.write(`${JSON.stringify(frame)}\n`);
    send({ type: 'hello', protocol: 1, crowd_version: 't', ack_through: 0 });
    return { frames, send, result: (id) => soon(() => frames.find((f) => f.type === 'result' && f.command_id === id), `the result of ${id}`) };
  };
  const c = connect();
  c.send({ type: 'start', command_id: 'c1', options: { cwd: dir, harness: 'antigravity', binary: file('agy') } });
  assert.equal((await c.result('c1')).ok, true, JSON.stringify(c.frames));
  const { pid } = JSON.parse(readFileSync(file('s.agent'), 'utf8'));
  assert.equal(process.kill(pid, 0), true);
  c.send({ type: 'message', command_id: '00000000-0000-4000-8000-000000000001', text: 'serve' });
  await soon(() => c.frames.some((f) => f.type === 'event' && f.event.type === 'turn.completed'), 'the turn\'s end');
  // A crowd that connects now.
  const later = connect();
  const { live_tasks: live } = await soon(() => later.frames.find((f) => f.type === 'welcome'), 'the welcome');
  assert.equal(live.length, 1);
  later.send({ type: 'shutdown', command_id: 'c2', reason: 'stopped', when: 'now' });
  const last = await soon(() => later.frames.filter((f) => f.type === 'event').map((f) => f.event).find((e) => e.type === 'session.ended'), 'the session\'s end');
  const ends = later.frames.filter((f) => f.type === 'event' && f.event.type === 'task.updated').map((f) => f.event.payload);
  assert.deepEqual([ends.at(-1).task_id, ends.at(-1).status, ends.at(-1).description], [live[0], 'interrupted', 'npm']);
  later.send({ type: 'ack', through: last.runner_seq });
  assert.equal(await exited, 0);
  assert.equal(existsSync(file('s.agent')), false, 'it is gone, so nothing has the conversation');
  assert.throws(() => process.kill(pid, 0));
});

// --- The sign-in probe --------------------------------------------------------------------

/** A stand-in for `agy`: a shell script with a line for each command. */
function standIn(t, { version = 'echo 1.6.5', status = 'exit 0' } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'crow-agy-test-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(join(dir, 'home'));
  const binary = join(dir, 'agy');
  writeFileSync(binary, `#!/bin/sh\necho "$*|$AGY_CLI_DISABLE_AUTO_UPDATE|\${${GATEWAY_KEY_ENV}-none}" >> '${dir}/asked'\ncase "$*" in\n--version) ${version};;\n'login --status') ${status};;\n*) exit 9;;\nesac\n`);
  chmodSync(binary, 0o755);
  return { binary, dir, asked: () => (existsSync(join(dir, 'asked')) ? readFileSync(join(dir, 'asked'), 'utf8').trim().split('\n') : []), env: { PATH: process.env.PATH, HOME: join(dir, 'home'), [GATEWAY_KEY_ENV]: FAKE_KEY } };
}

test('signed in or out by the exit code, and what `agy` prints about the account goes nowhere', async (t) => {
  for (const [code, state] of [[0, 'signed_in'], [1, 'signed_out']]) {
    const s = standIn(t, { status: `echo "someone@example.test token-TEST"; echo "token-TEST" >&2; exit ${code}` });
    assert.deepEqual(await probeAntigravityAccount({ binary: s.binary, env: s.env, cwd: s.dir }),
      { type: 'antigravity_account', ok: true, antigravity_version: '1.6.5', state, sign_in_command: 'agy login', problem: null });
    assert.deepEqual(s.asked(), ['--version|true|none', 'login --status|true|none']);
  }
});

test('a probe that can\'t say names why, and never hangs', async (t) => {
  const problem = async (config, more) => { const s = standIn(t, config); const out = await probeAntigravityAccount({ binary: s.binary, env: s.env, cwd: s.dir, ...more }); assert.deepEqual([out.ok, out.state], [false, null]); return [out.problem, s]; };
  const [old, s] = await problem({ version: 'echo "agy 1.6.0"' });
  assert.match(old, /Antigravity 1\.6\.0 is older than 1\.6\.1/);
  assert.equal(s.asked().length, 1, 'an old version isn\'t asked for more');
  assert.match((await problem({ version: 'echo hello' }))[0], /gave no version/);
  assert.match((await problem({ status: 'echo token-TEST; exit 2' }))[0], /^`agy login --status` ended with code 2$/);
  assert.match((await problem({ status: 'kill -9 $$' }))[0], /ended with SIGKILL/);
  assert.match((await problem({ status: 'sleep 30' }, { timeoutMs: 1500 }))[0], /didn't answer in/);
  const gone = await probeAntigravityAccount({ binary: join(tmpdir(), 'crow-no-such-agy'), env: { PATH: '/bin' } });
  assert.match(gone.problem, /crow-no-such-agy couldn't be run$/);
});

test('runner.mjs --antigravity-account asks a real process', async (t) => {
  const s = standIn(t, { status: 'exit 1' });
  const runner = fileURLToPath(new URL('runner.mjs', import.meta.url));
  const { stdout } = await promisify(execFile)(process.execPath, [runner, '--antigravity-account', s.binary], { env: s.env });
  const [line] = stdout.trim().split('\n').map((l) => JSON.parse(l));
  assert.deepEqual([line.type, line.ok, line.antigravity_version, line.state], ['antigravity_account', true, '1.6.5', 'signed_out']);
});
