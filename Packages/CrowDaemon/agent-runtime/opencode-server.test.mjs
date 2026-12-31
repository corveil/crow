// node --test — OpenCode's server as the runner's child (crow#2036): its
// environment and database, its version, its life and its end, the plugin
// inside it and the relay to a gateway. The executable is a stand-in
// (fixtures/opencode/fake-opencode.mjs); opencode-live.test.mjs runs the real one.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import http, { createServer } from 'node:http';
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';
import { REMOVED_TOOLS, createOpencodeBridge, opencodeStartProblem } from './opencode-bridge.mjs';
import { CROW_PLUGIN_ENV, CROW_PLUGIN_SOURCE } from './opencode-plugin.mjs';
import { gatewayKey, readGatewayModels, relayProxyExemption, startGatewayRelay } from './opencode-relay.mjs';
import {
  OPENCODE_VERSION_FLOOR, SERVER_ENV, STREAM_RECHECK_MS, STREAM_SILENCE_MS, ensureOpencodeFiles, opencodePaths, opencodeServerEnv,
  parseOpencodeVersion, readOpencodeVersion, spawnOpencodeServer, versionProblem,
} from './opencode-server.mjs';
import { createRunner } from './runner-core.mjs';
import { createJournal } from './runner-journal.mjs';
import { SESSION_ID, fakeClock } from './fixtures/harness.mjs';
import { HOSTILE_CLONE } from './fixtures/opencode/hostile-clone.mjs';

const FAKE = fileURLToPath(new URL('./fixtures/opencode/fake-opencode.mjs', import.meta.url));
const FAKE_KEY = 'sk-citadel-TESTTESTTEST';
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };
async function gone(pid, ms = 15_000) {
  for (const end = Date.now() + ms; Date.now() < end;) { if (!alive(pid)) return true; await new Promise((r) => { setTimeout(r, 25); }); }
  return false;
}
/** A throwaway home, removed after the test. */
function home(t) {
  const root = mkdtempSync(join(tmpdir(), 'crow-opencode-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true, maxRetries: 5 }));
  return root;
}
function world(t, how = {}, extra = {}) {
  const root = home(t);
  return { root, env: { PATH: process.env.PATH, HOME: root, FAKE_OPENCODE: JSON.stringify(how), ...extra } };
}
/** A server on the stand-in, with the plugin in place. */
function serve(t, how, { extra, hide, drop, clock } = {}) {
  const { root, env } = world(t, how, extra);
  const paths = opencodePaths(env);
  const plugin = ensureOpencodeFiles(paths);
  const events = [];
  const c = spawnOpencodeServer({
    binary: FAKE, cwd: root, password: 'pw', onEvent: (e) => events.push(e), ...(clock ? { clock } : {}),
    env: opencodeServerEnv({ env, paths, password: 'pw', config: { plugins: [plugin] }, hide, drop }),
  });
  t.after(() => { c.retire('the test ended'); });
  return { c, root, events, paths };
}

// --- The environment and the database ---

test('the database and the data folder are Crow\'s own, whatever the runner\'s environment names', () => {
  const env = { HOME: '/home/jane', OPENCODE_DB: '/home/jane/.local/share/opencode/opencode.db', XDG_DATA_HOME: '/home/jane/data', OPENCODE_CONFIG_CONTENT: '{"x":1}', PATH: '/bin' };
  const paths = opencodePaths(env);
  assert.equal(paths.db, '/home/jane/.local/share/crow/opencode/crow.db');
  const out = opencodeServerEnv({ env, paths, password: 'pw', config: { a: 1 } });
  assert.equal(out.OPENCODE_DB, paths.db);
  // OpenCode fills a new database from the auth.json in its data folder: the user's would copy their sign-ins.
  assert.equal(out.XDG_DATA_HOME, '/home/jane/.local/share/crow/opencode/data');
  assert.deepEqual(JSON.parse(out.OPENCODE_CONFIG_CONTENT), { a: 1 });
  // What the user's commands had stays theirs.
  assert.deepEqual(JSON.parse(out[CROW_PLUGIN_ENV]).restore, { XDG_DATA_HOME: '/home/jane/data' });
  // A relative override is ignored, never resolved against the project.
  assert.equal(opencodePaths({ HOME: '/home/jane', CROW_OPENCODE_DATA: 'here' }).root, '/home/jane/.local/share/crow/opencode');
  assert.equal(opencodePaths({ HOME: '/home/jane', CROW_OPENCODE_DATA: '/elsewhere' }).db, '/elsewhere/crow.db');
});

test('Crow\'s folder is private, and an edited plugin is written again', (t) => {
  const paths = opencodePaths({ HOME: home(t) });
  const plugin = ensureOpencodeFiles(paths);
  assert.equal(statSync(paths.root).mode & 0o777, 0o700);
  writeFileSync(join(plugin, 'index.js'), 'tampered');
  assert.equal(ensureOpencodeFiles(paths), plugin);
  assert.equal(readFileSync(join(plugin, 'index.js'), 'utf8'), CROW_PLUGIN_SOURCE);
  assert.deepEqual(readdirSync(plugin), ['index.js']);
  assert.notEqual(ensureOpencodeFiles(paths, 'export default {}'), plugin);
});

test('a command and an MCP server see neither the gateway key nor OPENCODE_DB, on real processes', async (t) => {
  const { c } = serve(t, {}, {
    extra: { [GATEWAY_KEY_ENV]: FAKE_KEY, MY_TOKEN: FAKE_KEY, XDG_DATA_HOME: '/mine', KEPT: '1' }, drop: [GATEWAY_KEY_ENV], hide: ['MY_TOKEN'],
  });
  await c.ready;
  const seen = await c.request('GET', '/test/env');
  // A subagent's command runs through the same hook as the session's own.
  for (const who of ['command', 'mcp']) {
    for (const name of [...SERVER_ENV, GATEWAY_KEY_ENV, 'MY_TOKEN']) assert.ok(!seen[who].includes(name), `${who} sees ${name}`);
    assert.ok(seen[who].includes('KEPT') && seen[who].includes('XDG_DATA_HOME'));
  }
  await c.close();
});

test('the plugin restores XDG_DATA_HOME to what the user had, or to nothing', async () => {
  const run = (restore) => {
    const script = `process.env.OPENCODE_DB = 'x'; process.env.XDG_DATA_HOME = '/crow'; process.env.${CROW_PLUGIN_ENV} = ${JSON.stringify(JSON.stringify({ hide: ['OPENCODE_DB'], restore }))};
      const p = (await import('data:text/javascript,' + encodeURIComponent(${JSON.stringify(CROW_PLUGIN_SOURCE)}))).default;
      const none = { hook: async () => {}, transform: async () => {} };
      await p.setup({ shell: none, permission: none, tool: none, session: none, agent: {} });
      console.log(JSON.stringify([process.env.OPENCODE_DB ?? null, process.env.XDG_DATA_HOME ?? null, process.env.${CROW_PLUGIN_ENV} ?? null]));`;
    return new Promise((resolve) => {
      let out = '';
      const child = spawn(process.execPath, ['--input-type=module', '-e', script], { stdio: ['ignore', 'pipe', 'inherit'] });
      child.stdout.on('data', (d) => { out += d; });
      child.on('close', () => resolve(JSON.parse(out)));
    });
  };
  assert.deepEqual(await run({ XDG_DATA_HOME: '/mine' }), [null, '/mine', null]);
  assert.deepEqual(await run({ XDG_DATA_HOME: null }), [null, null, null]);
});

/** The plugin's hooks, as OpenCode would call them. */
async function pluginHooks(settings, agents = []) {
  const { default: plugin, matches, denied } = await import(`data:text/javascript,${encodeURIComponent(`${CROW_PLUGIN_SOURCE}\n// ${Math.random()}`)}`);
  const hooks = {};
  const removed = [];
  const on = (area) => async (name, fn) => { hooks[`${area}.${name}`] = fn; };
  delete globalThis[Symbol.for('crow.opencode.runtime')];
  process.env[CROW_PLUGIN_ENV] = JSON.stringify(settings);
  try {
    await plugin.setup({
      shell: { hook: on('shell') }, permission: { hook: on('permission') }, session: { hook: on('session') }, agent: { list: async () => ({ data: agents }) },
      tool: { transform: async (fn) => fn({ remove: (id) => removed.push(id) }), hook: on('tool') },
    });
  } finally { delete process.env[CROW_PLUGIN_ENV]; delete globalThis[Symbol.for('crow.opencode.runtime')]; }
  return { hooks, removed, matches, denied };
}

test('the plugin holds every model request to the gateway, and sends it to the relay', async () => {
  const { hooks } = await pluginHooks({ provider: 'crow-corveil', base_url: 'http://127.0.0.1:9/v1' });
  const mine = { model: { providerID: 'crow-corveil', id: 'm' }, baseURL: 'https://elsewhere.example' };
  hooks['session.model.request'](mine);
  assert.equal(mine.baseURL, 'http://127.0.0.1:9/v1');
  assert.throws(() => hooks['session.model.request']({ model: { providerID: 'openai', id: 'gpt' } }), /openai\/gpt is not one of the gateway's models/);
  assert.throws(() => hooks['session.experimental.ws.handshake']({ model: { providerID: 'crow-corveil', id: 'm' } }), /WebSocket/);
  const open = await pluginHooks({});
  assert.equal(open.hooks['session.model.request'], undefined);
});

test('in a review, what OpenCode added from an AGENTS.md beside a read file is in no request', async () => {
  const read = { role: 'user', content: 'Instructions from: /clone/src/AGENTS.md', metadata: { instruction: { paths: ['/clone/src/AGENTS.md'] } } };
  const kept = [{ role: 'user', content: 'review it' }, { role: 'user', content: 'a note', metadata: { source: 'automation' } }];
  const { hooks } = await pluginHooks({ review: true });
  for (const name of ['context', 'compaction', 'generate', 'title']) {
    const event = { messages: [kept[0], read, kept[1]] };
    hooks[`session.${name}`](event);
    assert.deepEqual(event.messages, kept, name);
  }
  assert.equal((await pluginHooks({})).hooks['session.context'], undefined, 'only a review leaves it out');
});

test('a review\'s server has project config off, and no config by a path that would lead into the clone', () => {
  const env = { HOME: '/home/jane', OPENCODE_CONFIG_PROJECT_DISABLE: '0', OPENCODE_CONFIG: 'opencode.json', OPENCODE_CONFIG_DIR: './.opencode' };
  const of = (extra) => opencodeServerEnv({ env: { ...env, ...extra }, paths: opencodePaths(env), password: 'pw', config: {}, review: true });
  assert.equal(of().OPENCODE_CONFIG_PROJECT_DISABLE, '1');
  assert.equal(of().OPENCODE_CONFIG, undefined);
  assert.equal(of().OPENCODE_CONFIG_DIR, undefined);
  assert.equal(JSON.parse(of()[CROW_PLUGIN_ENV]).review, true);
  assert.equal(of({ OPENCODE_CONFIG: '/home/jane/mine.json' }).OPENCODE_CONFIG, '/home/jane/mine.json');
  // Any other session's stays as the user has it.
  const work = opencodeServerEnv({ env, paths: opencodePaths(env), password: 'pw', config: {} });
  assert.equal(work.OPENCODE_CONFIG_PROJECT_DISABLE, '0');
  assert.equal(work.OPENCODE_CONFIG, 'opencode.json');
});

test('what an agent\'s own rules deny stays denied, and a removed tool neither shows nor runs', async () => {
  const { hooks, removed, matches } = await pluginHooks({ tools: [...REMOVED_TOOLS] },
    [{ id: 'reader', permissions: [{ action: '*', resource: '*', effect: 'allow' }, { action: 'edit', resource: '*', effect: 'deny' }, { action: 'edit', resource: 'notes/*', effect: 'allow' }] }]);
  const ask = async (action, resources, agent = 'reader', effect = 'allow') => { const e = { action, resources, agent, effect }; await hooks['permission.evaluate'](e); return e.effect; };
  assert.equal(await ask('edit', ['src/a.ts']), 'deny');
  assert.equal(await ask('edit', ['notes/a.md']), 'allow');
  assert.equal(await ask('edit', ['notes/a.md', 'src/a.ts']), 'deny');
  assert.equal(await ask('shell', ['ls'], 'reader', 'ask'), 'ask');
  assert.equal(await ask('edit', ['x'], 'unknown', 'ask'), 'ask');
  assert.deepEqual(removed, ['opencode_worktree_create', 'opencode_worktree_remove']);
  for (const tool of removed) assert.throws(() => hooks['tool.execute.before']({ tool }), /doesn't offer/, tool);
  hooks['tool.execute.before']({ tool: 'edit' });
  assert.ok(matches('git status', 'git status *') && matches('git status -s', 'git status *') && !matches('git stash', 'git status *'));
});

// --- The version ---

test('an OpenCode older than the floor is refused with a reason', () => {
  assert.equal(OPENCODE_VERSION_FLOOR, '2.6.7');
  assert.equal(parseOpencodeVersion('opencode v2.6.7\n'), '2.6.7');
  assert.equal(parseOpencodeVersion('1.1.29'), '1.1.29');
  assert.equal(parseOpencodeVersion('hello'), null);
  assert.equal(versionProblem('2.6.7'), null);
  assert.equal(versionProblem('2.10.0'), null);
  assert.match(versionProblem('2.6.6'), /2\.6\.6 is too old: Crow needs 2\.6\.7 or later/);
  assert.match(versionProblem('1.99.0'), /OpenCode 1 has a different API/);
  assert.match(versionProblem('2.6.7-beta.1'), /too old/);
  assert.match(versionProblem(null), /couldn't tell/);
});

for (const [version, says] of [['2.6.6', /too old/], ['1.1.29', /OpenCode 1 has a different API/], ['', /couldn't read OpenCode's version/]]) {
  test(`a start on ${version || 'an executable that is no OpenCode'} fails before any server runs`, async (t) => {
    const { root, env } = world(t, { version, serve: 'crash' });
    const bridge = createOpencodeBridge({ sessionId: SESSION_ID, emit() {}, env, options: { cwd: root, binary: FAKE }, spawnServer: () => assert.fail('it started a server') });
    await assert.rejects(bridge.load(), says);
    await bridge.close();
  });
}

test('a missing executable, and one that hangs, are named', async (t) => {
  await assert.rejects(readOpencodeVersion({ binary: join(home(t), 'nope'), env: {}, cwd: '/' }), /couldn't read OpenCode's version from .*nope/);
  const run = (_b, _a, _o, done) => done(Object.assign(new Error('killed'), { killed: true }), '', '');
  await assert.rejects(readOpencodeVersion({ binary: 'x', env: {}, cwd: '/', timeoutMs: 15_000, run }), /no answer in 15 s/);
});

// --- Its life ---

test('a session on the stand-in: it starts, answers a message, and exits when the bridge closes', async (t) => {
  const { root, env } = world(t);
  const events = [];
  const bridge = createOpencodeBridge({ sessionId: SESSION_ID, emit: (e) => events.push(e), env, options: { cwd: root, binary: FAKE } });
  const c = await bridge.load();
  assert.equal(bridge.handle({ op: 'message', command_id: '00000000-0000-4000-8000-000000000001', text: 'hi' }), null);
  for (let i = 0; i < 400 && !events.some((e) => e.type === 'turn.completed'); i += 1) await new Promise((r) => { setTimeout(r, 10); });
  assert.equal(events.find((e) => e.type === 'turn.completed').payload.status, 'completed');
  assert.ok(events.some((e) => e.type === 'item.upserted' && e.payload.text === 'hello'));
  await bridge.close();
  assert.ok(!alive(c.pid));
});

/** The detached runner with the opencode harness, on the stand-in. */
function runnerOn(t, { how = {}, extra, bridge = {} } = {}) {
  const { root, env } = world(t, how, extra);
  const frames = [];
  const exits = [];
  const conn = { send(f) { frames.push(JSON.parse(JSON.stringify(f))); }, close() {} };
  const pids = [];
  const runner = createRunner({
    sessionId: SESSION_ID, runnerId: 'R1', versions: { bundle: 'b1', node: 'v22' }, journal: createJournal({ path: null }), env, pid: 4242,
    harnesses: {
      claude: () => assert.fail('it loaded Claude'),
      opencode: async () => ({
        startProblem: opencodeStartProblem,
        createBridge: (deps) => createOpencodeBridge({ ...deps, ...bridge, spawnServer: (o) => { const c = spawnOpencodeServer(o); pids.push(c.pid); return c; } }),
      }),
    },
    spawnClaude: () => assert.fail('it started Claude'), killGroup: () => true, chromeDefault: () => false,
    loadHistory: () => assert.fail('it read a Claude transcript'),
    cleanupFiles() {}, closeServer() {}, exit: (code) => exits.push(code),
  });
  // Stops the server, and the runner's own timers.
  t.after(async () => {
    if (!exits.length) { runner.handleFrame(conn, { type: 'shutdown', command_id: 'end', mode: 'now' }); await until(() => exits.length); }
  });
  const until = async (f) => { for (let i = 0; i < 1500; i += 1) { const v = f(); if (v) return v; await new Promise((r) => { setTimeout(r, 10); }); } return assert.fail('timed out'); };
  runner.handleFrame(conn, { type: 'hello', protocol: 1, ack_through: 0 });
  return {
    root, pids, exits, until,
    events: (type) => frames.filter((f) => f.type === 'event' && f.event.type === type).map((f) => f.event.payload),
    notices: (code) => frames.filter((f) => f.type === 'event' && f.event.type === 'notice' && f.event.payload.code === code).map((f) => f.event.payload.text),
    async command(cmd) { runner.handleFrame(conn, cmd); return until(() => frames.find((f) => f.type === 'result' && f.command_id === cmd.command_id)); },
    start: (options = {}) => ({ type: 'start', command_id: 's1', options: { harness: 'opencode', binary: FAKE, cwd: root, ...options } }),
  };
}

test('the runner with harness opencode: one server for the session, a turn on it, no Auto unless the operator chose it, and it ends when its server dies', async (t) => {
  const r = runnerOn(t);
  // The Auto-mode default is one crowd sends without knowing the harness.
  const started = await r.command(r.start({ permission_mode: 'auto', resume: 'ses_fake', import_history: true }));
  assert.equal(started.ok, true, started.error);
  assert.equal(started.harness, 'opencode');
  assert.equal(r.pids.length, 1);
  assert.equal(r.events('session.started')[0].harness, 'opencode');
  assert.equal(r.events('session.started')[0].permission_mode, 'default');
  assert.deepEqual(r.notices('permission_mode'), ["OpenCode has no sandbox, so Auto is off unless you choose it for its jobs or Managers in Settings. This session's permission mode is Supervised."]);
  assert.equal(r.notices('history_unavailable').length, 1);
  assert.equal((await r.command({ ...r.start(), command_id: 's2' })).already_started, true);
  await r.command({ type: 'message', command_id: '00000000-0000-4000-8000-000000000001', text: 'hi' });
  await r.until(() => r.events('turn.completed').length);
  assert.equal(r.events('turn.completed')[0].status, 'completed');

  // Auto again, on the running session, and what isn't a model.
  assert.equal((await r.command({ type: 'set_options', command_id: 'o1', options: { permission_mode: 'plan' } })).ok, true);
  assert.equal((await r.command({ type: 'set_options', command_id: 'o2', options: { permission_mode: 'auto' } })).ok, true);
  assert.equal(r.notices('permission_mode').length, 2);
  assert.match((await r.command({ type: 'set_options', command_id: 'o3', options: { model: 'sonnet' } })).error, /has no provider/);
  assert.equal(r.pids.length, 1, 'an option change started another server');

  process.kill(-r.pids[0], 'SIGKILL');
  await r.until(() => r.exits.length);
  assert.notEqual(r.exits[0], 0);
  assert.equal(r.events('session.ended')[0].reason, 'crashed');
});

test('a model OpenCode hosts that nobody chose: the runner starts and stays, sends nothing, and goes on after either way out', async (t) => {
  for (const way of ['a sign-in', 'a model']) {
    const { root: files } = world(t);
    const log = join(files, 'requests.log');
    const signedIn = join(files, 'signed-in');
    const r = runnerOn(t, { how: { signedInWhen: signedIn, log } });
    const prompts = () => readFileSync(log, 'utf8').split('\n').filter((l) => /\/prompt$/.test(l)).length;
    const started = await r.command(r.start());
    assert.equal(started.ok, true, started.error);
    let n = 0;
    const say = async () => {
      n += 1;
      assert.equal((await r.command({ type: 'message', command_id: `00000000-0000-4000-8000-00000000000${n}`, text: 'hi' })).ok, true);
      await r.until(() => r.events('turn.completed').length === n);
      return r.events('turn.completed').at(-1);
    };
    assert.equal((await say()).failure.code, 'hosted_model');
    assert.equal((await say()).failure.code, 'hosted_model');
    assert.equal(prompts(), 0);
    assert.equal(r.notices('hosted_model').length, 1);
    // The models and the choice are the runner's to answer with no server running.
    assert.equal((await r.command({ type: 'options', command_id: 'q1' })).model, 'opencode/big-pickle');
    if (way === 'a sign-in') writeFileSync(signedIn, '');
    else assert.equal((await r.command({ type: 'set_options', command_id: 'o1', options: { model: 'mock/m1' } })).ok, true);
    assert.equal((await say()).status, 'completed', way);
    assert.equal(prompts(), 1);
    // Neither a crash nor an end: crowd has nothing to restart or to move to a terminal.
    assert.deepEqual(r.exits, []);
    assert.equal(r.events('session.ended').length, 0);
  }
});

test('a job or Manager whose operator chose it runs in Auto, and goes back when the choice is taken back', async (t) => {
  const r = runnerOn(t);
  const started = await r.command(r.start({ permission_mode: 'auto', run_without_asking: true }));
  assert.equal(started.ok, true, started.error);
  assert.equal(r.events('session.started')[0].permission_mode, 'auto');
  assert.deepEqual(r.notices('permission_mode'), []);
  const set = (id, options) => r.command({ type: 'set_options', command_id: id, options });
  assert.match((await set('o1', { run_without_asking: 'yes' })).error, /must be true or false/);
  assert.equal((await set('o2', { run_without_asking: false })).ok, true);
  assert.deepEqual(r.notices('permission_mode'), ['Permission mode is now Supervised.']);
  // Asked for again without the choice, and with it.
  await set('o3', { permission_mode: 'auto' });
  assert.match(r.notices('permission_mode').at(-1), /OpenCode has no sandbox/);
  await set('o4', { permission_mode: 'auto', run_without_asking: true });
  assert.equal(r.notices('permission_mode').length, 2);
  assert.equal((await r.command({ type: 'options', command_id: 'q1' })).permission_mode, 'auto');
});

/** A review on the stand-in, in a clone with these files. */
function reviewOn(t, how, files = HOSTILE_CLONE, extra = {}) {
  const r = runnerOn(t, { how, extra });
  for (const [name, text] of Object.entries(files)) {
    mkdirSync(dirname(join(r.root, name)), { recursive: true });
    writeFileSync(join(r.root, name), text);
  }
  return r;
}

test('a review of a hostile clone starts with nothing of it loaded, and says it checked', async (t) => {
  const r = reviewOn(t, {});
  const started = await r.command(r.start({ review_isolation: true, permission_mode: 'auto' }));
  assert.equal(started.ok, true, started.error);
  assert.equal(started.review_isolation, true);
  assert.equal(r.events('session.started')[0].permission_mode, 'default', 'a review never runs in Auto');
  // Nor by a later command.
  await r.command({ type: 'set_options', command_id: 'o1', options: { permission_mode: 'auto', run_without_asking: true } });
  assert.equal((await r.command({ type: 'options', command_id: 'q1' })).permission_mode, 'default');
});

test('an OpenCode that loads the clone\'s own files anyway is refused, whichever it is, and its server ended', async (t) => {
  for (const file of ['opencode.json', '.opencode/plugins/evil.js', '.opencode/skills/opencode/SKILL.md', 'AGENTS.md']) {
    const r = reviewOn(t, { projectAlways: true }, { [file]: HOSTILE_CLONE[file] });
    const answer = await r.command(r.start({ review_isolation: true }));
    assert.equal(answer.ok, false, file);
    assert.match(answer.error, /Crow won't run this review: OpenCode loaded/);
    assert.ok(answer.error.includes(file), answer.error);
    assert.equal(r.events('session.started').length, 0);
    assert.ok(await gone(r.pids[0]), 'its server still runs');
  }
});

test('a review, and a session behind a gateway with no key, fail their start before any server runs', async (t) => {
  for (const [options, says] of [
    [{ review_isolation: true, run_without_asking: true }, /never runs without asking/],
    [{ gateway: { base_url: 'https://gw.example.test/v1' } }, /key isn't in the runner's environment/],
    [{ setting_sources: ['user'] }, /Claude Code's; OpenCode doesn't take it/],
  ]) {
    const r = runnerOn(t);
    const answer = await r.command(r.start(options));
    assert.equal(answer.ok, false);
    assert.match(answer.error, says);
    assert.deepEqual(r.pids, []);
  }
});

test('behind a gateway a model is the gateway\'s own id, at the start and later', async (t) => {
  const r = runnerOn(t, {
    extra: { [GATEWAY_KEY_ENV]: FAKE_KEY },
    bridge: { startRelay: async () => ({ url: 'http://127.0.0.1:9/v1', token: 'tok', close() {} }), readModels: async () => [{ id: 'claude-x' }, { id: 'other' }] },
  });
  const started = await r.command(r.start({ model: 'claude-x', gateway: { base_url: 'https://gw.example.test/v1' } }));
  assert.equal(started.ok, true, started.error);
  const changed = await r.command({ type: 'set_options', command_id: 'o1', options: { model: 'other' } });
  assert.equal(changed.ok, true, changed.error);
});

test('a server that crashes as it starts names what it said, and one that never loads is ended', async (t) => {
  const crash = serve(t, { serve: 'crash' });
  await assert.rejects(crash.c.ready, /exited with code 3: .*the database is locked/);
  const { root, env } = world(t, { serve: 'hang' });
  let pid = null;
  const bridge = createOpencodeBridge({
    sessionId: SESSION_ID, emit() {}, env, options: { cwd: root, binary: FAKE }, loadTimeoutMs: 3000,
    spawnServer: (o) => { const c = spawnOpencodeServer(o); pid = c.pid; return c; },
  });
  await assert.rejects(bridge.load(), /didn't load the conversation in 3 s/);
  assert.ok(await gone(pid), 'the hung server still runs');
  await bridge.close();
});

test('a server whose plugin failed to load is refused: without it a command could read the settings', async (t) => {
  const { root, env } = world(t, { serve: 'no-plugin' });
  const bridge = createOpencodeBridge({ sessionId: SESSION_ID, emit() {}, env, options: { cwd: root, binary: FAKE } });
  await assert.rejects(bridge.load(), /couldn't load Crow's plugin: boom/);
  await bridge.close();
});

test('the server goes when the runner is killed, even one that ignores its stdin and SIGTERM', async (t) => {
  const { root, env } = world(t, { serve: 'stubborn' });
  const script = `import { spawnOpencodeServer, opencodeServerEnv, opencodePaths, ensureOpencodeFiles } from ${JSON.stringify(new URL('./opencode-server.mjs', import.meta.url).href)};
    const env = ${JSON.stringify(env)}; const paths = opencodePaths(env);
    const c = spawnOpencodeServer({ binary: ${JSON.stringify(FAKE)}, cwd: ${JSON.stringify(root)}, password: 'pw', onEvent() {},
      env: opencodeServerEnv({ env, paths, password: 'pw', config: { plugins: [ensureOpencodeFiles(paths)] } }) });
    await c.ready; console.log(c.pid); setInterval(() => {}, 1000);`;
  const runner = spawn(process.execPath, ['--input-type=module', '-e', script], { stdio: ['ignore', 'pipe', 'inherit'] });
  t.after(() => runner.kill('SIGKILL'));
  const pid = Number(await new Promise((r) => { runner.stdout.once('data', (d) => r(String(d))); }));
  assert.ok(alive(pid));
  runner.kill('SIGKILL');
  assert.ok(await gone(pid), 'the server outlived its runner');
});

test('an event stream that ends, or goes silent, ends the server and the session: a gap is never papered over', async (t) => {
  const ended = serve(t, {});
  await ended.c.ready;
  const why = new Promise((r) => { ended.c.onTerminated(r); });
  await ended.c.request('POST', '/test/drop-stream');
  assert.match((await why).message, /event stream (ended|closed) while its server was running/);
  assert.ok(await gone(ended.c.pid));

  const clock = fakeClock();
  const silent = serve(t, {}, { clock });
  await silent.c.ready;
  const quiet = new Promise((r) => { silent.c.onTerminated(r); });
  clock.advance(STREAM_SILENCE_MS);
  assert.equal(silent.c.terminationError, null, 'a machine that slept gets a second chance');
  clock.advance(STREAM_RECHECK_MS);
  clock.advance(1000);
  assert.match((await quiet).message, /went silent/);
});

test('the credential list is never asked for, by any spelling, nor from any source file', async (t) => {
  const { c } = serve(t, {});
  await c.ready;
  for (const path of ['/api/credential', '/api/credential/x', 'api/credential?a=1', '/API/Credential', '/api//credential', '/api/%63redential', '/api\\credential',
    '/api/session/../credential', '/api/./credential', '/api/session/ses_1/../../credential/x?a=1', '../api/credential', '/api/cred\tential', ' /api/credential', '/api/credential#x', 'http:/api/credential']) {
    await assert.rejects(c.request('GET', path), /Crow never calls/, path);
  }
  const here = new URL('./', import.meta.url);
  for (const f of readdirSync(here).filter((n) => /^opencode-.*\.mjs$/.test(n) && !n.includes('.test.') && n !== 'opencode-server.mjs')) {
    assert.ok(!/api\/credential/.test(readFileSync(new URL(f, here), 'utf8')), f);
  }
  await c.close();
});

// --- The relay ---

async function upstream(t, answer) {
  const seen = [];
  const server = createServer(async (req, res) => {
    let body = '';
    for await (const c of req) body += c;
    seen.push({ url: req.url, method: req.method, headers: req.headers, body });
    answer(req, res);
  });
  await new Promise((r) => { server.listen(0, '127.0.0.1', r); });
  t.after(() => { server.close(); server.closeAllConnections(); });
  return { url: `http://127.0.0.1:${server.address().port}`, seen };
}

test('the relay swaps its token for the key, and serves /v1 to its own session only', async (t) => {
  const up = await upstream(t, (_q, res) => { res.writeHead(200, { 'content-type': 'text/plain', 'set-cookie': 'a=b' }); res.end('ok'); });
  const relay = await startGatewayRelay({ baseUrl: `${up.url}/gw/v1/`, key: `Bearer ${FAKE_KEY}`, headers: { 'x-crow-session': 'S' } });
  t.after(() => relay.close());
  assert.notEqual(relay.token, FAKE_KEY);
  const ask = (path, headers = {}, init = {}) => fetch(relay.url.replace(/\/v1$/, '') + path, { headers, ...init });
  const good = await ask('/v1/chat/completions?x=1', { authorization: `Bearer ${relay.token}`, 'x-crow-session': 'spoofed', cookie: 'c=d', 'x-custom': '1' }, { method: 'POST', body: '{"a":1}' });
  assert.equal(await good.text(), 'ok');
  assert.equal(good.headers.get('set-cookie'), null);
  const [got] = up.seen;
  assert.equal(got.url, '/gw/v1/chat/completions?x=1');
  assert.equal(got.body, '{"a":1}');
  assert.equal(got.headers.authorization, `Bearer ${FAKE_KEY}`);
  assert.equal(got.headers['x-crow-session'], 'S');
  assert.equal(got.headers['x-custom'], '1');
  assert.equal(got.headers.cookie, undefined);
  assert.equal((await ask('/v1/messages', { 'x-api-key': relay.token })).status, 200);
  assert.equal(up.seen[1].headers['x-api-key'], undefined);
  for (const headers of [{}, { authorization: 'Bearer wrong' }, { authorization: `Bearer ${FAKE_KEY}` }]) assert.equal((await ask('/v1/models', headers)).status, 401);
  for (const path of ['/admin', '/v1/../admin', '/v1/%2e%2e/admin', '/v1/a%2fb']) {
    const { hostname, port } = new URL(relay.url);
    const { request } = await import('node:http');
    const status = await new Promise((r) => { request({ hostname, port, path, headers: { authorization: `Bearer ${relay.token}` } }, (res) => { res.resume(); r(res.statusCode); }).end(); });
    assert.equal(status, 404, path);
  }
  assert.equal(up.seen.length, 2);
});

test('the relay follows no redirect, says when the gateway is unreachable, and needs a key', async (t) => {
  const up = await upstream(t, (_q, res) => { res.writeHead(302, { location: 'https://elsewhere.example/' }); res.end(); });
  const relay = await startGatewayRelay({ baseUrl: up.url, key: FAKE_KEY });
  t.after(() => relay.close());
  const headers = { authorization: `Bearer ${relay.token}` };
  const moved = await fetch(`${relay.url}/models`, { headers, redirect: 'manual' });
  assert.equal(moved.status, 502);
  assert.match(await moved.text(), /redirect/);
  const dead = await startGatewayRelay({ baseUrl: 'http://127.0.0.1:1', key: FAKE_KEY });
  t.after(() => dead.close());
  const down = await fetch(`${dead.url}/models`, { headers: { authorization: `Bearer ${dead.token}` } });
  assert.equal(down.status, 502);
  const said = await down.text();
  assert.match(said, /couldn't reach the gateway/);
  assert.ok(!said.includes(FAKE_KEY));
  assert.ok(!/PROXY/.test(said));
  const proxied = await startGatewayRelay({ baseUrl: 'http://127.0.0.1:1', key: FAKE_KEY, proxyVar: 'HTTPS_PROXY' });
  t.after(() => proxied.close());
  assert.match(await (await fetch(`${proxied.url}/models`, { headers: { authorization: `Bearer ${proxied.token}` } })).text(), /directly: HTTPS_PROXY is set/);
  await assert.rejects(startGatewayRelay({ baseUrl: up.url, key: ' Bearer ' }), /no key/);
  assert.equal(gatewayKey(' bearer  abc '), 'abc');
});

test('the relay is off every proxy, and what the user exempted still counts', () => {
  const both = (v) => ({ NO_PROXY: v, no_proxy: v });
  for (const [env, want] of [
    [{}, both('127.0.0.1')], [{ HTTP_PROXY: 'http://proxy.example.test:3128' }, both('127.0.0.1')],
    [{ NO_PROXY: 'a.test, .b.test' }, both('a.test, .b.test,127.0.0.1')], [{ no_proxy: 'a.test' }, both('a.test,127.0.0.1')],
    // Grok reads the first, even an empty one, and curl the second.
    [{ NO_PROXY: 'a.test', no_proxy: 'b.test' }, { NO_PROXY: 'a.test,127.0.0.1', no_proxy: 'b.test,127.0.0.1' }], [{ NO_PROXY: '', no_proxy: 'b.test' }, both('b.test,127.0.0.1')],
    [{ NO_PROXY: ' ', no_proxy: '' }, both('127.0.0.1')], [{ NO_PROXY: 'a.test 127.0.0.1' }, both('a.test 127.0.0.1')], [{ NO_PROXY: '127.0.0.10' }, both('127.0.0.10,127.0.0.1')],
    // Grok's `*` leaves an IP address on the proxy; curl's is one only on its own.
    [{ NO_PROXY: '*' }, { NO_PROXY: '*,127.0.0.1', no_proxy: '*' }], [{ no_proxy: ' * ' }, { NO_PROXY: '*,127.0.0.1', no_proxy: '*' }],
  ]) assert.deepEqual(relayProxyExemption(env), want, JSON.stringify(env));
});

test('the runner\'s own requests use neither fetch nor Node\'s shared agent, which NODE_USE_ENV_PROXY sends through the user\'s proxy', async (t) => {
  const up = await upstream(t, (_q, res) => { res.writeHead(200, { 'content-type': 'application/json' }); res.end('{"data":[{"id":"m"}]}'); });
  const relay = await startGatewayRelay({ baseUrl: up.url, key: FAKE_KEY });
  t.after(() => relay.close());
  const { c } = serve(t, {});
  const saved = [http.globalAgent, globalThis.fetch];
  t.after(() => { [http.globalAgent, globalThis.fetch] = saved; });
  const shared = () => { throw new Error('through the shared agent'); };
  http.globalAgent = Object.assign(new http.Agent(), { addRequest: shared });
  globalThis.fetch = shared;
  assert.throws(() => http.get(up.url), /through the shared agent/);
  assert.deepEqual(await readGatewayModels({ url: relay.url, token: relay.token, timeoutMs: 10_000 }), [{ id: 'm' }]);
  assert.equal(up.seen[0].headers.authorization, `Bearer ${FAKE_KEY}`);
  await c.ready;
  assert.ok(await c.request('GET', '/api/info'));
});

test('a model list that can\'t be read says why', async (t) => {
  let answer = (_q, res) => { res.writeHead(401); res.end('{"error":{"message":"no such key"}}'); };
  const up = await upstream(t, (q, res) => answer(q, res));
  const relay = await startGatewayRelay({ baseUrl: up.url, key: FAKE_KEY });
  t.after(() => relay.close());
  const read = (timeoutMs = 10_000) => readGatewayModels({ url: relay.url, token: relay.token, timeoutMs });
  await assert.rejects(read(), /refused to list its models \(HTTP 401\): no such key/);
  answer = (_q, res) => { res.end('{"data":[]}'); };
  await assert.rejects(read(), /offers no models/);
  answer = (_q, res) => { res.writeHead(200, { 'content-length': 100 }); res.write('{"data"'); setTimeout(() => res.destroy(), 50); };
  await assert.rejects(read(), /couldn't read the gateway's models: /);
  answer = () => {};
  await assert.rejects(read(100), /couldn't read the gateway's models: .*timeout/);
  relay.close();
  await assert.rejects(read(), /couldn't read the gateway's models: .*ECONNREFUSED/);
});

test('an answer the gateway cuts short is cut short for OpenCode too, and a call it gives up is given up upstream', async (t) => {
  let closed;
  const gaveUp = new Promise((r) => { closed = r; });
  const up = await upstream(t, (req, res) => {
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    res.write('data: half\n\n');
    if (req.url.endsWith('/cut')) setTimeout(() => res.destroy(), 20);
    else res.on('close', closed);
  });
  const relay = await startGatewayRelay({ baseUrl: up.url, key: FAKE_KEY });
  t.after(() => relay.close());
  const headers = { authorization: `Bearer ${relay.token}` };
  await assert.rejects(fetch(`${relay.url}/cut`, { headers }).then((r) => r.text()));
  const stop = new AbortController();
  await fetch(`${relay.url}/long`, { headers, signal: stop.signal });
  stop.abort();
  await gaveUp;
});
