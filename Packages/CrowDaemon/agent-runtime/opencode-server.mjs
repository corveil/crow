// OpenCode's own server, as the runner's child (crow#2036, ADR 0050): one
// `opencode serve --stdio --port 0` per session, its HTTP API and its event
// stream. opencode-bridge.mjs drives it.
//
// - **It never outlives the runner.** It runs in its own process group under
//   the watcher (claude-process.mjs), which kills the group when the runner
//   dies, crash included; and `--stdio` ends it when its stdin ends.
// - **Its database is Crow's own** (`OPENCODE_DB`), one shared by Crow's
//   sessions, and so is its data folder (`XDG_DATA_HOME`). The folder matters
//   as much: OpenCode fills a new database from the `auth.json` in it, so on
//   the user's folder the first start would copy their sign-ins. An OpenCode
//   user signs in twice, once for themselves and once for Crow.
// - **It is loopback only, behind a random password** the runner makes for it.
// - **`GET /api/credential` is never called**: it returns secret values. The
//   client refuses every path under it.
//
// The event stream is what the session is drawn from. If it ends, or says
// nothing for longer than OpenCode's 15 s heartbeat allows, while the process
// lives, events were lost, so the server is ended and the session with it:
// a gap is never papered over.

import { execFile } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { request as httpRequest } from 'node:http';
import { homedir } from 'node:os';
import { isAbsolute, join } from 'node:path';
import { stripVTControlCharacters } from 'node:util';
import { stripInheritedSession } from './bridge.mjs';
import { killGroup, spawnProcessGroup } from './claude-process.mjs';
import { compareVersions, createStderrTail, stderrExcerpt } from './codex-app-server.mjs';
import { CROW_PLUGIN_ENV, CROW_PLUGIN_SOURCE } from './opencode-plugin.mjs';
import { oneLine } from './runtime-events.mjs';

/** The oldest OpenCode the runner drives: what it was built and checked against. OpenCode 1 has another API. */
export const OPENCODE_VERSION_FLOOR = '2.6.7';
export const REQUEST_TIMEOUT_MS = 60_000;
export const VERSION_TIMEOUT_MS = 15_000;
/** OpenCode sends a heartbeat every 15 s. */
export const STREAM_SILENCE_MS = 90_000;
/** After that silence, this much more: a machine that slept wakes with the timer already due. */
export const STREAM_RECHECK_MS = 30_000;
/** `close()`: stdin's end, then this long, then SIGTERM. */
export const CLOSE_GRACE_MS = 2_000;
/** SIGTERM, then this long, then SIGKILL. */
export const KILL_GRACE_MS = 3_000;
/** How long the stream's end waits for the process's exit, which says more. */
export const EXIT_STATUS_GRACE_MS = 500;
/** One event, or one answer. A file the agent read, or an image, can be large. */
export const MAX_MESSAGE_BYTES = 128 * 1024 * 1024;

/** Names another folder for Crow's OpenCode data (tests, and a crowd whose data is elsewhere). */
export const OPENCODE_DATA_ENV = 'CROW_OPENCODE_DATA';

/** What the runner sets for the server, and what the agent's commands never see. */
export const SERVER_ENV = Object.freeze([
  'OPENCODE_DB', 'OPENCODE_CONFIG_CONTENT', 'OPENCODE_PASSWORD', 'OPENCODE_SERVER_PASSWORD', 'OPENCODE_DISABLE_AUTOUPDATE',
  CROW_PLUGIN_ENV, OPENCODE_DATA_ENV,
]);

/**
 * Keeps the project's own config, plugins, MCP servers, agents, commands,
 * skills and AGENTS.md out (crow#2039). OpenCode doesn't document it, so a
 * review's start checks what loaded (opencode-bridge.mjs), and the live test
 * shows it on a hostile clone. OpenCode reads the first name before the second.
 */
export const PROJECT_CONFIG_OFF = 'OPENCODE_CONFIG_PROJECT_DISABLE';
/** The user's own config by path. A relative one is resolved in the server's folder, which for a review is the clone. */
const CONFIG_PATH_ENV = ['OPENCODE_CONFIG', 'OPENCODE_CONFIG_DIR'];

const realClock = {
  now: () => Date.now(),
  setTimeout: (fn, ms) => { const t = setTimeout(fn, ms); if (t.unref) t.unref(); return t; },
  clearTimeout: (t) => clearTimeout(t),
};

/** Why the server, or a request to it, ended. `kind`: version | start | exited | stream | closed | retired | http | timeout | connection. */
export class OpencodeServerError extends Error {
  constructor(kind, message, extra = {}) {
    super(message);
    this.name = 'OpencodeServerError';
    this.kind = kind;
    Object.assign(this, extra);
  }
}

/** Crow's folder for OpenCode: its database and its data. Never OpenCode's own (`~/.local/share/opencode`). */
export function opencodePaths(env = process.env) {
  const named = env[OPENCODE_DATA_ENV];
  const root = named && isAbsolute(named) ? named : join(env.HOME || homedir(), '.local', 'share', 'crow', 'opencode');
  return { root, db: join(root, 'crow.db'), data: join(root, 'data') };
}

/**
 * Make Crow's OpenCode folder and write the plugin into it. The plugin's
 * folder is named by its content, so a newer Crow never changes the one a
 * running session loaded; one that was edited is written again.
 */
export function ensureOpencodeFiles(paths, source = CROW_PLUGIN_SOURCE) {
  for (const dir of [paths.root, paths.data]) mkdirSync(dir, { recursive: true, mode: 0o700 });
  const plugin = join(paths.root, `plugin-${createHash('sha256').update(source).digest('hex').slice(0, 16)}`);
  const file = join(plugin, 'index.js');
  mkdirSync(plugin, { recursive: true, mode: 0o700 });
  let current = null;
  try { current = readFileSync(file, 'utf8'); } catch (_) { /* not written yet */ }
  if (current !== source) {
    // Whole or not at all: another session may be loading it.
    const draft = `${file}.${process.pid}.${randomBytes(4).toString('hex')}`;
    writeFileSync(draft, source, { mode: 0o600 });
    renameSync(draft, file);
  }
  return plugin;
}

/**
 * The server's environment: the runner's, less what names another session and
 * the gateway key (the relay holds it), plus Crow's database, data folder,
 * config, password and the plugin's settings.
 *
 * @param {object} o
 * @param {object} o.env          The runner's environment.
 * @param {object} o.paths        `opencodePaths`.
 * @param {object} o.config       OPENCODE_CONFIG_CONTENT, as an object.
 * @param {string} o.password
 * @param {string[]} [o.drop]     Names OpenCode itself never gets (the gateway key).
 * @param {string[]} [o.hide]     Names OpenCode gets and its commands don't (`exclude_env`).
 * @param {object}  [o.plugin]    The plugin's other settings (`provider`, `base_url`, `tools`).
 * @param {boolean} [o.review]    Load nothing from the project: it is a pull request's clone.
 */
export function opencodeServerEnv({ env, paths, config, password, drop = [], hide = [], plugin = {}, review = false }) {
  const out = stripInheritedSession(env);
  for (const name of [...SERVER_ENV, ...drop]) delete out[name];
  if (review) {
    out[PROJECT_CONFIG_OFF] = '1';
    for (const name of CONFIG_PATH_ENV) if (out[name] && !isAbsolute(out[name])) delete out[name];
  }
  // Whatever the user set for their data folder is what their commands go on seeing.
  const restore = { XDG_DATA_HOME: typeof env.XDG_DATA_HOME === 'string' ? env.XDG_DATA_HOME : null };
  return Object.assign(out, {
    OPENCODE_DB: paths.db,
    XDG_DATA_HOME: paths.data,
    OPENCODE_CONFIG_CONTENT: JSON.stringify(config),
    OPENCODE_PASSWORD: password,
    // Nothing is updated under the user's hands.
    OPENCODE_DISABLE_AUTOUPDATE: '1',
    [CROW_PLUGIN_ENV]: JSON.stringify({ ...plugin, ...(review ? { review } : {}), hide: [...new Set([...SERVER_ENV, ...drop, ...hide])], restore }),
  });
}

/** A version in `opencode --version`'s words (`opencode v2.6.7`; OpenCode 1 prints `1.1.29`), or null. */
export function parseOpencodeVersion(text) {
  const m = /(?:^|\s)v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)(?:\s|$)/.exec(String(text || ''));
  return m ? m[1] : null;
}

/** Why this OpenCode is too old, or null. */
export function versionProblem(version, floor = OPENCODE_VERSION_FLOOR) {
  if (!version) return `Crow couldn't tell which OpenCode this is, and needs ${floor} or later.`;
  if (compareVersions(version, floor) >= 0) return null;
  const why = /^[01]\./.test(version) ? ' OpenCode 1 has a different API.' : '';
  return `OpenCode ${version} is too old: Crow needs ${floor} or later.${why} Update OpenCode, then start the session again.`;
}

/** `binary --version`, before the server starts: OpenCode 1 has no `--stdio`, and would only look hung. */
export function readOpencodeVersion({ binary, env, cwd, timeoutMs = VERSION_TIMEOUT_MS, run = execFile }) {
  return new Promise((resolve, reject) => {
    run(binary, ['--version'], { env, cwd, timeout: timeoutMs, encoding: 'utf8', killSignal: 'SIGKILL' }, (error, stdout, stderr) => {
      const version = parseOpencodeVersion(stripVTControlCharacters(`${stdout || ''}\n${stderr || ''}`));
      if (version) { resolve(version); return; }
      const why = error ? oneLine(error.killed ? `no answer in ${Math.round(timeoutMs / 1000)} s` : error.message, 300)
        : `it printed ${JSON.stringify(oneLine(stdout, 100))}`;
      reject(new OpencodeServerError('version', `Crow couldn't read OpenCode's version from ${binary}: ${why}`));
    });
  });
}

/**
 * Start OpenCode's server and connect to its events.
 *
 * @param {object} o
 * @param {string} o.binary
 * @param {string} o.cwd
 * @param {object} o.env          `opencodeServerEnv`'s.
 * @param {string} o.password     The one in `env`.
 * @param {Function} o.onEvent    `(event) => void`, each of OpenCode's events in order.
 * @param {object} [o.clock]
 * @param {Function} [o.log]
 * @param {Function} [o.spawnGroup]  spawnProcessGroup, injected in tests.
 * @returns The client, at once: `ready` settles when the server answers and its events flow.
 */
export function spawnOpencodeServer({ binary, cwd, env, password, onEvent, clock = realClock, log = () => {}, spawnGroup = spawnProcessGroup }) {
  const stderrTail = createStderrTail();
  let exitStatus = null;
  let resolveExited;
  const exited = new Promise((resolve) => { resolveExited = resolve; });
  const { child, marker } = spawnGroup({ command: binary, args: ['serve', '--stdio', '--port', '0'], cwd, env }, {
    label: 'crow-opencode',
    onStderr: (text) => stderrTail.append(text),
    onExit: (code, signal) => settleExit({ code, signal }),
  });
  child.once('error', (error) => settleExit({ code: null, signal: null, error }));
  if (child.stdin) child.stdin.on('error', () => {});

  let ended = null; // the error that ended the client
  const listeners = new Set();
  const inFlight = new Set();
  let base = null;
  let stream = null;
  let silence = null;
  let version = null;

  function settleExit(status) {
    if (exitStatus) return;
    exitStatus = status;
    resolveExited(status);
    terminate(exitError());
  }

  function exitError() {
    const { code, signal, error } = exitStatus;
    const said = stderrExcerpt(stderrTail.read());
    const how = error ? `couldn't start: ${error.message}` : signal ? `was killed by ${signal}` : `exited with code ${code}`;
    return new OpencodeServerError('exited', `OpenCode's server ${how}${said ? `: ${said}` : ''}`);
  }

  function terminate(error) {
    if (ended) return;
    ended = error;
    if (silence) { clock.clearTimeout(silence); silence = null; }
    if (stream) { stream.destroy(); stream = null; }
    for (const fail of Array.from(inFlight)) fail(error);
    for (const listener of Array.from(listeners)) {
      try { listener(error); } catch (e) { log(`opencode: ${e && e.message}`); }
    }
    listeners.clear();
  }

  function kill() {
    if (exitStatus) return;
    const signal = (name) => { if (!killGroup(child.pid, name)) { try { child.kill(name); } catch (_) { /* gone */ } } };
    signal('SIGTERM');
    const timer = clock.setTimeout(() => { if (!exitStatus) signal('SIGKILL'); }, KILL_GRACE_MS);
    exited.then(() => clock.clearTimeout(timer));
  }

  // --- HTTP ---

  function headers(extra = {}) {
    return { authorization: `Basic ${Buffer.from(`opencode:${password}`).toString('base64')}`, ...extra };
  }

  /**
   * One API call: the answer's JSON, `null` for none. Every call has a
   * deadline. Throws an OpencodeServerError; `status` is set for an HTTP one.
   */
  function request(method, path, { query, body, timeoutMs = REQUEST_TIMEOUT_MS } = {}) {
    // It returns stored secrets in the clear (the ticket's rule). No caller has a reason to.
    // Judged by where it leads, and only a path that leads where it reads: a `..`
    // in an id would call something else than its caller wrote.
    let url = null;
    try { url = new URL(path, base || 'http://127.0.0.1'); } catch (_) { /* refused below */ }
    if (!url || url.pathname !== path.split('?')[0] || /^\/api\/credential(\/|$)/i.test(url.pathname) || /%|\\|\/\//.test(path)) {
      return Promise.reject(new OpencodeServerError('closed', `Crow never calls ${oneLine(path, 100)}`));
    }
    if (ended) return Promise.reject(ended);
    if (!base) return Promise.reject(new OpencodeServerError('start', 'OpenCode\'s server isn\'t ready'));
    for (const [k, v] of Object.entries(query || {})) if (v !== undefined && v !== null) url.searchParams.set(k, String(v));
    const payload = body === undefined ? null : Buffer.from(JSON.stringify(body));
    return new Promise((resolve, reject) => {
      let timer = null;
      let req = null;
      const settle = (fn, value) => {
        if (!inFlight.delete(fail)) return;
        if (timer) clock.clearTimeout(timer);
        fn(value);
      };
      const fail = (error) => { settle(reject, error); if (req) req.destroy(); };
      inFlight.add(fail);
      timer = clock.setTimeout(() => fail(new OpencodeServerError('timeout',
        `OpenCode didn't answer ${method} ${url.pathname} in ${Math.round(timeoutMs / 1000)} s`)), timeoutMs);
      // No shared agent: under `NODE_USE_ENV_PROXY=1` it goes through the user's proxy, the server's password too.
      req = httpRequest(url, {
        agent: false, method, headers: headers(payload ? { 'content-type': 'application/json', 'content-length': payload.length } : {}),
      }, (res) => {
        const chunks = [];
        let size = 0;
        res.on('data', (c) => {
          size += c.length;
          if (size > MAX_MESSAGE_BYTES) fail(new OpencodeServerError('connection', `OpenCode's answer to ${url.pathname} is too large`));
          else chunks.push(c);
        });
        res.on('error', (e) => fail(new OpencodeServerError('connection', `OpenCode's answer to ${url.pathname} broke off: ${e.message}`)));
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          let json = null;
          try { json = text ? JSON.parse(text) : null; } catch (_) { /* named below */ }
          if (res.statusCode < 200 || res.statusCode >= 300) {
            const said = json && typeof json.message === 'string' ? json.message
              : json && json.error && typeof json.error.message === 'string' ? json.error.message : text;
            settle(reject, new OpencodeServerError('http', oneLine(said, 600) || `OpenCode answered HTTP ${res.statusCode}`,
              { status: res.statusCode, tag: json && typeof json._tag === 'string' ? json._tag : undefined }));
          } else if (text && json === null && text.trim() !== 'null') {
            settle(reject, new OpencodeServerError('connection', `OpenCode's answer to ${url.pathname} isn't JSON`));
          } else settle(resolve, json);
        });
      });
      req.on('error', (e) => fail(new OpencodeServerError('connection', `OpenCode's server didn't take ${method} ${url.pathname}: ${e.message}`)));
      req.end(payload || undefined);
    });
  }

  // --- Events ---

  function heard() {
    if (silence) clock.clearTimeout(silence);
    if (ended) return;
    silence = clock.setTimeout(() => {
      silence = clock.setTimeout(() => streamEnded('went silent'), STREAM_RECHECK_MS);
    }, STREAM_SILENCE_MS);
  }

  function streamEnded(how) {
    if (ended) return;
    if (silence) { clock.clearTimeout(silence); silence = null; }
    // A process that is dying ends its stream first: its exit says why.
    clock.setTimeout(() => {
      if (ended) return;
      terminate(new OpencodeServerError('stream', `OpenCode's event stream ${how} while its server was running, so Crow can't follow the session`));
      kill();
    }, EXIT_STATUS_GRACE_MS);
  }

  function connectEvents() {
    return new Promise((resolve, reject) => {
      const req = httpRequest(new URL('/api/event', base), { headers: headers({ accept: 'text/event-stream' }), agent: false }, (res) => {
        if (res.statusCode !== 200) {
          res.resume();
          reject(new OpencodeServerError('start', `OpenCode's event stream answered HTTP ${res.statusCode}`));
          return;
        }
        stream = res;
        res.setEncoding('utf8');
        let buffer = '';
        let connected = false;
        heard();
        res.on('data', (chunk) => {
          heard();
          buffer += chunk;
          if (buffer.length > MAX_MESSAGE_BYTES) { buffer = ''; streamEnded('sent an event too large to read'); res.destroy(); return; }
          // Only what is new can complete a frame.
          let from = Math.max(0, buffer.length - chunk.length - 1);
          let start = 0;
          for (let i = buffer.indexOf('\n\n', from); i !== -1; i = buffer.indexOf('\n\n', from)) {
            const frame = buffer.slice(start, i);
            start = i + 2;
            from = start;
            const data = frame.split('\n').filter((l) => l.startsWith('data:')).map((l) => l.slice(5).replace(/^ /, '')).join('\n');
            if (!data) continue;
            let event;
            try { event = JSON.parse(data); } catch (_) {
              log(`opencode: skipped an event that isn't JSON (${data.length} characters)`);
              continue;
            }
            if (!event || typeof event.type !== 'string') continue;
            if (event.type === 'server.connected') { if (!connected) { connected = true; resolve(); } continue; }
            if (ended) return;
            try { onEvent(event); } catch (e) { log(`opencode: ${event.type}: ${(e && e.stack) || e}`); }
          }
          buffer = buffer.slice(start);
        });
        res.on('end', () => streamEnded('ended'));
        res.on('error', () => streamEnded('broke off'));
        res.on('close', () => streamEnded('closed'));
      });
      req.on('error', (e) => { if (!stream) reject(new OpencodeServerError('start', `Crow couldn't read OpenCode's events: ${e.message}`)); });
      listeners.add((error) => { reject(error); req.destroy(); });
      req.end();
    });
  }

  /** The address OpenCode prints: one JSON line, `{"url": …}`. */
  const address = new Promise((resolve, reject) => {
    let buffer = '';
    if (!child.stdout) { reject(new OpencodeServerError('start', 'OpenCode has no output')); return; }
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
      if (base) return;
      buffer = (buffer + chunk).slice(-65_536);
      for (const line of buffer.split('\n')) {
        let said;
        try { said = JSON.parse(line); } catch (_) { continue; }
        if (said && typeof said.url === 'string' && /^http:\/\/(127\.0\.0\.1|localhost|\[::1\]):\d+\/?$/.test(said.url)) {
          resolve(said.url);
          return;
        }
      }
    });
    listeners.add(reject);
  });
  address.catch(() => {});

  const ready = address.then(async (url) => {
    base = url;
    const info = await request('GET', '/api/info');
    version = info && typeof info.version === 'string' ? info.version : null;
    const problem = versionProblem(version);
    if (problem) throw new OpencodeServerError('version', problem);
    await connectEvents();
    if (ended) throw ended;
  });
  ready.catch(() => {});

  return {
    ready,
    request,
    child,
    marker,
    pid: child.pid,
    /** Resolves (never rejects) once the process exited. */
    exited,
    /** Calls `listener(error)` once the client ends, whatever ended it. */
    onTerminated(listener) {
      if (ended) listener(ended);
      else listeners.add(listener);
    },
    /** Fail everything and kill the process now. */
    retire(reason) {
      terminate(new OpencodeServerError('retired', `OpenCode's server was ended: ${reason}`));
      kill();
    },
    /** End the client; OpenCode exits on its stdin's end, else on SIGTERM, then SIGKILL. */
    close({ graceMs = CLOSE_GRACE_MS } = {}) {
      terminate(new OpencodeServerError('closed', 'OpenCode\'s server was closed'));
      try { child.stdin.end(); } catch (_) { /* gone */ }
      if (exitStatus) return Promise.resolve(exitStatus);
      const timer = clock.setTimeout(kill, graceMs);
      return exited.then((status) => { clock.clearTimeout(timer); return status; });
    },
    get terminationError() { return ended; },
    get version() { return version; },
  };
}
