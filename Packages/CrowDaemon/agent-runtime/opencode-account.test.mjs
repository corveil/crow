// node --test — Crow's OpenCode's sign-in probe (crow#2037):
// opencode-account.mjs against a stand-in server process. The answers are
// written from what OpenCode 2.6.7's `GET /api/integration` gave in a
// throwaway home, with fake keys; opencode-live.test.mjs asks the real one.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';
import { ACCOUNT_PROBE_TIMEOUT_MS, CLOSE_GRACE_MS, integrationState, probeOpencodeAccount, signInCommand } from './opencode-account.mjs';
import { KILL_GRACE_MS } from './opencode-server.mjs';
import { opencodePaths } from './opencode-server.mjs';

const FAKE = fileURLToPath(new URL('./fixtures/opencode/fake-opencode.mjs', import.meta.url));
const RUNNER = fileURLToPath(new URL('./runner.mjs', import.meta.url));
const FAKE_KEY = 'sk-citadel-TESTTESTTEST';

const row = (id, name, connections, extra = {}) => ({ id, name, methods: [{ id: 'key', type: 'key' }], connections, ...extra });
const NONE = row('groq', 'Groq', []);
const STORED = row('openai', 'OpenAI', [{ type: 'credential', id: 'cred_1', label: 'OpenAI', method: 'key' }]);
const ENV = row('anthropic', 'Anthropic', [{ type: 'env', name: 'ANTHROPIC_API_KEY' }]);

function world(t, how = {}, extra = {}) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'crow-opencode-account-')));
  t.after(() => rmSync(root, { recursive: true, force: true, maxRetries: 5 }));
  const log = join(root, 'log');
  return {
    root, env: { PATH: process.env.PATH, HOME: root, FAKE_OPENCODE: JSON.stringify({ log, ...how }), ...extra },
    lines: () => (existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n') : []),
  };
}

test('the state is OpenCode\'s own: stored here, in the environment, or neither', () => {
  assert.deepEqual(integrationState({ data: [NONE] }), { state: 'signed_out', providers: [] });
  assert.deepEqual(integrationState({ data: [NONE, ENV] }), {
    state: 'environment', providers: [{ name: 'Anthropic', source: 'environment', variable: 'ANTHROPIC_API_KEY' }],
  });
  assert.deepEqual(integrationState({ data: [ENV, STORED] }), {
    state: 'signed_in',
    providers: [{ name: 'OpenAI', source: 'stored' }, { name: 'Anthropic', source: 'environment', variable: 'ANTHROPIC_API_KEY' }],
  });
  // An MCP server's sign-in is no model provider's; one to renew is no sign-in.
  const mcp = row('mcp:linear', 'linear', STORED.connections, { metadata: { source: 'mcp' } });
  const stale = row('openai', 'OpenAI', [{ ...STORED.connections[0], status: { status: 'needs_auth' } }]);
  assert.equal(integrationState({ data: [mcp, stale] }).state, 'signed_out');
  for (const odd of [null, {}, { data: null }, { data: [null, 'x', { connections: [null] }] }]) assert.equal(integrationState(odd).state, 'signed_out');
});

test('the probe asks only for the sign-ins, on Crow\'s database, without the user\'s config', async (t) => {
  const w = world(t, { integrations: { data: [NONE, STORED] }, loadingPolls: 4 }, {
    OPENCODE_DB: '/the/users.db', OPENCODE_CONFIG: '/the/users.json', OPENCODE_CONFIG_DIR: '/the/users', [GATEWAY_KEY_ENV]: FAKE_KEY,
  });
  const out = await probeOpencodeAccount({ binary: FAKE, env: w.env });
  assert.deepEqual(out, {
    type: 'opencode_account', ok: true, opencode_version: '2.6.7', state: 'signed_in', providers: [{ name: 'OpenAI', source: 'stored' }],
    sign_in_command: out.sign_in_command, problem: null,
  });
  const [first, ...asked] = w.lines();
  const own = JSON.parse(first);
  const root = join(w.root, '.local/share/crow/opencode');
  assert.equal(own.db, join(root, 'crow.db'));
  assert.equal(own.data, join(root, 'data'));
  assert.equal(own.config_dir, join(root, 'no-config'));
  assert.equal(own.cwd, root);
  assert.deepEqual(readdirSync(own.config_dir), []);
  for (const name of [GATEWAY_KEY_ENV, 'OPENCODE_CONFIG']) assert.ok(!own.names.includes(name), name);
  // Never the credentials, nor a call that can carry a key from a config file.
  assert.deepEqual([...new Set(asked)].sort(), ['GET /api/event', 'GET /api/info', 'GET /api/integration', 'GET /api/plugin']);
  assert.equal(asked.filter((l) => l === 'GET /api/plugin').length, 5, 'it waits for the plugins that register the providers');
});

test('an OpenCode that is too old, dies, hangs or answers oddly is ok: false with why', async (t) => {
  const ask = (how, deps = {}) => { const w = world(t, how); return probeOpencodeAccount({ binary: FAKE, env: w.env, ...deps }); };
  const old = await ask({ version: '1.1.29' });
  assert.equal(old.ok, false);
  assert.equal(old.state, null);
  assert.match(old.problem, /OpenCode 1\.1\.29 is too old/);
  assert.match((await ask({ serve: 'crash' })).problem, /exited with code 3: error: the database is locked/);
  assert.match((await ask({ serve: 'hang' }, { timeoutMs: 1_500 })).problem, /didn't answer/);
  // Plugins that never load: no answer, rather than "signed out".
  const loading = await ask({ loadingPolls: 1e9 }, { timeoutMs: 1_500 });
  assert.equal(loading.state, null);
  assert.match(loading.problem, /didn't answer/);
  assert.match((await ask({ integrations: { nope: 1 } })).problem, /a shape Crow doesn't know/);
  const missing = await probeOpencodeAccount({ binary: '/nonexistent/opencode', env: world(t).env });
  assert.equal(missing.ok, false);
  assert.match(missing.problem, /ENOENT/);
  // Whatever went wrong, it still says how to sign in.
  assert.match(missing.sign_in_command, /auth login --standalone$/);
});

test('an OpenCode that ignores SIGTERM keeps its own reason: the probe and its close end inside crowd\'s wait', async (t) => {
  assert.ok(ACCOUNT_PROBE_TIMEOUT_MS + CLOSE_GRACE_MS + KILL_GRACE_MS < 15_000, 'opencodeAccountTimeout');
  const w = world(t, { serve: 'stubborn', loadingPolls: 1e9 });
  const started = Date.now();
  const out = await probeOpencodeAccount({ binary: FAKE, env: w.env, timeoutMs: 1_500 });
  assert.match(out.problem, /didn't answer/);
  // It did take the SIGKILL, so the sum above is the real worst case.
  assert.ok(Date.now() - started >= CLOSE_GRACE_MS + KILL_GRACE_MS, `${Date.now() - started} ms`);
});

test('a data folder that can\'t be made is a problem, not a crash', async (t) => {
  const w = world(t);
  writeFileSync(join(w.root, 'file'), '');
  const out = await probeOpencodeAccount({ binary: FAKE, env: { ...w.env, CROW_OPENCODE_DATA: join(w.root, 'file') } });
  assert.equal(out.ok, false);
  assert.match(out.problem, /EEXIST|ENOTDIR/);
});

test('the sign-in command names Crow\'s database, and the opencode Crow runs', (t) => {
  const { root } = world(t);
  const bin = join(root, 'bin');
  mkdirSync(bin);
  writeFileSync(join(bin, 'opencode'), '#!/bin/sh\n');
  chmodSync(join(bin, 'opencode'), 0o755);
  const env = { HOME: root, PATH: `/nonexistent:${bin}` };
  const paths = opencodePaths(env);
  const where = 'OPENCODE_DB="$HOME/.local/share/crow/opencode/crow.db" XDG_DATA_HOME="$HOME/.local/share/crow/opencode/data"';
  assert.equal(signInCommand({ binary: join(bin, 'opencode'), paths, env }), `${where} opencode auth login --standalone`);
  // The one a shell finds, through a link.
  symlinkSync(join(bin, 'opencode'), join(root, 'oc'));
  assert.equal(signInCommand({ binary: join(root, 'oc'), paths, env }), `${where} opencode auth login --standalone`);
  // Another than the one on PATH (`defaults.binaries`) is named in full, as one shell word.
  assert.equal(signInCommand({ binary: `${root}/my tools/$x/opencode`, paths, env }), `${where} "$HOME/my tools/\\$x/opencode" auth login --standalone`);
  assert.equal(signInCommand({ binary: '/opt/opencode', paths, env: { HOME: root, PATH: '' } }), `${where} "/opt/opencode" auth login --standalone`);
});

test('the runner prints the answer as one line and exits', async (t) => {
  const w = world(t, { integrations: { data: [ENV] } });
  const { code, stdout } = await new Promise((resolve) => {
    execFile(process.execPath, [RUNNER, '--opencode-account', FAKE], { env: w.env, encoding: 'utf8' }, (error, out) => resolve({ code: error ? error.code : 0, stdout: out }));
  });
  assert.equal(code, 0);
  assert.equal(stdout.trim().split('\n').length, 1);
  assert.equal(JSON.parse(stdout).state, 'environment');
});
