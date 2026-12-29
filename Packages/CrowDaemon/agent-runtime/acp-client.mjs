// Crow's client for the Agent Client Protocol, version 1 (crow#2041, ADR 0050
// decision 2): one agent's process, spoken to over its stdin and stdout. It
// knows no agent by name; acp-bridge.mjs brings a profile (acp-profile.mjs)
// that says how to start one.
//
// The messages are `@agentclientprotocol/sdk`'s: it matches answers to
// requests, checks what the agent sends against ACP's schema, handles one
// message at a time in the order they came, and answers a request nobody
// handles with "Method not found". This file adds what it leaves to its user:
//
// - **The process.** Its own group, under the runner's watcher
//   (claude-process.mjs). Crow stops it with signals. Some agents go on
//   running when stdin closes, so that alone is never relied on.
// - **Deadlines.** Each request has one, except the prompt, which takes as
//   long as the turn. After a missed one nobody knows what the agent did, so
//   the process is retired, as codex-app-server.mjs does.
// - **What went wrong.** An exit's status and the last error on stderr are in
//   what every pending request fails with.
// - **Stray lines.** A line on stdout that isn't a message costs only itself.
//   100 in a row, or one line over the cap, end the connection.
// - **The version.** The client asks for version 1 and refuses any other
//   answer. All version checks are here, so version 2 can be added beside it.

import { RequestError, client as acpApp } from '@agentclientprotocol/sdk';
import { stripVTControlCharacters } from 'node:util';
import { killGroup, spawnProcessGroup } from './claude-process.mjs';
import {
  EXIT_STATUS_GRACE_MS, KILL_GRACE_MS, MAX_CONSECUTIVE_STRAY_LINES, MAX_MESSAGE_BYTES, STDOUT_DRAIN_AFTER_EXIT_MS, createStderrTail,
  stderrExcerpt,
} from './codex-app-server.mjs';

export { RequestError };

/** The version Crow speaks. ACP versions are whole numbers. */
export const ACP_VERSION = 1;
export const REQUEST_DEADLINE_MS = 60_000;
/** How long `close()` lets the agent end by itself before the first signal. */
export const ACP_CLOSE_GRACE_MS = 2_000;

/** ACP's error codes with a meaning of their own here. */
export const AUTH_REQUIRED = -32000;

/** Every `session/update` in version 1's schema. A test compares this with the SDK's copy. */
export const KNOWN_UPDATES = Object.freeze([
  'user_message_chunk', 'agent_message_chunk', 'agent_thought_chunk', 'tool_call', 'tool_call_update', 'plan', 'plan_update', 'plan_removed',
  'available_commands_update', 'current_mode_update', 'config_option_update', 'session_info_update', 'usage_update', 'notice',
  'compaction_update', 'compaction_summary_chunk', 'subagent_update', 'session_message', 'session_message_chunk',
]);
const KNOWN_UPDATE_SET = new Set(KNOWN_UPDATES);

const realClock = {
  setTimeout: (fn, ms) => { const t = setTimeout(fn, ms); if (t && typeof t.unref === 'function') t.unref(); return t; },
  clearTimeout: (t) => clearTimeout(t),
};

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function isId(v) { return typeof v === 'string' || (typeof v === 'number' && Number.isFinite(v)); }

function excerptOf(line) {
  const flat = stripVTControlCharacters(line).replace(/\s+/g, ' ').trim();
  return flat.length > 200 ? `${flat.slice(0, 199)}…` : flat;
}

/**
 * Every failure the client reports. `kind` says which:
 *
 * - `rpc`: the agent answered with an error (`code`, `data`). The process lives on.
 * - `timeout`: no answer within the deadline. Retires the process.
 * - `exited`: the process ended (`exitCode`, `signal`, `stderr`).
 * - `transport`: stdin or stdout failed, or stdout held no messages.
 * - `version`: the agent speaks another version of ACP. Retires the process.
 * - `retired`: the process was retired, by one of the above or `retire()`.
 * - `closed`: `close()` ended the client.
 */
export class AcpError extends Error {
  constructor(kind, message, fields = {}) {
    super(message);
    this.name = 'AcpError';
    this.kind = kind;
    for (const [key, value] of Object.entries(fields)) if (value !== undefined) this[key] = value;
  }
}

/** What an agent's error says: many put the cause in `data` and only "Internal error" in `message`. */
export function rpcErrorText(error) {
  const data = isRecord(error) ? error.data : undefined;
  const more = typeof data === 'string' ? data : isRecord(data) ? [data.message, data.details].find((v) => typeof v === 'string' && v) : '';
  const message = isRecord(error) && typeof error.message === 'string' ? error.message : '';
  if (!more || message.includes(more)) return message || 'no message';
  return /^internal error$/i.test(message) || !message ? more : `${message}: ${more}`;
}

/**
 * A client over one agent's stdio. `spawnAcpAgent` builds one from a process.
 *
 * @param {object} options
 * @param {string}   options.name             The agent's name, for messages.
 * @param {import('node:stream').Writable} options.stdin
 * @param {import('node:stream').Readable} options.stdout
 * @param {Promise<{code, signal, error?}>} [options.exited]
 * @param {Function} [options.kill]           `(signal) => void`.
 * @param {{read(): string}} [options.stderrTail]
 * @param {Function} [options.onNotification] `(method, params) => void`, in order.
 * @param {Function} [options.onRequest]      `(method, params, {id, signal}) => result | Promise`. Throw a `RequestError` to
 *                                            answer with one. `signal` aborts when the agent takes the request back, or is gone.
 * @param {Function} [options.log]            `(line) => void`.
 * @param {Function} [options.tap]            `(direction, frame) => void`: every message, for tests and recorders.
 */
export function createAcpClient(options) {
  const {
    name, stdin, stdout, exited = null, kill = null, stderrTail = createStderrTail(), onNotification = () => {},
    onRequest = (method) => { throw RequestError.methodNotFound(method); }, log = () => {}, tap = () => {}, clock = realClock,
    requestTimeoutMs = REQUEST_DEADLINE_MS, maxMessageBytes = MAX_MESSAGE_BYTES,
  } = options;

  const pending = new Set(); // {method, reject, timer}
  const said = new Set();
  const listeners = new Set();
  let terminationError = null;
  let exitStatus = null;
  let ending = false;
  let killTimer = null;
  let resolveClosed;
  const closed = new Promise((resolve) => { resolveClosed = resolve; });

  function logOnce(key, line) {
    if (said.has(key)) return;
    said.add(key);
    log(line);
  }

  // --- Ending ---

  function signalProcess(signal) {
    if (!kill || exitStatus) return;
    try { kill(signal); } catch (_) { /* already gone */ }
  }

  function killProcess() {
    if (!kill || exitStatus || killTimer) return;
    signalProcess('SIGTERM');
    killTimer = clock.setTimeout(() => signalProcess('SIGKILL'), KILL_GRACE_MS);
  }

  function withStderr(message) {
    const stderr = stderrExcerpt(stderrTail.read());
    return { text: `${message}${stderr ? `: ${stderr}` : ''}`, stderr };
  }

  function exitedError(status) {
    const how = status.error ? `failed to start (${status.error.message})`
      : status.signal ? `was killed by ${status.signal}` : `exited with code ${status.code}`;
    const { text, stderr } = withStderr(`${name} ${how}`);
    return new AcpError('exited', text, { exitCode: status.code, signal: status.signal || null, stderr });
  }

  function transportError(message) {
    const { text, stderr } = withStderr(message);
    return new AcpError('transport', text, { stderr });
  }

  /** End the client, once. */
  function terminate(error, { killIt = false } = {}) {
    if (killIt) killProcess();
    if (terminationError) return;
    terminationError = error;
    const forPending = error.kind === 'timeout' || error.kind === 'version'
      ? new AcpError('retired', `${name} was stopped: ${error.message}`) : error;
    for (const entry of pending) { clock.clearTimeout(entry.timer); entry.reject(forPending); }
    pending.clear();
    connection.close(error);
    try { stdin.end(); } catch (_) { /* already closed */ }
    resolveClosed(error);
    for (const listener of listeners) {
      try { listener(error); } catch (e) { log(`acp: a termination listener failed: ${e && e.message}`); }
    }
  }

  /** stdout ended, or a write failed. The exit status says more, so wait briefly for it. */
  function endAfterExitStatus(fallback) {
    if (terminationError || ending) return;
    ending = true;
    if (exitStatus || !exited) { terminate(exitStatus ? exitedError(exitStatus) : fallback, { killIt: true }); return; }
    const timer = clock.setTimeout(() => terminate(fallback, { killIt: true }), EXIT_STATUS_GRACE_MS);
    exited.then((status) => { clock.clearTimeout(timer); terminate(exitedError(status || {})); });
  }

  if (exited) {
    exited.then((status) => {
      exitStatus = status || { code: null, signal: null };
      if (killTimer) clock.clearTimeout(killTimer);
      // What it wrote before it ended still comes. A pipe something else holds open isn't waited for.
      const timer = clock.setTimeout(endInput, STDOUT_DRAIN_AFTER_EXIT_MS);
      connection.closed.then(() => clock.clearTimeout(timer));
    });
  }

  // --- Reading ---

  let input = null;
  let inputEnded = false;
  const readable = new ReadableStream({ start(controller) { input = controller; } });
  /** The SDK handles what is queued first, and closes the connection after it. */
  function endInput() {
    if (inputEnded) return;
    inputEnded = true;
    try { input.close(); } catch (_) { /* the connection closed first */ }
  }

  let strays = 0;
  function stray(line) {
    strays += 1;
    if (strays > MAX_CONSECUTIVE_STRAY_LINES) {
      terminate(transportError(`${name} wrote ${strays} lines in a row that are not ACP messages; the last: ${excerptOf(line)}`), { killIt: true });
      return;
    }
    log(`acp: skipped a line ${name} wrote that isn't an ACP message: ${excerptOf(line)}`);
  }

  function onLine(line) {
    if (!line.trim()) return;
    let message = null;
    try { message = JSON.parse(line); } catch (_) { /* a stray */ }
    const known = isRecord(message) && (typeof message.method === 'string' ? !('id' in message) || isId(message.id)
      : isId(message.id) && ('result' in message || isRecord(message.error)));
    if (!known) { stray(line); return; }
    strays = 0;
    tap('inbound', message);
    if (message.method === 'session/update' && isRecord(message.params) && isRecord(message.params.update)) {
      const kind = message.params.update.sessionUpdate;
      // The SDK's schema would refuse each one with a line of its own in the log.
      if (!KNOWN_UPDATE_SET.has(kind)) {
        logOnce(`update:${kind}`, `acp: ${name} sent a session update Crow doesn't know, and skips: ${excerptOf(String(kind))}`);
        return;
      }
    }
    if (!inputEnded && !terminationError) input.enqueue(message.jsonrpc === '2.0' ? message : { ...message, jsonrpc: '2.0' });
  }

  let pieces = [];
  let bytesHeld = 0;
  stdout.on('data', (chunk) => {
    if (terminationError) return; // read on, so that a live process never blocks on a full pipe
    const bytes = typeof chunk === 'string' ? Buffer.from(chunk, 'utf8') : chunk;
    let start = 0;
    while (start < bytes.length && !terminationError) {
      const newline = bytes.indexOf(0x0a, start);
      const end = newline === -1 ? bytes.length : newline;
      bytesHeld += end - start;
      if (bytesHeld > maxMessageBytes) {
        pieces = [];
        terminate(transportError(`${name} sent a message of more than ${maxMessageBytes} bytes`), { killIt: true });
        return;
      }
      if (end > start) pieces.push(bytes.subarray(start, end));
      if (newline === -1) break;
      const line = Buffer.concat(pieces).toString('utf8');
      pieces = [];
      bytesHeld = 0;
      onLine(line);
      start = newline + 1;
    }
  });
  stdout.on('end', () => {
    if (pieces.length) onLine(Buffer.concat(pieces).toString('utf8'));
    pieces = [];
    endInput();
  });
  stdout.on('error', (e) => { log(`acp: ${name}'s stdout failed: ${e.message}`); endInput(); });

  // --- Writing ---

  const writable = new WritableStream({
    write(message) {
      tap('outbound', message);
      stdin.write(`${JSON.stringify(message)}\n`);
    },
  });
  stdin.on('error', (e) => {
    // Writing to a process that ended fails first: its exit says why.
    if (!terminationError) endAfterExitStatus(transportError(`${name}'s stdin failed (${e.code || e.message})`));
  });

  // --- The connection ---

  const connection = acpApp({ name: 'crow' })
    .onNotification('*', ({ method, params }) => {
      try { onNotification(method, params); } catch (e) { logOnce(`handler:${method}:${e && e.message}`, `acp: handling ${method} failed: ${e && e.stack}`); }
    })
    .onRequest('*', async ({ method, params, signal, requestId }) => onRequest(method, params, { id: requestId, signal }))
    .connect({ readable, writable });
  connection.closed.then(() => endAfterExitStatus(transportError(`${name} closed its stdout`)));

  /**
   * Send a request. Rejects with an AcpError.
   * @param {{timeoutMs?: number|null}} [opts]  null: no deadline.
   */
  function request(method, params, { timeoutMs = requestTimeoutMs } = {}) {
    if (terminationError) return Promise.reject(terminationError);
    return new Promise((resolve, reject) => {
      const entry = { method, reject, timer: null };
      const settle = (fn, value) => {
        if (!pending.delete(entry)) return;
        clock.clearTimeout(entry.timer);
        fn(value);
      };
      pending.add(entry);
      if (timeoutMs !== null) {
        entry.timer = clock.setTimeout(() => {
          const error = new AcpError('timeout', `${name} didn't answer ${method} in ${Math.round(timeoutMs / 100) / 10} s`, { method });
          settle(reject, error);
          terminate(error, { killIt: true });
        }, timeoutMs);
      }
      connection.agent.request(method, params).then((result) => settle(resolve, result), (e) => {
        if (e instanceof RequestError) {
          settle(reject, new AcpError('rpc', `${name} answered ${method} with error ${e.code}: ${rpcErrorText(e)}`, { method, code: e.code, data: e.data, rpcText: rpcErrorText(e) }));
        // The connection closed: `terminate` rejects it, once it is known why.
        } else if (!connection.signal.aborted) settle(reject, new AcpError('rpc', `${name} answered ${method} with something Crow can't read`, { method }));
      });
    });
  }

  function notify(method, params) {
    if (!terminationError) connection.agent.notify(method, params).catch(() => {});
  }

  let initializing = null;
  /** `initialize`, once. Resolves with the agent's answer, whose protocol version is Crow's. */
  function initialize({ clientInfo, clientCapabilities, timeoutMs } = {}) {
    if (!initializing) {
      initializing = request('initialize', { protocolVersion: ACP_VERSION, clientInfo, clientCapabilities }, { timeoutMs }).then((answer) => {
        const spoken = isRecord(answer) ? answer.protocolVersion : undefined;
        if (spoken === ACP_VERSION) return answer;
        const error = new AcpError('version', `${name} speaks version ${JSON.stringify(spoken) || '(none)'} of the Agent Client Protocol. Crow speaks version ${ACP_VERSION}.`, { spoken });
        terminate(error, { killIt: true });
        throw error;
      });
    }
    return initializing;
  }

  return {
    initialize, request, notify, closed,
    /** Stop the process now. What is pending fails. */
    retire(reason) { terminate(new AcpError('retired', `${name} was stopped: ${reason}`), { killIt: true }); },
    /** End the client and its process: `graceMs` to end by itself, then the signals. Resolves once it is gone. */
    close({ graceMs = ACP_CLOSE_GRACE_MS } = {}) {
      terminate(new AcpError('closed', `${name}'s client was closed`));
      if (!exited || exitStatus) return Promise.resolve(exitStatus);
      const timer = clock.setTimeout(killProcess, graceMs);
      return exited.then((status) => { clock.clearTimeout(timer); return status; });
    },
    /** Resolves once the process ended. At once for a client with no process. */
    exited: exited || Promise.resolve(null),
    onTerminated(listener) { if (terminationError) listener(terminationError); else listeners.add(listener); },
    get terminationError() { return terminationError; },
    get pendingRequests() { return pending.size; },
  };
}

/**
 * Start an agent in its own process group, under the watcher: it never
 * outlives the runner, and a signal reaches what it started too.
 *
 * @param {object} options  createAcpClient's, plus `command`, `args`, `cwd` and `env` (the whole of it).
 */
export function spawnAcpAgent({ command, args = [], cwd, env, spawnGroup = spawnProcessGroup, ...options }) {
  const stderrTail = createStderrTail();
  let resolveExited;
  const exited = new Promise((resolve) => { resolveExited = resolve; });
  const { child } = spawnGroup({ command, args, cwd, env }, {
    label: 'crow-acp',
    onStderr: (text) => stderrTail.append(text),
    onExit: (code, signal) => resolveExited({ code, signal }),
  });
  child.once('error', (error) => resolveExited({ code: null, signal: null, error }));
  const agent = createAcpClient({
    ...options, stdin: child.stdin, stdout: child.stdout, exited, stderrTail,
    kill: (signal) => { if (!killGroup(child.pid, signal)) child.kill(signal); },
  });
  return Object.assign(agent, { child });
}
