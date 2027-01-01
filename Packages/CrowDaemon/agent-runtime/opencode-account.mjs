// Whether Crow's OpenCode is signed in, asked of OpenCode itself (crow#2037,
// ADR 0050): crowd's host check runs `node agent-runner.mjs --opencode-account
// <opencode>` and reads the one JSON line it prints.
//
// Crow's OpenCode has a database of its own (opencode-server.mjs), so it has
// its own sign-ins: the user's are neither read nor copied, and the answer
// names the command that signs in to Crow's.
//
// It starts an `opencode serve` of its own on that database, outside any
// session, asks `GET /api/integration` and closes it. That call names each
// provider and how it is connected (a stored sign-in, or a variable's name),
// never a key. OpenCode's credential list returns keys and is never asked for
// (the client refuses it); `/api/provider` and `/api/model` can carry one from a
// config file, so they aren't asked either.
//
// The user's own OpenCode config is left out (`OPENCODE_CONFIG_DIR`): with it,
// a server starts their MCP servers and plugins, and a check must start
// nothing. So a provider whose key is written in that config isn't seen here,
// and `signed_out` is a warning, never a reason not to start.

import { randomBytes } from 'node:crypto';
import { accessSync, constants, mkdirSync, realpathSync } from 'node:fs';
import { homedir } from 'node:os';
import { delimiter, join } from 'node:path';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';
import {
  opencodePaths, opencodeServerEnv, readOpencodeVersion, spawnOpencodeServer, versionProblem,
} from './opencode-server.mjs';
import { oneLine } from './runtime-events.mjs';

/**
 * How long OpenCode gets to answer. With the close after it (CLOSE_GRACE_MS,
 * then `KILL_GRACE_MS` for one that ignores SIGTERM) the probe still ends
 * inside crowd's own wait for it (15 s, `opencodeAccountTimeout`), so its
 * reason reaches the operator.
 */
export const ACCOUNT_PROBE_TIMEOUT_MS = 10_000;
/** How often it asks whether OpenCode's plugins are up: they register the providers. */
const POLL_MS = 50;
export const CLOSE_GRACE_MS = 1_000;
const MAX_PROVIDERS = 50;

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function records(answer) { return (isRecord(answer) && Array.isArray(answer.data) ? answer.data : []).filter(isRecord); }

/** How a provider in `/api/integration` is connected. One OpenCode says must be renewed isn't a connection. */
export function usableConnections(integration) {
  return (Array.isArray(integration.connections) ? integration.connections : [])
    .filter((c) => isRecord(c) && !(isRecord(c.status) && c.status.status === 'needs_auth'));
}

/**
 * `/api/integration`'s answer as the probe's sign-in fields. `state` is
 * `signed_in` (a sign-in stored in Crow's database), `environment` (none
 * stored, but a provider's key is in the environment) or `signed_out`.
 * `providers` lists each as `{name, source: 'stored' | 'environment',
 * variable?}`. An MCP server's sign-in is no model provider's, and one that
 * OpenCode says must be renewed isn't a sign-in.
 */
export function integrationState(answer) {
  const providers = [];
  for (const integration of records(answer)) {
    if (isRecord(integration.metadata) && integration.metadata.source === 'mcp') continue;
    const name = oneLine(String(integration.name || integration.id || ''), 80);
    if (!name) continue;
    const usable = usableConnections(integration);
    if (usable.some((c) => c.type === 'credential')) { providers.push({ name, source: 'stored' }); continue; }
    const env = usable.find((c) => c.type === 'env');
    if (env) providers.push({ name, source: 'environment', ...(typeof env.name === 'string' && env.name ? { variable: oneLine(env.name, 80) } : {}) });
  }
  providers.sort((a, b) => (a.source === b.source ? 0 : a.source === 'stored' ? -1 : 1));
  const state = !providers.length ? 'signed_out' : providers[0].source === 'stored' ? 'signed_in' : 'environment';
  return { state, providers: providers.slice(0, MAX_PROVIDERS) };
}

/** `text` as one shell word, the home folder as `$HOME`: the command is shown, and pasted into any shell. */
function shellWord(text, home) {
  const rest = home && home !== '/' && text.startsWith(`${home}/`) ? text.slice(home.length) : null;
  const quoted = (rest ?? text).replace(/[\\"$`]/g, '\\$&');
  return rest === null ? `"${quoted}"` : `"$HOME${quoted}"`;
}

/** The first `name` on PATH that can run, or null. */
function onPath(name, env) {
  for (const dir of String(env.PATH || '').split(delimiter)) {
    if (!dir) continue;
    try { accessSync(join(dir, name), constants.X_OK); return join(dir, name); } catch (_) { /* not in this one */ }
  }
  return null;
}
function real(p) { try { return realpathSync(p); } catch (_) { return p; } }

/**
 * What the operator runs to sign in to Crow's OpenCode. `--standalone` is
 * needed: without it `opencode auth login` hands the key to the user's own
 * background service, which stores it in the user's database.
 */
export function signInCommand({ binary, paths, env = process.env }) {
  const home = env.HOME || homedir();
  const found = onPath('opencode', env);
  const program = found && real(found) === real(binary) ? 'opencode' : shellWord(binary, home);
  return `OPENCODE_DB=${shellWord(paths.db, home)} XDG_DATA_HOME=${shellWord(paths.data, home)} ${program} auth login --standalone`;
}

/**
 * Ask OpenCode for its sign-ins. Always resolves, with `{type:
 * 'opencode_account', ok, opencode_version, state, providers,
 * sign_in_command, problem}`; `ok: false` names why in `problem` (an OpenCode
 * below the floor, one that didn't start or answer).
 *
 * @param {object}   deps
 * @param {string}   deps.binary
 * @param {object}   [deps.env]
 * @param {number}   [deps.timeoutMs]
 * @param {Function} [deps.spawnServer]  opencode-server.mjs `spawnOpencodeServer`, and the version read:
 * @param {Function} [deps.readVersion]
 */
export async function probeOpencodeAccount(deps) {
  const {
    binary, env = process.env, timeoutMs = ACCOUNT_PROBE_TIMEOUT_MS, spawnServer = spawnOpencodeServer, readVersion = readOpencodeVersion,
  } = deps;
  const out = { type: 'opencode_account', ok: false, opencode_version: null, state: null, providers: [], sign_in_command: null, problem: null };
  const paths = opencodePaths(env);
  const started = Date.now();
  const left = () => Math.max(1, timeoutMs - (Date.now() - started));
  let client = null;
  let timer = null;
  const late = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`OpenCode didn't answer in ${Math.round(timeoutMs / 1000)} s`)), timeoutMs);
  });
  late.catch(() => {});
  try {
    out.sign_in_command = signInCommand({ binary, paths, env });
    // An empty folder in place of the user's config.
    const noConfig = join(paths.root, 'no-config');
    for (const dir of [paths.root, paths.data, noConfig]) mkdirSync(dir, { recursive: true, mode: 0o700 });
    const password = randomBytes(24).toString('hex');
    const serverEnv = Object.assign(opencodeServerEnv({ env, paths, password, config: { autoupdate: false }, drop: [GATEWAY_KEY_ENV] }), {
      OPENCODE_CONFIG_DIR: noConfig, OPENCODE_DISABLE_MODELS_FETCH: '1', OPENCODE_DISABLE_CLAUDE_CODE: '1',
    });
    delete serverEnv.OPENCODE_CONFIG;
    out.opencode_version = await Promise.race([readVersion({ binary, env: serverEnv, cwd: paths.root, timeoutMs: left() }), late]);
    const old = versionProblem(out.opencode_version);
    if (old) throw new Error(old);
    client = spawnServer({ binary, cwd: paths.root, env: serverEnv, password, onEvent: () => {} });
    await Promise.race([client.ready, late]);
    const query = { 'location[directory]': paths.root };
    // The providers are registered by OpenCode's own plugins, which load after the server answers.
    for (;;) {
      const plugins = records(await client.request('GET', '/api/plugin', { query, timeoutMs: left() }));
      const loading = plugins.some((p) => !isRecord(p.state) || !['active', 'failed'].includes(p.state.status));
      if (plugins.length && !loading) break;
      await Promise.race([new Promise((resolve) => { setTimeout(resolve, POLL_MS); }), late]);
    }
    const answer = await client.request('GET', '/api/integration', { query, timeoutMs: left() });
    if (!isRecord(answer) || !Array.isArray(answer.data)) throw new Error('OpenCode answered its sign-ins in a shape Crow doesn\'t know');
    Object.assign(out, integrationState(answer));
    out.ok = true;
  } catch (e) {
    out.problem = oneLine(String((e && e.message) || e), 300);
  } finally {
    clearTimeout(timer);
    if (client) {
      try { await client.close({ graceMs: CLOSE_GRACE_MS }); } catch (_) { /* gone already */ }
    }
  }
  return out;
}

