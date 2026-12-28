/*! codex-app-server.mjs adapts parts of T3 Code's Codex app-server client
 * (https://github.com/pingdotgg/t3code, packages/effect-codex-app-server at
 * 92faad2271): the framing and its limits, the stderr excerpt, server-request
 * handling and the initialize rules. @license MIT
 *
 * MIT License
 *
 * Copyright (c) 2026 T3 Tools Inc.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

// Crow's client for `codex app-server` (crow#1869, epic #1866): JSON-RPC over
// the child's stdio, one process per SDK session. The runner (T4) starts it
// with the binary and environment crowd resolved; nothing here finds Codex,
// maps its events onto the contract or answers approvals.
//
// The wire: one JSON object per line, no `jsonrpc` member. A request carries
// `id` and `method`, a notification only `method`, a response `id` and
// `result` or `error`. Both sides send requests: Codex asks the client for
// approvals and answers (server requests), which may wait on the user.
//
// The rules, most of them learned the hard way by T3 Code:
//
// - Every request has a deadline (2 min). An unanswered request's outcome is
//   unknown, so a missed deadline fails it and retires the process: pending
//   requests fail, the group is killed, and the next turn needs a new one.
// - `initialize` runs once, and every caller shares it: Codex rejects a second
//   one. It has its own 30 s deadline. The `userAgent` it returns names Codex's
//   version, and a version below CODEX_VERSION_FLOOR retires the process with
//   a message that says what to install.
// - A stdout line that isn't JSON-RPC (a wrapper's warning) costs only that
//   line. 100 in a row end the connection, as does one line over 128 MiB,
//   unless every pending request was sent with `dropOversized` (a history
//   page, crow#1874): then that line is skipped and those requests fail, and
//   the process lives on.
// - Codex ends stdout before Node reports the exit, so the client waits 250 ms
//   for the exit status, and names the exit code and the stderr's last error
//   (a Rust panic, a launcher's error) in what pending requests fail with.
// - Server requests run at most 32 at a time; past that Codex gets -32001.
//   `serverRequest/resolved` means Codex settled one itself (its turn ended):
//   the handler's signal aborts, its slot frees, and its late answer is dropped.
// - Decoding is tolerant. Nothing Codex sends is dropped for its shape: an
//   unknown method, or a value outside an enum Crow knows (turn status, item
//   type, error code), is logged once per shape and still delivered, so a new
//   failure code never keeps `turn/completed` from closing a turn.

import { stripVTControlCharacters } from 'node:util';
import { killGroup, spawnProcessGroup } from './claude-process.mjs';

/** The oldest Codex the runner drives (ADR 0042, decision 2; T1 #1867). */
export const CODEX_VERSION_FLOOR = '0.171.0';
export const REQUEST_DEADLINE_MS = 2 * 60 * 1000;
export const INITIALIZE_TIMEOUT_MS = 30 * 1000;
/** One line's bytes, without its newline. */
export const MAX_MESSAGE_BYTES = 128 * 1024 * 1024;
export const MAX_CONSECUTIVE_STRAY_LINES = 100;
export const MAX_ACTIVE_SERVER_REQUESTS = 32;
/** How long stdout's end, or a failed write, waits for the exit status. */
export const EXIT_STATUS_GRACE_MS = 250;
/** How long an exited process's stdout may stay open before the client stops waiting for it. */
export const STDOUT_DRAIN_AFTER_EXIT_MS = 1000;
/** `close()`: stdin's end, then this long for Codex to exit, then SIGTERM. */
export const CLOSE_GRACE_MS = 5000;
/** SIGTERM, then this long, then SIGKILL. */
export const KILL_GRACE_MS = 3000;
export const STDERR_TAIL_MAX_CHARS = 8192;
export const STDERR_EXCERPT_MAX_CHARS = 512;

export const RPC_ERRORS = Object.freeze({
  PARSE_ERROR: -32700,
  INVALID_REQUEST: -32600,
  METHOD_NOT_FOUND: -32601,
  INVALID_PARAMS: -32602,
  INTERNAL_ERROR: -32603,
  OVERLOADED: -32001,
});

/**
 * Client capabilities sent with `initialize`. Crow's instructions travel in
 * `turn/start`'s `additionalContext` (ADR 0042, decision 5), which Codex
 * marks experimental: its published schema leaves the field out, so the
 * vendored one is generated with `--experimental` (crow#1870).
 */
export const DEFAULT_CAPABILITIES = Object.freeze({ experimentalApi: true });

// --- Codex's protocol at the vendored tag ---------------------------------
// vendor/codex-app-server-protocol/schema.json, the schema these lists come
// from, is refreshed by scripts/refresh-codex-schemas.mjs. A test fails when a
// refresh changes any of them, so the lists move with the schema.

/** The tag the lists below were read from. */
export const PROTOCOL_TAG = 'rust-v0.171.0';

/** Every request Codex may send the client. */
export const KNOWN_SERVER_REQUESTS = Object.freeze([
  'account/chatgptAuthTokens/refresh', 'applyPatchApproval', 'attestation/generate', 'execCommandApproval',
  'item/commandExecution/requestApproval', 'item/fileChange/requestApproval', 'item/permissions/requestApproval',
  'item/tool/call', 'item/tool/requestUserInput', 'mcpServer/elicitation/request',
]);

/** Every notification Codex may send. */
export const KNOWN_SERVER_NOTIFICATIONS = Object.freeze([
  'account/gatewayOAuth/changed', 'account/login/completed', 'account/rateLimits/updated', 'account/updated',
  'app/list/updated', 'autoApprovalReview/strictReviewRequired', 'command/exec/outputDelta', 'configWarning',
  'deprecationNotice', 'error', 'externalAgentConfig/import/completed', 'externalAgentConfig/import/progress',
  'fs/changed', 'fuzzyFileSearch/sessionCompleted', 'fuzzyFileSearch/sessionUpdated', 'guardianWarning',
  'hook/completed', 'hook/started', 'item/agentMessage/delta', 'item/autoApprovalReview/completed',
  'item/autoApprovalReview/started', 'item/commandExecution/outputDelta', 'item/commandExecution/terminalInteraction',
  'item/completed', 'item/fileChange/outputDelta', 'item/fileChange/patchUpdated', 'item/mcpToolCall/progress',
  'item/plan/delta', 'item/reasoning/summaryPartAdded', 'item/reasoning/summaryTextDelta', 'item/reasoning/textDelta',
  'item/started', 'mcpServer/event/stream/notification', 'mcpServer/oauthLogin/completed',
  'mcpServer/startupStatus/updated', 'model/rerouted', 'model/safetyBuffering/updated', 'model/verification',
  'modelProvider/authRecoveryCompleted', 'modelProvider/authRecoveryStarted', 'process/exited', 'process/outputDelta',
  'project/changed', 'remoteControl/status/changed', 'serverRequest/resolved', 'skills/changed', 'thread/archived',
  'thread/attachment/updated', 'thread/closed', 'thread/compacted', 'thread/deleted', 'thread/environment/connected',
  'thread/environment/disconnected', 'thread/goal/cleared', 'thread/goal/updated', 'thread/name/updated',
  'thread/prediction/updated', 'thread/project/updated', 'thread/queue/changed', 'thread/readState/changed',
  'thread/realtime/closed', 'thread/realtime/error', 'thread/realtime/item/completed', 'thread/realtime/item/started',
  'thread/realtime/item/transcript/delta', 'thread/realtime/itemAdded', 'thread/realtime/outputAudio/delta',
  'thread/realtime/sdp', 'thread/realtime/started', 'thread/realtime/transcript/delta',
  'thread/realtime/transcript/done', 'thread/reverted', 'thread/search/partial', 'thread/section/changed',
  'thread/settings/updated', 'thread/started',
  'thread/status/changed', 'thread/tokenUsage/updated', 'thread/unarchived', 'turn/completed', 'turn/diff/updated',
  'turn/moderationMetadata', 'turn/plan/updated', 'turn/started', 'warning', 'windows/worldWritableWarning',
  'windowsSandbox/setupCompleted',
]);

/**
 * Enums that grow, by the definition they come from. A value outside one is
 * passed on and logged once: a closed enum would drop a failed `turn/completed`
 * and leave the turn running (T3 Code's generate.ts).
 */
export const KNOWN_ENUMS = Object.freeze({
  TurnStatus: Object.freeze(['completed', 'interrupted', 'failed', 'inProgress']),
  ThreadStatus: Object.freeze(['notLoaded', 'idle', 'systemError', 'active']),
  ThreadItem: Object.freeze([
    'userMessage', 'hookPrompt', 'agentMessage', 'functionCallOutput', 'plan', 'reasoning', 'commandExecution',
    'fileChange', 'mcpToolCall', 'dynamicToolCall', 'collabAgentToolCall', 'subAgentActivity', 'webSearch',
    'imageView', 'sleep', 'imageGeneration', 'enteredReviewMode', 'exitedReviewMode', 'contextCompaction',
  ]),
  // A string, or an object whose one key names the failure.
  CodexErrorInfo: Object.freeze([
    'contextWindowExceeded', 'sessionBudgetExceeded', 'usageLimitExceeded', 'rateLimitExceeded', 'flexUnavailable',
    'serverOverloaded', 'modelNotFound', 'policyCapacityUnavailable', 'cyberPolicy', 'bioPolicy',
    'misalignmentPolicyViolation', 'tooManyDenials', 'internalServerError', 'unauthorized', 'badRequest',
    'threadRollbackFailed', 'sandboxError', 'other', 'inferenceHookDenied', 'httpConnectionFailed',
    'responseStreamConnectionFailed', 'responseStreamDisconnected', 'responseTooManyFailedAttempts',
    'activeTurnNotSteerable',
  ]),
});

/**
 * What the runner reads from the notifications that drive a turn: fields it
 * needs (a missing one is logged), and enum-valued fields (`path` → the
 * KNOWN_ENUMS entry; `.type` paths read a tagged union's tag).
 */
export const NOTIFICATION_SHAPES = Object.freeze({
  'turn/started': { required: ['threadId', 'turn.id', 'turn.status'], enums: { 'turn.status': 'TurnStatus' } },
  'turn/completed': {
    required: ['threadId', 'turn.id', 'turn.status'],
    enums: { 'turn.status': 'TurnStatus', 'turn.error.codexErrorInfo': 'CodexErrorInfo' },
  },
  'item/started': { required: ['threadId', 'turnId', 'item.id', 'item.type'], enums: { 'item.type': 'ThreadItem' } },
  'item/completed': { required: ['threadId', 'turnId', 'item.id', 'item.type'], enums: { 'item.type': 'ThreadItem' } },
  'thread/status/changed': { required: ['threadId', 'status.type'], enums: { 'status.type': 'ThreadStatus' } },
  error: {
    required: ['threadId', 'turnId', 'error.message'],
    enums: { 'error.codexErrorInfo': 'CodexErrorInfo' },
  },
  'serverRequest/resolved': { required: ['threadId', 'requestId'], enums: {} },
});

const KNOWN_REQUEST_SET = new Set(KNOWN_SERVER_REQUESTS);
const KNOWN_NOTIFICATION_SET = new Set(KNOWN_SERVER_NOTIFICATIONS);
const ENUM_SETS = Object.fromEntries(Object.entries(KNOWN_ENUMS).map(([k, v]) => [k, new Set(v)]));

// --- Errors ------------------------------------------------------------------

/**
 * Every failure the client reports. `kind` says which:
 *
 * - `rpc`: Codex answered with a JSON-RPC error (`code`, `data`). The process lives on.
 * - `timeout`: no answer within the deadline (`method`, `timeoutMs`). Retires the process.
 * - `exited`: the process exited (`exitCode`, `signal`, `stderr`, its excerpt).
 * - `transport`: stdout or stdin failed: a write's EPIPE, a line over the cap,
 *   only stray lines, stdout closed with no exit status (`cause`, `stderr`).
 * - `version`: Codex is older than the floor (`version`, `floor`). Retires the process.
 * - `retired`: the process was retired, by a timeout, a refused version or
 *   `retire()` (`cause`): what other pending requests and later calls fail with.
 * - `closed`: `close()` ended the client.
 * - `resolved`: Codex settled a server request itself (`serverRequest/resolved`)
 *   while its handler waited: the reason the handler's signal aborts with
 *   (`method`, `requestId`). Nothing failed; the answer is no longer wanted.
 * - `not_initialized`: a request before `initialize()`.
 * - `encode`: the params can't be sent as JSON.
 */
export class CodexAppServerError extends Error {
  constructor(kind, message, fields = {}) {
    super(message);
    this.name = 'CodexAppServerError';
    this.kind = kind;
    for (const [key, value] of Object.entries(fields)) if (value !== undefined) this[key] = value;
  }
}

/** Throw one from a server-request handler to answer with that JSON-RPC error. */
export class CodexRpcError extends Error {
  constructor(code, message, data) {
    super(message);
    this.name = 'CodexRpcError';
    this.code = code;
    if (data !== undefined) this.data = data;
  }
}

// --- Versions ----------------------------------------------------------------

const SEMVER = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/;

/**
 * Codex's version from `initialize`'s `userAgent`, which reads
 * `<client name>/<codex version> (<os>; <arch>) <terminal> (<client name>; <client version>)`.
 * Null when it names none.
 */
export function parseCodexVersion(userAgent) {
  if (typeof userAgent !== 'string') return null;
  const m = /\/(\S+)/.exec(userAgent);
  return m && SEMVER.test(m[1]) ? m[1] : null;
}

/** Semver order: <0, 0, >0. A prerelease sorts before its release. */
export function compareVersions(a, b) {
  const pa = SEMVER.exec(a);
  const pb = SEMVER.exec(b);
  if (!pa || !pb) throw new Error(`not a version: ${pa ? b : a}`);
  for (let i = 1; i <= 3; i += 1) {
    const d = Number(pa[i]) - Number(pb[i]);
    if (d) return d;
  }
  if (!pa[4] || !pb[4]) return pa[4] ? -1 : pb[4] ? 1 : 0;
  const xa = pa[4].split('.');
  const xb = pb[4].split('.');
  for (let i = 0; i < Math.max(xa.length, xb.length); i += 1) {
    if (xa[i] === undefined) return -1;
    if (xb[i] === undefined) return 1;
    const na = /^\d+$/.test(xa[i]);
    const nb = /^\d+$/.test(xb[i]);
    if (na && nb) {
      const d = Number(xa[i]) - Number(xb[i]);
      if (d) return d;
    } else if (na !== nb) {
      return na ? -1 : 1;
    } else if (xa[i] !== xb[i]) {
      return xa[i] < xb[i] ? -1 : 1;
    }
  }
  return 0;
}

/** `ok`, `below_floor`, or `unknown` (no version to rate). */
export function rateCodexVersion(version, floor = CODEX_VERSION_FLOOR) {
  if (!version) return 'unknown';
  return compareVersions(version, floor) < 0 ? 'below_floor' : 'ok';
}

// --- Stderr --------------------------------------------------------------

// `Error: …`, `TypeError: …`, `Error [ERR_MODULE_NOT_FOUND]: …`, `error: …`, `ERROR: …`, `fatal: …`
const ERROR_LINE = /^(?:[a-z]*error|fatal)(?: ?\[[^\]]+\])?:\s*\S/i;
const EXIT_SUMMARY = /\b(?:exit status|exit code|exited with code)\s+\d+\.?$/i;
// Rust panics and aborts end with `note: run with `RUST_BACKTRACE=1` …` after the cause.
const TRAILING_NOTE = /^note:\s/i;

/** The last 8 KB of stderr. */
export function createStderrTail(max = STDERR_TAIL_MAX_CHARS) {
  let tail = '';
  return {
    append(chunk) {
      const next = tail + String(chunk);
      tail = next.length <= max ? next : next.slice(-max).replace(/^[\uDC00-\uDFFF]/, '');
    },
    read: () => tail,
  };
}

/**
 * The line of a stderr tail that says what went wrong: the last error line, a
 * Rust panic's message with its location, or the last line, at most 512 chars.
 */
export function stderrExcerpt(tail) {
  const lines = stripVTControlCharacters(String(tail || ''))
    .split(/\r?\n/)
    .map((line) => line.trim().replace(/\s+/g, ' '))
    .filter((line) => line.length > 0);
  const errorIndex = lines.findLastIndex((line) => ERROR_LINE.test(line));
  const causeIndex = lines.findLastIndex((line) => !TRAILING_NOTE.test(line));
  const endsWithNote = causeIndex !== -1 && causeIndex < lines.length - 1;
  const lineIndex = errorIndex === -1 || EXIT_SUMMARY.test(lines.at(-1) || '')
    ? (endsWithNote ? causeIndex : lines.length - 1)
    : errorIndex;
  const line = lines[lineIndex];
  if (line === undefined) return undefined;
  // A wrapper can print the failure before its generic exit summary, and a Rust
  // panic prints its location on the line before its message.
  const context = EXIT_SUMMARY.test(line) ? 2 : (lineIndex === causeIndex && endsWithNote ? 1 : 0);
  const excerpt = lines.slice(Math.max(0, lineIndex - context), lineIndex + 1).join(' | ');
  if (excerpt.length <= STDERR_EXCERPT_MAX_CHARS) return excerpt;
  return excerpt !== line
    ? `…${excerpt.slice(-(STDERR_EXCERPT_MAX_CHARS - 1)).replace(/^[\uDC00-\uDFFF]/, '')}`
    : `${excerpt.slice(0, STDERR_EXCERPT_MAX_CHARS - 1).replace(/[\uD800-\uDBFF]$/, '')}…`;
}

// --- Shapes ------------------------------------------------------------------

function readPath(value, path) {
  let node = value;
  for (const part of path.split('.')) {
    if (node == null || typeof node !== 'object') return undefined;
    node = node[part];
  }
  return node;
}

/**
 * What a notification's params hold that Crow doesn't know: missing fields the
 * runner reads, and enum values outside KNOWN_ENUMS. Never a reason to drop it.
 * @returns {{kind: 'missing'|'enum', path: string, value?: string, enum?: string}[]}
 */
export function notificationFindings(method, params) {
  const shape = NOTIFICATION_SHAPES[method];
  if (!shape) return [];
  const findings = [];
  for (const path of shape.required) {
    if (readPath(params, path) === undefined) findings.push({ kind: 'missing', path });
  }
  for (const [path, enumName] of Object.entries(shape.enums)) {
    let value = readPath(params, path);
    if (value == null) continue;
    // CodexErrorInfo's object form names its failure by its one key.
    if (typeof value === 'object' && !Array.isArray(value)) value = Object.keys(value)[0];
    if (typeof value !== 'string') {
      findings.push({ kind: 'enum', path, value: JSON.stringify(value), enum: enumName });
    } else if (!ENUM_SETS[enumName].has(value)) {
      findings.push({ kind: 'enum', path, value, enum: enumName });
    }
  }
  return findings;
}

// --- The client ----------------------------------------------------------------

const realClock = {
  setTimeout: (fn, ms) => {
    const t = setTimeout(fn, ms);
    if (t && typeof t.unref === 'function') t.unref();
    return t;
  },
  clearTimeout: (t) => clearTimeout(t),
};

const isObject = (value) => value !== null && typeof value === 'object' && !Array.isArray(value);
const isId = (value) => typeof value === 'string' || (typeof value === 'number' && Number.isFinite(value));
const idKey = (id) => `${typeof id}:${id}`;
const excerptOf = (line) => {
  const flat = stripVTControlCharacters(line).replace(/\s+/g, ' ').trim();
  return flat.length > 200 ? `${flat.slice(0, 199)}…` : flat;
};

/**
 * A client over one `codex app-server`'s stdio. `spawnCodexAppServer` builds
 * one from a process; tests build one from streams.
 *
 * @param {object} options
 * @param {import('node:stream').Writable} options.stdin   The process's stdin.
 * @param {import('node:stream').Readable} options.stdout  Its stdout.
 * @param {Promise<{code: number|null, signal: string|null}>} [options.exited]
 *   Settles when the process exits.
 * @param {(signal: string) => void} [options.kill]  Signals the process (its group).
 * @param {{read(): string}} [options.stderrTail]  The tail of its stderr (`createStderrTail`).
 * @param {number|null} [options.pid]
 * @param {{setTimeout: Function, clearTimeout: Function}} [options.clock]
 * @param {(level: 'debug'|'info'|'warn', message: string, fields?: object) => void} [options.log]
 * @param {(direction: 'outbound'|'inbound', frame: object) => void} [options.tap]
 *   Sees every frame sent and every JSON-RPC frame read (the recorder's hook).
 * @param {number} [options.requestTimeoutMs]     Default deadline per request.
 * @param {number} [options.initializeTimeoutMs]
 * @param {number} [options.maxMessageBytes]
 * @param {number} [options.maxActiveServerRequests]
 * @param {string} [options.versionFloor]
 */
export function createCodexAppServerClient(options) {
  const {
    stdin, stdout, exited = null, kill = null, stderrTail = createStderrTail(), pid = null,
    clock = realClock, log = () => {}, tap = null,
    requestTimeoutMs = REQUEST_DEADLINE_MS,
    initializeTimeoutMs = INITIALIZE_TIMEOUT_MS,
    maxMessageBytes = MAX_MESSAGE_BYTES,
    maxActiveServerRequests = MAX_ACTIVE_SERVER_REQUESTS,
    versionFloor = CODEX_VERSION_FLOOR,
  } = options;
  if (!stdin || !stdout) throw new TypeError('createCodexAppServerClient needs stdin and stdout');

  let nextId = 1;
  const pending = new Map(); // idKey → {id, method, resolve, reject, timer, dropOversized}
  const active = new Map(); // idKey → {id, method, controller}
  const notificationHandlers = new Map(); // method | '*' → Set<handler>
  const requestHandlers = new Map(); // method | '*' → handler
  const warned = new Set();
  const terminationListeners = new Set();

  let terminationError = null;
  let resolveClosed;
  const closed = new Promise((resolve) => { resolveClosed = resolve; });
  let ending = false; // stdout ended or a write failed: waiting for the exit status
  let stdoutEnded = false;
  let exitStatus = null;
  let killTimer = null;
  let drainTimer = null;

  let pieces = [];
  let pieceBytes = 0;
  let strayRun = 0;

  let initPromise = null;
  let initialized = false;
  let initializeResult = null;
  let codexVersion = null;

  const warnOnce = (key, message, fields) => {
    if (warned.has(key)) return;
    warned.add(key);
    try { log('warn', message, fields); } catch (_) { /* a logger never stops the stream */ }
  };
  const debug = (message, fields) => {
    try { log('debug', message, fields); } catch (_) { /* ignore */ }
  };

  function stderrExcerptNow() {
    return stderrExcerpt(stderrTail.read());
  }

  function exitedError(status) {
    const stderr = stderrExcerptNow();
    const how = status.error ? `failed to start (${status.error.message})`
      : status.signal ? `was killed by ${status.signal}` : `exited with code ${status.code}`;
    return new CodexAppServerError('exited', `Codex app-server ${how}${stderr ? `: ${stderr}` : ''}`, {
      exitCode: status.code, signal: status.signal || null, stderr, pid: pid ?? undefined,
    });
  }

  function transportError(message, cause) {
    const stderr = stderrExcerptNow();
    return new CodexAppServerError('transport', `${message}${stderr ? ` (stderr: ${stderr})` : ''}`, {
      cause, stderr, pid: pid ?? undefined,
    });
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

  /** End the client once. Pending requests fail; handlers' signals abort. */
  function terminate(error, { killIt = false } = {}) {
    if (terminationError) {
      if (killIt) killProcess();
      return;
    }
    terminationError = error;
    if (drainTimer) { clock.clearTimeout(drainTimer); drainTimer = null; }
    // A timed-out or refused request names its own method; the others were retired with it.
    const forPending = error.kind === 'timeout' || error.kind === 'version'
      ? new CodexAppServerError('retired', `Codex app-server was retired: ${error.message}`, { cause: error })
      : error;
    for (const entry of pending.values()) {
      if (entry.timer) clock.clearTimeout(entry.timer);
      entry.reject(forPending);
    }
    pending.clear();
    for (const entry of active.values()) entry.controller.abort(forPending);
    active.clear();
    if (killIt) {
      try { stdin.end(); } catch (_) { /* ignore */ }
      killProcess();
    }
    resolveClosed(error);
    for (const listener of terminationListeners) {
      try { listener(error); } catch (_) { /* a listener never stops the others */ }
    }
  }

  /** stdout ended, or a write failed: wait briefly for the exit status, which says more. */
  function endAfterExitStatus(fallback) {
    if (terminationError || ending) return;
    ending = true;
    if (exitStatus) {
      terminate(exitedError(exitStatus));
      return;
    }
    if (!exited) {
      terminate(fallback, { killIt: true });
      return;
    }
    let done = false;
    const timer = clock.setTimeout(() => {
      if (done) return;
      done = true;
      terminate(fallback, { killIt: true });
    }, EXIT_STATUS_GRACE_MS);
    exited.then((status) => {
      if (done) return;
      done = true;
      clock.clearTimeout(timer);
      terminate(exitedError(status));
    }, () => {});
  }

  if (exited) {
    exited.then((status) => {
      exitStatus = status || { code: null, signal: null };
      if (killTimer) { clock.clearTimeout(killTimer); killTimer = null; }
      if (terminationError || ending) return;
      // Lines still buffered in stdout come first; a pipe a grandchild holds open doesn't wait forever.
      if (stdoutEnded) endAfterExitStatus(exitedError(exitStatus));
      else drainTimer = clock.setTimeout(() => terminate(exitedError(exitStatus)), STDOUT_DRAIN_AFTER_EXIT_MS);
    }, () => {});
  }

  // --- Writing ---

  function send(frame) {
    if (terminationError) return false;
    let line;
    try {
      line = JSON.stringify(frame);
    } catch (error) {
      // Only a handler's result can get here (requests are checked before they're sent):
      // Codex still needs an answer.
      warnOnce(`encode:${frame.id}`, `Can't encode Crow's answer to a Codex request: ${error.message}`, { id: frame.id });
      if (!('result' in frame)) return false;
      return send({ id: frame.id, error: { code: RPC_ERRORS.INTERNAL_ERROR, message: 'Crow could not encode its answer' } });
    }
    if (tap) {
      try { tap('outbound', frame); } catch (_) { /* ignore */ }
    }
    try {
      stdin.write(`${line}\n`);
    } catch (error) {
      endAfterExitStatus(transportError(`Codex app-server's stdin failed: ${error.message}`, error));
      return false;
    }
    return true;
  }

  stdin.on('error', (error) => {
    // Writing to a process that exited fails with EPIPE: report the exit, if it comes.
    endAfterExitStatus(transportError(`Codex app-server's stdin failed: ${error.code || error.message}`, error));
  });

  // --- Reading ---

  function stray(line, reason) {
    strayRun += 1;
    if (strayRun > MAX_CONSECUTIVE_STRAY_LINES) {
      terminate(transportError(
        `Codex app-server wrote ${strayRun} lines in a row that are not JSON-RPC; the last: ${excerptOf(line)}`,
      ), { killIt: true });
      return;
    }
    try { log('warn', `Skipped a Codex app-server stdout line that is ${reason}`, { line: excerptOf(line) }); } catch (_) { /* ignore */ }
  }

  function handleLine(line) {
    if (line.trim().length === 0) return;
    let message;
    try {
      message = JSON.parse(line);
    } catch (_) {
      stray(line, 'not JSON');
      return;
    }
    if (!isObject(message)) {
      stray(line, 'not a JSON-RPC message');
      return;
    }
    const hasMethod = typeof message.method === 'string';
    if (hasMethod && !('id' in message)) {
      strayRun = 0;
      if (tap) try { tap('inbound', message); } catch (_) { /* ignore */ }
      handleNotification(message);
    } else if (hasMethod && isId(message.id)) {
      strayRun = 0;
      if (tap) try { tap('inbound', message); } catch (_) { /* ignore */ }
      handleServerRequest(message);
    } else if (!hasMethod && isId(message.id) && ('result' in message || 'error' in message)) {
      strayRun = 0;
      if (tap) try { tap('inbound', message); } catch (_) { /* ignore */ }
      handleResponse(message);
    } else {
      stray(line, 'not a JSON-RPC message');
    }
  }

  /**
   * A line over the cap while every pending request was sent with
   * `dropOversized` (and one is): they fail with `error`, and the caller
   * skips the line. True when it did; otherwise the process ends, since the
   * line could be the answer to a request that would never hear.
   */
  function dropOversized(error) {
    const entries = [...pending.values()];
    if (!entries.length || !entries.every((entry) => entry.dropOversized)) return false;
    for (const entry of entries) {
      pending.delete(idKey(entry.id));
      if (entry.timer) clock.clearTimeout(entry.timer);
      entry.reject(error);
    }
    try {
      log('warn', `${error.message}; skipped it, and failed ${entries.map((e) => e.method).join(', ')}`);
    } catch (_) { /* a logger never stops the stream */ }
    return true;
  }

  let skippingLine = false;
  stdout.on('data', (chunk) => {
    if (terminationError) return; // drained, so a live child never blocks on a full pipe
    const bytes = typeof chunk === 'string' ? Buffer.from(chunk, 'utf8') : chunk;
    let start = 0;
    while (start < bytes.length && !terminationError) {
      const newline = bytes.indexOf(0x0a, start);
      const end = newline === -1 ? bytes.length : newline;
      if (skippingLine) {
        if (newline === -1) break;
        skippingLine = false;
        start = newline + 1;
        continue;
      }
      pieceBytes += end - start;
      if (pieceBytes > maxMessageBytes) {
        pieces = [];
        pieceBytes = 0;
        const error = transportError(`A Codex app-server message exceeded ${maxMessageBytes} bytes`);
        if (dropOversized(error)) {
          skippingLine = true;
          continue;
        }
        terminate(error, { killIt: true });
        return;
      }
      if (end > start) pieces.push(bytes.subarray(start, end));
      if (newline === -1) break;
      const line = Buffer.concat(pieces).toString('utf8').replace(/\r$/, '');
      pieces = [];
      pieceBytes = 0;
      handleLine(line);
      start = newline + 1;
    }
  });
  stdout.on('end', () => {
    stdoutEnded = true;
    if (!terminationError && pieces.length) {
      const line = Buffer.concat(pieces).toString('utf8');
      pieces = [];
      pieceBytes = 0;
      handleLine(line);
    }
    endAfterExitStatus(transportError('Codex app-server closed its stdout'));
  });
  stdout.on('error', (error) => {
    endAfterExitStatus(transportError(`Codex app-server's stdout failed: ${error.message}`, error));
  });

  // --- Responses ---

  function handleResponse(message) {
    const key = idKey(message.id);
    const entry = pending.get(key);
    if (!entry) {
      debug('Dropped a Codex app-server response to no pending request', { id: message.id });
      return;
    }
    pending.delete(key);
    if (entry.timer) clock.clearTimeout(entry.timer);
    if ('error' in message && message.error != null) {
      const err = isObject(message.error) ? message.error : { message: String(message.error) };
      const code = typeof err.code === 'number' ? err.code : null;
      const text = typeof err.message === 'string' ? err.message : 'no message';
      entry.reject(new CodexAppServerError('rpc', `Codex app-server answered ${entry.method} with error ${code}: ${text}`, {
        method: entry.method, requestId: entry.id, code, data: err.data, rpcMessage: text,
      }));
      return;
    }
    entry.resolve(message.result);
  }

  // --- Notifications ---

  function handleNotification(message) {
    const { method } = message;
    const params = message.params;
    if (method === 'serverRequest/resolved' && isObject(params) && isId(params.requestId)) {
      releaseResolved(params.requestId);
    }
    if (!KNOWN_NOTIFICATION_SET.has(method)) {
      warnOnce(`notification:${method}`, `Codex app-server sent a notification Codex ${PROTOCOL_TAG.replace(/^rust-v/, '')} doesn't list: ${method}`, { method });
    }
    for (const finding of notificationFindings(method, params)) {
      if (finding.kind === 'missing') {
        warnOnce(`missing:${method}:${finding.path}`, `Codex app-server sent ${method} without ${finding.path}`, { method, path: finding.path });
      } else {
        warnOnce(`enum:${method}:${finding.path}:${finding.value}`,
          `Codex app-server sent ${method} with ${finding.path} ${JSON.stringify(finding.value)}, which isn't a ${finding.enum} Crow knows; passing it on`,
          { method, path: finding.path, value: finding.value });
      }
    }
    const handlers = [
      ...(notificationHandlers.get(method) || []),
      ...(notificationHandlers.get('*') || []),
    ];
    for (const handler of handlers) {
      const failed = (error) => warnOnce(`handler:${method}:${error && error.message}`,
        `A Codex ${method} notification handler failed: ${error && error.message}`, { method });
      try {
        const result = handler(params, message);
        if (result && typeof result.then === 'function') result.then(undefined, failed);
      } catch (error) {
        failed(error);
      }
    }
  }

  // --- Server requests ---

  function respond(id, payload) {
    send({ id, ...payload });
  }

  function rpcErrorOf(error, method) {
    if (error && Number.isInteger(error.code)) {
      return { code: error.code, message: String(error.message || 'error'), ...(error.data !== undefined ? { data: error.data } : {}) };
    }
    warnOnce(`request-handler:${method}:${error && error.message}`,
      `A Codex ${method} request handler failed: ${error && error.message}`, { method });
    return { code: RPC_ERRORS.INTERNAL_ERROR, message: `Crow failed to handle ${method}` };
  }

  function handleServerRequest(message) {
    const { id, method, params } = message;
    const key = idKey(id);
    if (!KNOWN_REQUEST_SET.has(method)) {
      warnOnce(`request:${method}`, `Codex app-server sent a request Codex ${PROTOCOL_TAG.replace(/^rust-v/, '')} doesn't list: ${method}`, { method });
    }
    const handler = requestHandlers.get(method) || requestHandlers.get('*');
    if (!handler) {
      warnOnce(`unhandled:${method}`, `Codex app-server asked for ${method}, which Crow doesn't handle`, { method });
      respond(id, { error: { code: RPC_ERRORS.METHOD_NOT_FOUND, message: `Crow does not handle ${method}` } });
      return;
    }
    if (active.has(key)) {
      respond(id, { error: { code: RPC_ERRORS.INVALID_REQUEST, message: `Request id ${JSON.stringify(id)} is already active` } });
      return;
    }
    if (active.size >= maxActiveServerRequests) {
      respond(id, { error: { code: RPC_ERRORS.OVERLOADED, message: 'Too many Codex requests are already active.' } });
      return;
    }
    const entry = { id, method, controller: new AbortController() };
    active.set(key, entry);
    // Built only when it will be sent: a handler that gave up on its aborted signal failed nothing.
    const finish = (payload) => {
      if (active.get(key) !== entry) return; // resolved by Codex, or the client ended
      active.delete(key);
      respond(id, payload());
    };
    Promise.resolve()
      .then(() => handler(params, { id, method, signal: entry.controller.signal }))
      .then(
        (result) => finish(() => ({ result: result === undefined ? null : result })),
        (error) => finish(() => ({ error: rpcErrorOf(error, method) })),
      );
  }

  // Codex settles a request itself when its turn ends; a handler still waiting would hold its slot.
  function releaseResolved(requestId) {
    const key = idKey(requestId);
    const entry = active.get(key);
    if (!entry) return;
    active.delete(key);
    entry.controller.abort(new CodexAppServerError('resolved', `Codex resolved ${entry.method} itself`, {
      method: entry.method, requestId,
    }));
    debug('Codex resolved a server request itself', { method: entry.method, id: requestId });
  }

  // --- Requests ---

  function sendRequest(method, params, timeoutMs, dropOversized_ = false) {
    if (terminationError) {
      return Promise.reject(terminationError.kind === 'retired' || terminationError.kind === 'closed'
        ? terminationError
        : new CodexAppServerError('retired', `Codex app-server is gone: ${terminationError.message}`, { cause: terminationError }));
    }
    const id = nextId;
    nextId += 1;
    const frame = params === undefined ? { id, method } : { id, method, params };
    try {
      JSON.stringify(frame);
    } catch (error) {
      return Promise.reject(new CodexAppServerError('encode', `Can't send ${method}: ${error.message}`, { method, cause: error }));
    }
    return new Promise((resolve, reject) => {
      const entry = { id, method, resolve, reject, timer: null, dropOversized: dropOversized_ };
      pending.set(idKey(id), entry);
      if (Number.isFinite(timeoutMs) && timeoutMs > 0) {
        entry.timer = clock.setTimeout(() => {
          if (pending.get(idKey(id)) !== entry) return;
          pending.delete(idKey(id));
          const seconds = timeoutMs >= 1000 ? `${Math.round(timeoutMs / 1000)} s` : `${timeoutMs} ms`;
          const error = new CodexAppServerError('timeout',
            `Codex app-server did not answer ${method} within ${seconds}; retiring it, since an unanswered request's outcome is unknown`,
            { method, requestId: id, timeoutMs });
          reject(error);
          terminate(error, { killIt: true });
        }, timeoutMs);
      }
      send(frame);
    });
  }

  /**
   * Send a request and wait for its result. Waits for an `initialize` in
   * flight; fails with `not_initialized` when none was started.
   * @param {string} method
   * @param {object} [params]
   * @param {{timeoutMs?: number|null, dropOversized?: boolean}} [opts]
   *   `timeoutMs` null: no deadline. `dropOversized`: an answer over the cap
   *   fails this request instead of ending the process, when every pending
   *   request was sent so (see dropOversized above).
   */
  function request(method, params, opts = {}) {
    const timeoutMs = opts.timeoutMs === undefined ? requestTimeoutMs : opts.timeoutMs;
    const drop = opts.dropOversized === true;
    if (method === 'initialize') return Promise.reject(new TypeError('use client.initialize()'));
    if (initialized || terminationError) return sendRequest(method, params, timeoutMs, drop);
    if (!initPromise) {
      return Promise.reject(new CodexAppServerError('not_initialized', `Can't send ${method} before initialize`, { method }));
    }
    // A failed initialize retired the process: the request fails as retired.
    const send_ = () => sendRequest(method, params, timeoutMs, drop);
    return initPromise.then(send_, send_);
  }

  /** Send a notification. False when the client has ended. */
  function notify(method, params) {
    return send(params === undefined ? { method } : { method, params });
  }

  /**
   * `initialize`, then `initialized`, once. Every call returns the same
   * promise. Resolves with Codex's answer plus `codexVersion`.
   * @param {{clientInfo?: {name: string, title?: string, version: string}, capabilities?: object}} [params]
   */
  function initialize(params = {}) {
    if (initPromise) return initPromise;
    const clientInfo = params.clientInfo || { name: 'crow', title: 'Crow', version: '0.0.0' };
    const capabilities = params.capabilities === undefined ? DEFAULT_CAPABILITIES : params.capabilities;
    initPromise = (async () => {
      let result;
      try {
        result = await sendRequest('initialize', { clientInfo, capabilities }, initializeTimeoutMs);
      } catch (error) {
        // A process that can't initialize is no use: retire it, so the next turn starts a fresh one.
        if (!terminationError) terminate(new CodexAppServerError('retired', `Codex app-server failed to initialize: ${error.message}`, { cause: error }), { killIt: true });
        throw error;
      }
      const userAgent = isObject(result) ? result.userAgent : undefined;
      codexVersion = parseCodexVersion(userAgent);
      const rating = rateCodexVersion(codexVersion, versionFloor);
      if (rating === 'below_floor') {
        const error = new CodexAppServerError('version',
          `Codex ${codexVersion} is older than ${versionFloor}, the oldest version Crow runs on the SDK runtime. Update Codex to ${versionFloor} or newer.`,
          { version: codexVersion, floor: versionFloor, userAgent });
        terminate(error, { killIt: true });
        throw error;
      }
      if (rating === 'unknown') {
        warnOnce('version-unknown', `Codex app-server's userAgent names no version to check against ${versionFloor}; continuing`, { userAgent });
      }
      if (!send({ method: 'initialized' })) throw terminationError;
      initialized = true;
      initializeResult = result;
      return { ...result, codexVersion };
    })();
    // Callers that never await it must not crash the process with an unhandled rejection.
    initPromise.catch(() => {});
    return initPromise;
  }

  /**
   * Handle notifications of one method, or every one with '*'. Handlers run in
   * arrival order and aren't awaited; one that throws is logged once per error.
   * @returns {() => void} Removes the handler.
   */
  function onNotification(method, handler) {
    if (!notificationHandlers.has(method)) notificationHandlers.set(method, new Set());
    notificationHandlers.get(method).add(handler);
    return () => notificationHandlers.get(method).delete(handler);
  }

  /**
   * Answer one server-request method, or every unhandled one with '*'.
   * `handler(params, {id, method, signal})` returns (or resolves to) the
   * result; throw a CodexRpcError to answer with an error. `signal` aborts when
   * Codex resolves the request itself (`reason.kind` is `resolved`) or the
   * client ends (`reason` is what ended it). A handler that sends
   * something (a `turn/interrupt`) should listen to `signal` first: over
   * in-process streams the resolution can arrive inside that send.
   */
  function handleRequest(method, handler) {
    requestHandlers.set(method, handler);
  }

  /** Fail everything and kill the process now. */
  function retire(reason = 'retired') {
    terminate(new CodexAppServerError('retired', `Codex app-server retired: ${reason}`), { killIt: true });
    return closed;
  }

  /**
   * End the client and let Codex exit on stdin's end; SIGTERM after
   * `graceMs`, SIGKILL after KILL_GRACE_MS more. Resolves once it exited (at
   * once without an `exited` promise).
   */
  function close({ graceMs = CLOSE_GRACE_MS } = {}) {
    terminate(new CodexAppServerError('closed', 'Codex app-server client closed'));
    try { stdin.end(); } catch (_) { /* ignore */ }
    if (!exited || exitStatus) return Promise.resolve(exitStatus);
    const timer = clock.setTimeout(killProcess, graceMs);
    return exited.then((status) => {
      clock.clearTimeout(timer);
      return status;
    }, () => null);
  }

  return {
    pid,
    initialize,
    request,
    notify,
    onNotification,
    handleRequest,
    retire,
    close,
    /** Resolves (never rejects) with the error that ended the client. */
    closed,
    /**
     * Resolves (never rejects) once the process exited, with its status:
     * `retire()` doesn't wait for that. At once for a client with no process.
     */
    exited: exited ? exited.then((status) => status || { code: null, signal: null }, () => null) : Promise.resolve(null),
    /** Calls `listener(error)` once the client ends. */
    onTerminated(listener) {
      if (terminationError) {
        try { listener(terminationError); } catch (_) { /* ignore */ }
      } else {
        terminationListeners.add(listener);
      }
      return () => terminationListeners.delete(listener);
    },
    get terminationError() { return terminationError; },
    get initialized() { return initialized; },
    get initializeResult() { return initializeResult; },
    get codexVersion() { return codexVersion; },
    get pendingRequests() { return pending.size; },
    get activeServerRequests() { return active.size; },
  };
}

/**
 * Start `codex app-server` in its own process group under the watcher
 * (claude-process.mjs): it never outlives the runner, and a kill takes what it
 * started with it.
 *
 * @param {object} options  createCodexAppServerClient's, plus:
 * @param {string} options.codexPath  The binary crowd resolved.
 * @param {string[]} [options.args]   Default `['app-server']`.
 * @param {string} [options.cwd]
 * @param {object} [options.env]      The environment crowd built (the whole of it).
 * @param {Function} [options.spawnGroup]  spawnProcessGroup, injected in tests.
 * @returns The client, plus `child` and `marker` (for createDescendantTracker).
 */
export function spawnCodexAppServer(options) {
  const { codexPath, args = ['app-server'], cwd, env = process.env, spawnGroup = spawnProcessGroup, ...clientOptions } = options;
  if (!codexPath) throw new TypeError('spawnCodexAppServer needs codexPath');
  const stderrTail = createStderrTail();
  let resolveExited;
  const exited = new Promise((resolve) => { resolveExited = resolve; });
  const { child, marker } = spawnGroup({ command: codexPath, args, cwd, env }, {
    label: 'crow-codex',
    onStderr: (text) => stderrTail.append(text),
    onExit: (code, signal) => resolveExited({ code, signal }),
  });
  // A spawn that fails (ENOENT for the shell) never exits; report it as one.
  child.once('error', (error) => resolveExited({ code: null, signal: null, error }));
  const client = createCodexAppServerClient({
    ...clientOptions,
    stdin: child.stdin,
    stdout: child.stdout,
    exited,
    stderrTail,
    pid: child.pid ?? null,
    kill: (signal) => { if (!killGroup(child.pid, signal)) child.kill(signal); },
  });
  return Object.assign(client, { child, marker });
}
