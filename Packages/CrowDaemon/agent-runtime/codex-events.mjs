// The Codex translator (crow#1870, epic #1866): `codex app-server`
// notifications to Crow's runtime event contract (ADR 0035), the second
// producer ADR 0035 anticipated. It shares the contract, the caps and the
// envelope with Claude's translator (runtime-events.mjs) and nothing else:
// Codex's protocol is threads, turns and typed items, not SDK messages.
//
// The bridge (codex-bridge.mjs) owns the app-server and the commands; it
// hands every notification to `notification(method, params)` and tells the
// translator when it starts a turn for a message.
//
// Ids (ADR 0042, decision 6) are derived from Codex's own, which come back
// unchanged after a resume, so the same native events always upsert the same
// rows:
//
//   turn          turn:codex:<turn id>
//   item          item:codex:<thread id>:<item id>
//   a file of a fileChange item, after its first
//                 item:codex:<thread id>:<item id>#<n>
//   a turn's plan item:codex:<thread id>:<turn id>#todo_list
//   request       request:codex:<thread id>:<item id>[#<approval id>]
//
// A user message Crow sent is named by its command id, which Codex echoes as
// the item's `clientId`: the item exists before Codex names it. A steer
// (`turn/steer`) is pending in the open turn until that echo says Codex took
// it.
//
// A request (crow#1871) is what the bridge opens for a server request Codex
// waits on (codex-requests.mjs): `request.opened`, the call it holds up
// `waiting`, then `request.resolved` with the operator's answer, or
// `cancelled` when Codex resolved it itself, its turn ended or the
// app-server went away. An MCP elicitation names no item: it holds up the
// MCP call of its server that is still running, and its id is that call's
// with `#elicitation-<n>`.
//
// Several things are T3 Code's lessons (CodexAdapter.ts at 92faad2271):
// deltas coalesced at about 50 ms, a file change synthesized per file, the
// failure classes, the token-usage deltas against a running total, and
// frames that arrive before their turn or their subagent's parent is known
// being held instead of dropped. No code is copied from it.
//
// Only Node built-ins and runtime-events.mjs.

import { imageRefs } from './image-files.mjs';
import {
  CODEX_CAPABILITIES, COALESCE_MS, CONTRACT_VERSION, MAX_TASK_SUMMARY_BYTES, MAX_TOOL_INPUT_BYTES, MAX_TOOL_ITEM_BYTES,
  MAX_TOOL_OUTPUT_TEXT_BYTES, MAX_TOOL_PROGRESS_CHARS, MAX_TOOL_RESULT_BYTES, capOutputText, capToolInput, capToolResult, commandProgram, oneLine,
  redactSecrets, utf8Prefix, wireBytes,
} from './runtime-events.mjs';

export const CODEX_HARNESS = 'codex';

/** `AgentRuntimeID`'s Codex forms (ADR 0042, decision 6). */
export const codexIds = {
  turn: (turnId) => `turn:${CODEX_HARNESS}:${turnId}`,
  item: (threadId, itemId) => `item:${CODEX_HARNESS}:${threadId}:${itemId}`,
  /** The `n`th file (from 0) of a fileChange item: the first keeps the item's own id. */
  file: (threadId, itemId, n) => (n === 0 ? codexIds.item(threadId, itemId) : `${codexIds.item(threadId, itemId)}#${n}`),
  todoList: (threadId, turnId) => `${codexIds.item(threadId, turnId)}#todo_list`,
  request: (threadId, itemId, approvalId) => `request:${CODEX_HARNESS}:${threadId}:${itemId}${approvalId ? `#${approvalId}` : ''}`,
};

/** A running command's output goes out at most this often (a whole snapshot each time). */
export const OUTPUT_FLUSH_MS = 250;
/** A running MCP call's progress goes out at most this often, the newest message each time. */
export const PROGRESS_FLUSH_MS = 250;
/** Frames held for a turn or a thread not yet known: this many keys, this many frames each. */
export const MAX_HELD_KEYS = 64;
export const MAX_HELD_FRAMES = 256;
/**
 * Finished subagents whose task call is kept, so a follow-up task can wake
 * it: past this many, the oldest finished one is forgotten.
 */
export const MAX_KEPT_SUBAGENTS = 64;
/** Turns remembered as closed, so a late frame updates its item instead of being held. */
export const MAX_CLOSED_TURNS = 256;

const FINAL_ITEM = new Set(['completed', 'failed', 'cancelled', 'interrupted']);
const ORDERED_EVENTS = new Set(['turn.started', 'turn.completed', 'item.upserted', 'item.delta',
  'request.opened', 'request.resolved', 'task.updated', 'suggestion.updated']);

const realClock = {
  now: () => Date.now(),
  setTimeout: (fn, ms) => setTimeout(fn, ms),
  clearTimeout: (h) => clearTimeout(h),
};

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }
function count(n) { return typeof n === 'number' && Number.isFinite(n) && n > 0 ? Math.floor(n) : 0; }
function iso(ms) { return new Date(ms).toISOString(); }
function isoFromMs(ms) { return typeof ms === 'number' && Number.isFinite(ms) && ms > 0 ? iso(ms) : undefined; }
function isoFromSeconds(s) { return typeof s === 'number' && Number.isFinite(s) && s > 0 ? iso(s * 1000) : undefined; }
function compactBytes(value) { return Buffer.byteLength(JSON.stringify(value), 'utf8'); }

// --- File changes ---------------------------------------------------------------

const HUNK_HEADER = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/;

/**
 * A unified diff's hunks in the contract's shape (`old_start`, `old_lines`,
 * `new_start`, `new_lines`, `lines`). Header lines (`diff --git`, `---`,
 * `+++`, `index`) are skipped; a hunk takes as many lines as its header
 * counts, so a blank context line written without its leading space still
 * counts. `\ No newline at end of file` is dropped.
 */
export function unifiedDiffHunks(diff) {
  const lines = String(diff == null ? '' : diff).split('\n');
  const hunks = [];
  let i = 0;
  while (i < lines.length) {
    const m = HUNK_HEADER.exec(lines[i]);
    i += 1;
    if (!m) continue;
    const hunk = {
      old_start: Number(m[1]), old_lines: m[2] === undefined ? 1 : Number(m[2]),
      new_start: Number(m[3]), new_lines: m[4] === undefined ? 1 : Number(m[4]), lines: [],
    };
    let oldLeft = hunk.old_lines;
    let newLeft = hunk.new_lines;
    while (i < lines.length && (oldLeft > 0 || newLeft > 0)) {
      const line = lines[i];
      if (line.startsWith('\\')) { i += 1; continue; }
      if (HUNK_HEADER.test(line) || line.startsWith('diff --git ')) break;
      if (line.startsWith('+')) { newLeft -= 1; hunk.lines.push(line); } else if (line.startsWith('-')) { oldLeft -= 1; hunk.lines.push(line); } else {
        // Context, possibly written without its space.
        oldLeft -= 1;
        newLeft -= 1;
        hunk.lines.push(line.startsWith(' ') ? line : ` ${line}`);
      }
      i += 1;
    }
    hunks.push(hunk);
  }
  return hunks;
}

/** Codex records an added or deleted file as its whole text: one hunk of `+` or `-` lines. */
function wholeFileHunks(text, sign) {
  const s = String(text == null ? '' : text);
  if (!s) return [];
  const lines = s.split('\n');
  if (s.endsWith('\n')) lines.pop();
  const n = lines.length;
  return [sign === '+'
    ? { old_start: 0, old_lines: 0, new_start: 1, new_lines: n, lines: lines.map((l) => `+${l}`) }
    : { old_start: 1, old_lines: n, new_start: 0, new_lines: 0, lines: lines.map((l) => `-${l}`) }];
}

/**
 * One `FileUpdateChange` of a fileChange item as a `file_change` item's
 * `input` and `result`. An added file is a `create`; an update or a deletion
 * an `update` (a deletion's hunk removes every line). A move names the new
 * path, its input the old one too. An update whose diff has text but no hunk
 * Crow can read says so (`diff_unavailable`).
 */
export function fileChangeOf(change) {
  const c = isRecord(change) ? change : {};
  const path = str(c.path);
  const kind = isRecord(c.kind) ? str(c.kind.type) : '';
  const movePath = kind === 'update' && isRecord(c.kind) && typeof c.kind.move_path === 'string' && c.kind.move_path
    ? c.kind.move_path : null;
  const diff = str(c.diff);
  const input = { file_path: movePath || path, kind: kind || 'update' };
  if (movePath) input.moved_from = path;
  const result = { type: 'file_change', change: kind === 'add' ? 'create' : 'update', file_path: movePath || path, hunks: [] };
  if (kind === 'add') result.hunks = wholeFileHunks(diff, '+');
  else if (kind === 'delete') result.hunks = wholeFileHunks(diff, '-');
  else {
    // A move ends its diff text with `\n\nMoved to: <path>` (Codex's
    // format_file_change_diff, item_builders.rs): one with no edits has no
    // hunk, and none is missing.
    const edits = movePath ? diff.replace(/\n\nMoved to: [^\n]*$/, '') : diff;
    result.hunks = unifiedDiffHunks(edits);
    if (!result.hunks.length && edits.trim()) result.diff_unavailable = true;
  }
  return { input, result };
}

// --- Commands ---------------------------------------------------------------------

/**
 * The command a commandExecution ran, whole. Codex reports the shell
 * invocation (`/bin/zsh -lc 'git status'`): a row shows the script inside it.
 * Never its `commandActions`: they are Codex's summary of the script, which
 * drops `cd`, `|| true` and helpers such as `tee` (`parse_command.rs`), so
 * `cat .env | tee out.txt` would read as `cat .env`.
 */
export function commandLine(item) {
  const raw = str(item && item.command);
  const words = shellWords(raw);
  if (words && words.length === 3 && /^(?:\S*\/)?(?:ba|z|da|k)?sh$/.test(words[0]) && /^-l?c$/.test(words[1])) return words[2];
  return raw;
}

/**
 * `line` split into words as a POSIX shell does (single and double quotes,
 * backslashes), or null when it doesn't split cleanly: an open quote, or an
 * unquoted operator or expansion, which makes it more than a list of words.
 */
function shellWords(line) {
  const words = [];
  let word = null;
  for (let i = 0; i < line.length; i += 1) {
    const ch = line[i];
    if (ch === ' ' || ch === '\t' || ch === '\n') {
      if (word !== null) words.push(word);
      word = null;
      continue;
    }
    if (word === null) word = '';
    if (ch === "'") {
      const end = line.indexOf("'", i + 1);
      if (end < 0) return null;
      word += line.slice(i + 1, end);
      i = end;
    } else if (ch === '"') {
      let j = i + 1;
      for (; j < line.length && line[j] !== '"'; j += 1) {
        if (line[j] === '\\' && j + 1 < line.length && '$`"\\\n'.includes(line[j + 1])) {
          j += 1;
          if (line[j] !== '\n') word += line[j];
        } else if (line[j] === '$' || line[j] === '`') {
          return null;
        } else {
          word += line[j];
        }
      }
      if (j >= line.length) return null;
      i = j;
    } else if (ch === '\\') {
      if (i + 1 >= line.length) return null;
      i += 1;
      if (line[i] !== '\n') word += line[i];
    } else if ('|&;<>()$`'.includes(ch)) {
      return null;
    } else {
      word += ch;
    }
  }
  if (word !== null) words.push(word);
  return words;
}

// --- Failures, usage and rate limits -----------------------------------------------

/** `CodexErrorInfo`'s name: the string, or an object's one key. */
export function codexErrorCode(info) {
  if (typeof info === 'string') return info || null;
  if (isRecord(info)) return Object.keys(info)[0] || null;
  return null;
}

function codexErrorStatus(info) {
  const detail = isRecord(info) ? Object.values(info)[0] : undefined;
  return isRecord(detail) && Number.isInteger(detail.httpStatusCode) ? detail.httpStatusCode : null;
}

const TRANSPORT_CODES = new Set(['httpConnectionFailed', 'responseStreamConnectionFailed', 'responseStreamDisconnected']);
const VALIDATION_CODES = new Set(['badRequest', 'modelNotFound', 'contextWindowExceeded']);
const PROVIDER_CODES = new Set(['serverOverloaded', 'internalServerError', 'other', 'responseTooManyFailedAttempts',
  'policyCapacityUnavailable', 'flexUnavailable']);

/**
 * How a Codex `TurnError` fails a turn: the contract's `failure`. A usage or
 * rate limit (or a retry that ran out on a 429) is `usage_limit`, with the
 * time the blocking window resets when Codex reported one; a connection that
 * failed with no HTTP status is `transport_error`; an HTTP 401 or 403, or
 * `unauthorized`, is `permission_error`; a request Codex or the provider
 * rejected is `validation_error`; any other provider failure is
 * `provider_error`. Codex's own code is the failure's `code`.
 */
export function classifyCodexError(error, { resetAt } = {}) {
  const e = isRecord(error) ? error : {};
  const code = codexErrorCode(e.codexErrorInfo);
  const status = codexErrorStatus(e.codexErrorInfo);
  let cls = 'unknown';
  let retryable;
  if (code === 'usageLimitExceeded' || code === 'rateLimitExceeded' || status === 429) {
    cls = 'usage_limit';
    retryable = code === 'rateLimitExceeded';
  } else if (code === 'unauthorized' || status === 401 || status === 403) {
    cls = 'permission_error';
    retryable = false;
  } else if (TRANSPORT_CODES.has(code) && status === null) {
    cls = 'transport_error';
    retryable = true;
  } else if (VALIDATION_CODES.has(code) || (status !== null && status >= 400 && status < 500)) {
    cls = 'validation_error';
    retryable = false;
  } else if (PROVIDER_CODES.has(code) || TRANSPORT_CODES.has(code) || (status !== null && status >= 500)) {
    cls = 'provider_error';
    retryable = true;
  }
  const fallback = {
    usage_limit: 'Codex usage limit reached.',
    permission_error: 'Codex could not sign in or is not allowed to use this model.',
    transport_error: 'Codex lost its connection to the model provider.',
    validation_error: 'The model provider rejected the request.',
    provider_error: 'The model provider returned an error.',
    unknown: 'The turn failed.',
  }[cls];
  const details = str(e.additionalDetails).trim();
  const failure = { class: cls, message: oneLine(details || str(e.message)) || fallback };
  if (code) failure.code = code.slice(0, 128);
  if (retryable !== undefined) failure.retryable = retryable;
  if (cls === 'usage_limit' && resetAt) failure.reset_at = resetAt;
  return failure;
}

function breakdown(b) {
  const x = isRecord(b) ? b : {};
  return {
    input: count(x.inputTokens), cached: count(x.cachedInputTokens), cacheWrite: count(x.cacheWriteInputTokens),
    output: count(x.outputTokens), reasoning: count(x.reasoningOutputTokens), total: count(x.totalTokens),
  };
}

function regressed(before, after) {
  return after.input < before.input || after.cached < before.cached || after.output < before.output
    || after.reasoning < before.reasoning;
}

const NO_USAGE = Object.freeze({ input: 0, cached: 0, cacheWrite: 0, output: 0, reasoning: 0 });

/**
 * The tokens one usage update adds, from the thread's running total against
 * the last total seen (`baseline`). Without a baseline, or when the total
 * went down (a new process, a compaction), the update's own `last` is the
 * delta. The same update sent twice adds nothing the second time.
 */
export function usageDelta(baseline, tokenUsage) {
  const total = breakdown(tokenUsage && tokenUsage.total);
  if (!baseline || regressed(baseline, total)) return { delta: breakdown(tokenUsage && tokenUsage.last), total };
  return {
    delta: {
      input: total.input - baseline.input, cached: total.cached - baseline.cached,
      cacheWrite: Math.max(0, total.cacheWrite - baseline.cacheWrite),
      output: total.output - baseline.output, reasoning: total.reasoning - baseline.reasoning,
    },
    total,
  };
}

/**
 * A turn's tokens in the contract's shape. Codex's `inputTokens` already
 * counts the cached part and the part written to the cache (OpenAI's
 * `input_tokens`; Codex's `parses_cache_write_token_usage` at rust-v0.171.0
 * has 100 input tokens of which 40 cached and 60 written), and its
 * `outputTokens` the reasoning part. Codex reports no cost, so a turn has
 * no `cost_usd`.
 */
export function codexTurnUsage(u) {
  const x = u || NO_USAGE;
  const usage = { total_input_tokens: x.input, output_tokens: x.output };
  if (x.cached) usage.cache_read_input_tokens = Math.min(x.cached, x.input);
  const written = Math.min(x.cacheWrite, Math.max(0, x.input - (usage.cache_read_input_tokens || 0)));
  if (written) usage.cache_creation_input_tokens = written;
  if (x.reasoning) usage.reasoning_output_tokens = Math.min(x.reasoning, x.output);
  return usage;
}

/** What a window's length in minutes is called: Claude's names for the two plan windows. */
function windowName(minutes, fallback) {
  if (minutes === 300) return 'five_hour';
  if (minutes === 10080) return 'seven_day';
  if (Number.isInteger(minutes) && minutes > 0) {
    if (minutes % 1440 === 0) return `${minutes / 1440}_day`;
    if (minutes % 60 === 0) return `${minutes / 60}_hour`;
    return `${minutes}_minute`;
  }
  return fallback;
}

/**
 * `account/rateLimits/updated`'s snapshot as the contract's rate limits: its
 * primary and secondary windows, named by length, `rejected` at 100 % used.
 * A limit other than Codex's own (`limitId` not `codex`) is prefixed with its
 * id, so two limits' windows never share a name. Empty when it has no window.
 */
export function codexRateLimits(snapshot) {
  const s = isRecord(snapshot) ? snapshot : {};
  const prefix = typeof s.limitId === 'string' && s.limitId && s.limitId !== 'codex' ? `${s.limitId}:` : '';
  const out = [];
  for (const [key, fallback] of [['primary', 'primary'], ['secondary', 'secondary']]) {
    const w = s[key];
    if (!isRecord(w)) continue;
    const used = typeof w.usedPercent === 'number' && Number.isFinite(w.usedPercent)
      ? Math.min(100, Math.max(0, w.usedPercent)) : undefined;
    const entry = { window: prefix + windowName(w.windowDurationMins, fallback), status: used !== undefined && used >= 100 ? 'rejected' : 'allowed' };
    if (used !== undefined) entry.used_percent = used;
    const resets = isoFromSeconds(w.resetsAt);
    if (resets) entry.resets_at = resets;
    out.push(entry);
  }
  return out;
}

const PLAN_STATUS = { pending: 'pending', inProgress: 'in_progress', completed: 'completed' };

/** `turn/plan/updated`'s steps as the contract's todos. */
export function codexTodos(plan) {
  return (Array.isArray(plan) ? plan : []).filter(isRecord).map((step, i) => ({
    content: str(step.step).trim() || `Step ${i + 1}`,
    status: PLAN_STATUS[step.status] || 'pending',
  }));
}

function hhmmUTC(isoString, nowMs) {
  const d = new Date(isoString);
  const hhmm = `${String(d.getUTCHours()).padStart(2, '0')}:${String(d.getUTCMinutes()).padStart(2, '0')} UTC`;
  return new Date(nowMs).toISOString().slice(0, 10) === isoString.slice(0, 10) ? hhmm : `${hhmm} on ${isoString.slice(0, 10)}`;
}

/** An MCP or dynamic tool's result content as text: text blocks, `[image]` for an image. */
function contentText(content) {
  if (!Array.isArray(content)) return '';
  return content.map((b) => {
    if (!isRecord(b)) return '';
    if (typeof b.text === 'string') return b.text;
    if (b.type === 'image' || b.type === 'inputImage') return '[image]';
    return '';
  }).filter(Boolean).join('\n');
}

const COLLAB_TOOL_NAMES = {
  spawnAgent: 'spawn_agent', sendInput: 'send_input', resumeAgent: 'resume_agent', wait: 'wait',
  closeAgent: 'close_agent', sendMessage: 'send_message', followupTask: 'followup_task',
  interruptAgent: 'interrupt_agent', listAgents: 'list_agents',
};
/** A subagent's state (`CollabAgentStatus`) as its task call's status. */
const AGENT_STATUS = {
  pendingInit: 'running', running: 'running', completed: 'completed', errored: 'failed',
  interrupted: 'interrupted', shutdown: 'completed', notFound: 'failed',
};
/**
 * A subagent activity's end, as its task call's status. `started` makes the
 * call; `interacted` (a message or a follow-up task sent to it) changes
 * nothing: a follow-up wakes it, and its own `turn/started` says so, which a
 * message to an idle subagent doesn't.
 */
/** How a command Codex's reviewer didn't approve ends: Codex's own `declined` or `failed` (onReview). */
const REVIEW_END = { denied: 'cancelled', aborted: 'cancelled', timedOut: 'failed' };
const ACTIVITY_STATUS = { interrupted: 'interrupted', completed: 'completed' };
const CALL_STATUS = { inProgress: 'running', completed: 'completed', failed: 'failed', declined: 'cancelled', interrupted: 'interrupted' };
/** A row's status as the task it became (`task_status`): only `running` is live. */
const TASK_STATUS = { completed: 'completed', failed: 'failed', interrupted: 'interrupted', cancelled: 'stopped' };

/** The first line of a prompt, short enough for a row: a subagent's description. */
function promptTitle(prompt) {
  const line = str(prompt).split('\n').map((l) => l.trim()).find(Boolean) || '';
  return line.length > 120 ? `${line.slice(0, 119)}…` : line;
}

/**
 * @param {object} deps
 * @param {string}   deps.sessionId
 * @param {Function} deps.emit            One envelope per event.
 * @param {object}  [deps.clock]          `{now, setTimeout, clearTimeout}`.
 * @param {object}  [deps.limits]         `{maxToolInputBytes, maxToolOutputTextBytes, maxToolResultBytes, maxToolItemBytes}`.
 * @param {Function} [deps.onTurnClosed]  `(turnId, status) => void`.
 * @param {Function} [deps.log]
 * @param {Function} [deps.saveImage]     `({path}) => ref | null`: keeps an image Codex viewed (image-files.mjs).
 * @param {boolean}  [deps.imported]      A translator for a thread's earlier turns, read back from
 *   Codex (`thread/turns/list`, crow#1874; codex-history.mjs): its turns are opened and closed with
 *   `importedTurnStarted` and `importedTurnEnded`, already at their final status, both turn events
 *   carry `imported: true`, and nothing outlives its turn: no Codex process runs what it holds.
 */
export function createCodexTranslator(deps) {
  const {
    sessionId, emit, clock = realClock, limits = {}, onTurnClosed = () => {}, onRequestCancelled = () => {}, log = () => {},
    saveImage = () => null, imported = false,
  } = deps;
  const maxInput = limits.maxToolInputBytes || MAX_TOOL_INPUT_BYTES;
  const maxOutput = limits.maxToolOutputTextBytes || MAX_TOOL_OUTPUT_TEXT_BYTES;
  const maxResult = limits.maxToolResultBytes || MAX_TOOL_RESULT_BYTES;
  const maxItem = limits.maxToolItemBytes || MAX_TOOL_ITEM_BYTES;

  let runnerSeq = 0;
  let sessionStarted = false;
  const heldEvents = [];
  /** The session's own thread; frames of other threads are its subagents'. */
  let threadId = null;
  let model = null;
  let permissionMode = null;

  /** The open turn: {id, nativeId, startedMs, userItemId, items, usage, error, interruptRequested, compacted}. */
  let turn = null;
  const closedTurns = new Set(); // native ids
  /** item id → {snap, meta, emitted} */
  const items = new Map();
  /** item id → {stream, buffer, timer} */
  const coalescing = new Map();
  /** item id → timer: a command's output waiting to go out */
  const outputTimers = new Map();
  /** item id → {text, timer}: an MCP call's newest progress, waiting to go out */
  const pendingProgress = new Map();
  /** command id → {itemId, text, images, delivery, turnId, nativeItemId} for messages Crow sent */
  const messages = new Map();
  /** The message whose `turn/start` is on its way: the next turn Codex starts is its. */
  let expecting = null;
  /** subagent thread id → {taskItemId, active, lastMessage, nativeTurnId, mainTurnId} */
  const children = new Map();
  /** request id → {req, thread, nativeTurnId, itemIds}: the requests still pending (requestOpened) */
  const requests = new Map();
  /** The latest main turn opened: where a subagent's items go when nothing else says. */
  let lastTurnId = null;
  /** task id → snapshot of each live task: work that outlived its turn (becomeTask). */
  const liveTasks = new Map();
  /** native turn id | thread id → frames waiting for it: [[method, params]] */
  const held = new Map();
  /** thread id → last cumulative usage */
  const baselines = new Map();
  let lastContext = null;
  const rateLimits = new Map();
  let rateLimitsDirty = false;
  let rateLimitTimer = null;
  const announcedLimits = new Set();
  /** The session's latest plan: kept after its turn, in case Codex updates it late. */
  let lastTodoId = null;
  /** The last `session.started` payload, as JSON. */
  let lastStarted = null;
  /** The `session.started` of a thread loaded but not announced yet (sessionStartedEvent). */
  let unannounced = null;
  /** The thread `session.started` last named: one that has run a turn. */
  let announcedThread = null;
  /** An imported turn's final status, which its `turn.started` already carries (importedTurnStarted). */
  let importedStatus = null;

  // --- emission ---

  function stamp(type, payload) {
    runnerSeq += 1;
    emit({ v: CONTRACT_VERSION, session_id: sessionId, runner_seq: runnerSeq, at: iso(clock.now()), type, payload });
  }

  function emitEvent(type, payload) {
    if (!sessionStarted && ORDERED_EVENTS.has(type)) { heldEvents.push([type, payload]); return; }
    stamp(type, payload);
  }

  function notice(level, code, text, extra = {}) {
    const payload = { level, code, text: oneLine(text, 1000) || code };
    const turnId = extra.turnId !== undefined ? extra.turnId : turn && turn.id;
    if (turnId) payload.turn_id = turnId;
    if (extra.data !== undefined) payload.data = extra.data;
    emitEvent('notice', payload);
  }

  function nowIso() { return iso(clock.now()); }

  // --- items ---

  function snapshotOf(rec) {
    const out = {};
    for (const [k, v] of Object.entries(rec.snap)) if (v !== undefined) out[k] = v;
    return out;
  }

  function put(rec, changes = {}) {
    Object.assign(rec.snap, changes);
    const snap = snapshotOf(rec);
    const json = JSON.stringify(snap);
    if (json === rec.emitted) return false;
    rec.emitted = json;
    emitEvent('item.upserted', snap);
    if (rec.meta.task) putTask(rec);
    return true;
  }

  function newItem(snap, meta = {}) {
    const rec = { snap, meta, emitted: null };
    items.set(snap.item_id, rec);
    if (turn && snap.turn_id === turn.id) turn.items.add(snap.item_id);
    return rec;
  }

  function finish(rec, status, at = nowIso()) {
    flushItem(rec.snap.item_id);
    flushOutput(rec.snap.item_id);
    dropProgress(rec.snap.item_id);
    // A command Codex's reviewer still held never ran: it ends as Codex's `declined` (onReview).
    // So does a call still waiting on its request's answer.
    if (rec.meta.reviewing || rec.snap.status === 'waiting') status = 'cancelled';
    const changes = { status, completed_at: rec.snap.completed_at || at, progress: undefined };
    if (rec.snap.tool_kind === 'command' && (status === 'cancelled' || status === 'failed')) changes.is_error = true;
    // A command cut short says so (commandItem's rule, for one Codex never finished).
    if (status === 'interrupted' && rec.snap.tool_kind === 'command' && !rec.snap.result) {
      withResult(rec, changes, { type: 'command', stdout: rec.snap.output_text || '', stderr: '', interrupted: true });
    }
    put(rec, changes);
  }

  // --- streaming text ---

  function flushItem(itemId) {
    const c = coalescing.get(itemId);
    if (!c) return;
    if (c.timer) { clock.clearTimeout(c.timer); c.timer = null; }
    if (!c.buffer) return;
    const rec = items.get(itemId);
    const text = c.buffer;
    c.buffer = '';
    if (!rec) return;
    const payload = { item_id: itemId, turn_id: rec.snap.turn_id, stream: c.stream, text };
    if (rec.snap.parent_item_id) payload.parent_item_id = rec.snap.parent_item_id;
    // A delta changes the reader's text, so the next snapshot must go out.
    rec.emitted = null;
    emitEvent('item.delta', payload);
  }

  function flushAll() {
    for (const id of Array.from(coalescing.keys())) flushItem(id);
    for (const id of Array.from(outputTimers.keys())) flushOutput(id);
  }

  function appendText(rec, stream, text) {
    if (!text) return;
    rec.snap.text = (rec.snap.text || '') + text;
    let c = coalescing.get(rec.snap.item_id);
    if (!c) { c = { stream, buffer: '', timer: null }; coalescing.set(rec.snap.item_id, c); }
    c.buffer += text;
    if (!c.timer) c.timer = clock.setTimeout(() => { c.timer = null; flushItem(rec.snap.item_id); }, COALESCE_MS);
  }

  function flushOutput(itemId) {
    const timer = outputTimers.get(itemId);
    if (timer === undefined) return;
    outputTimers.delete(itemId);
    if (timer) clock.clearTimeout(timer);
    const rec = items.get(itemId);
    if (rec) putOutput(rec);
  }

  function putOutput(rec) {
    const out = capOutputText(rec.meta.output || '', maxOutput);
    put(rec, { output_text: out.text, output_truncated: out.truncated || undefined });
  }

  /** Forget progress that hasn't gone out: its call ended. */
  function dropProgress(itemId) {
    const pending = pendingProgress.get(itemId);
    if (!pending) return;
    clock.clearTimeout(pending.timer);
    pendingProgress.delete(itemId);
  }

  // --- threads and turns ---

  /** Where a frame of `thread` lands: the main thread, a subagent's, or nowhere yet. */
  function contextOf(thread) {
    if (thread && thread === threadId) return { parentItemId: undefined, child: null };
    const child = children.get(thread);
    if (!child) return null;
    return { parentItemId: child.taskItemId, child };
  }

  function hold(key, method, params) {
    let list = held.get(key);
    if (!list) {
      if (held.size >= MAX_HELD_KEYS) {
        const oldest = held.keys().next().value;
        log(`dropped ${held.get(oldest).length} Codex frame(s) held for ${oldest}: nothing claimed them`);
        held.delete(oldest);
      }
      list = [];
      held.set(key, list);
    }
    if (list.length >= MAX_HELD_FRAMES) {
      log(`dropped a Codex ${method} frame held for ${key}: ${MAX_HELD_FRAMES} already wait`);
      return;
    }
    list.push([method, params]);
  }

  function release(key) {
    const list = held.get(key);
    if (!list) return;
    held.delete(key);
    for (const [method, params] of list) notification(method, params);
  }

  /** The turn an item of `ctx` belongs to: the open one, else its subagent's call's, else a closed one by id. */
  function turnIdFor(ctx, nativeTurnId) {
    if (!ctx.child) {
      if (turn && turn.nativeId === nativeTurnId) return turn.id;
      return codexIds.turn(nativeTurnId);
    }
    // A subagent's own turn is no turn of the session's: its items go in the
    // open turn, else its task call's, else the latest one.
    if (turn) return turn.id;
    const parent = items.get(ctx.parentItemId);
    if (parent) return parent.snap.turn_id;
    return lastTurnId || codexIds.turn(nativeTurnId);
  }

  /**
   * Whether a frame of the main thread about `nativeTurnId` can be applied
   * now: its turn is open or has closed. One for a turn not yet started is
   * held until it is.
   */
  function mainTurnKnown(nativeTurnId) {
    return (turn && turn.nativeId === nativeTurnId) || closedTurns.has(nativeTurnId);
  }

  /**
   * Whether a frame is about a row still tracked: work that outlived its
   * turn, however many turns ago `closedTurns` forgot that one. Its end must
   * still land, or its task would run for good.
   */
  function tracksItemOf(thread, params) {
    const native = isRecord(params.item) ? str(params.item.id) : str(params.itemId);
    return !!native && items.has(codexIds.item(thread, native));
  }

  /**
   * Route a frame that names a thread and a turn: the main thread's open (or
   * closed) turn, a known subagent's thread, or held for later. Returns the
   * frame's context, or null when it was held.
   */
  function route(method, params) {
    if (!threadId) { hold('session', method, params); return null; }
    const thread = str(params.threadId);
    const ctx = contextOf(thread);
    if (!ctx) { hold(`thread:${thread}`, method, params); return null; }
    if (!ctx.child && params.turnId !== undefined && !mainTurnKnown(str(params.turnId)) && !tracksItemOf(thread, params)) {
      hold(`turn:${str(params.turnId)}`, method, params);
      return null;
    }
    return { ...ctx, thread, turnId: turnIdFor(ctx, str(params.turnId)) };
  }

  /** The user item of a message Crow sent, as the turn that runs it starts. */
  function userItemFor(message, turnId) {
    let rec = items.get(message.itemId);
    const changes = { turn_id: turnId, status: 'completed', completed_at: nowIso(), delivery: message.delivery };
    if (!rec) {
      rec = newItem({
        item_id: message.itemId, turn_id: turnId, kind: 'user_message', status: 'completed',
        started_at: message.startedAt || nowIso(), text: message.text,
        images: message.images && message.images.length ? message.images : undefined,
      });
    }
    if (turn && turn.id === turnId) turn.items.add(message.itemId);
    put(rec, changes);
    return rec;
  }

  function openTurn(nativeId, message) {
    const id = codexIds.turn(nativeId);
    if (turn && turn.nativeId === nativeId) return turn;
    if (closedTurns.has(nativeId)) return null;
    if (turn) {
      log(`Codex started turn ${nativeId} before ${turn.nativeId} completed; closing that one`);
      closeTurn('interrupted');
    }
    if (expecting && message === expecting) expecting = null;
    lastTurnId = id;
    turn = {
      id, nativeId, startedMs: clock.now(), userItemId: message ? message.itemId : undefined, message, items: new Set(),
      usage: { ...NO_USAGE }, error: null, interruptRequested: false, compacted: false, userMatched: false,
    };
    if (message) {
      message.turnId = id;
      userItemFor(message, id);
    }
    const payload = { turn_id: id, status: imported && importedStatus ? importedStatus : 'running' };
    if (message) payload.user_item_id = message.itemId;
    if (imported) payload.imported = true;
    emitEvent('turn.started', payload);
    release(`turn:${nativeId}`);
    return turn;
  }

  /**
   * End the open turn with `status`. Codex's work outlives the turn that
   * started it however the turn ended (outlivesTurn): unified exec keeps a
   * command's process past an interrupt or a failure (Codex's
   * `unified_exec_interrupt_preserves_long_running_session`), and a
   * subagent's thread runs on. Only the app-server's end (`processGone`,
   * from appServerGone) ends it.
   */
  function closeTurn(status, failure, durationMs, { processGone = false } = {}) {
    if (!turn || turn.closing) return;
    const t = turn;
    t.closing = true;
    flushAll();
    flushRateLimits();
    // What the turn asked can't be answered once it ended: Codex resolves it after the turn's end.
    cancelRequestsOf(threadId, t.nativeId);
    const at = nowIso();
    for (const id of t.items) {
      const rec = items.get(id);
      if (!rec || FINAL_ITEM.has(rec.snap.status)) continue;
      const { kind } = rec.snap;
      // A message queued behind this turn waits for its own; a plan stays as Codex left it.
      if (kind === 'user_message' || kind === 'todo_list') continue;
      // Read back, a call Codex's history holds no end for never finished,
      // whatever the turn did, as in Claude's import (crow#1686): no process
      // runs it now. A subagent's call a later turn reports on is updated
      // then (agentState).
      if (imported && kind === 'tool_call') {
        finish(rec, 'interrupted', at);
        continue;
      }
      // A subagent still at work, and what it is doing, outlive the turn
      // that launched it; so does a command still running (outlivesTurn).
      // The main thread's own become tasks; a subagent's do when its turn
      // ends (finishChildItems).
      const child = children.get(rec.meta.thread);
      if (!processGone && !imported && outlivesTurn(rec)) {
        if (!child) becomeTask(rec);
        continue;
      }
      if (!processGone && child && child.active) continue;
      // Text or thinking that never had a word: nothing was shown, so nothing to end.
      if ((kind === 'assistant_message' || kind === 'reasoning') && !rec.snap.text) continue;
      finish(rec, status === 'completed' ? 'completed' : 'interrupted', at);
    }
    const payload = { turn_id: t.id, status, usage: codexTurnUsage(t.usage), duration_ms: 0 };
    if (failure) payload.failure = failure;
    if (imported) payload.imported = true;
    payload.duration_ms = Math.max(0, Math.round(Number.isFinite(durationMs) && durationMs >= 0 ? durationMs : clock.now() - t.startedMs));
    turn = null;
    importedStatus = null;
    closedTurns.add(t.nativeId);
    if (closedTurns.size > MAX_CLOSED_TURNS) closedTurns.delete(closedTurns.values().next().value);
    emitEvent('turn.completed', payload);
    if (t.message) slimMessage(t.message);
    // What can't change any more is forgotten: a subagent still at work keeps
    // its call and items until it ends (settle), the plan until the next,
    // and a subagent's call is kept for a follow-up to wake it (keptTask).
    for (const id of t.items) {
      const rec = items.get(id);
      if (!rec || rec.snap.kind === 'todo_list' || keptTask(rec)) continue;
      if (FINAL_ITEM.has(rec.snap.status) || (rec.snap.kind !== 'user_message' && !rec.snap.text && rec.emitted === null)) forgetItem(rec);
    }
    onTurnClosed(t.id, status);
  }

  /**
   * A message whose turn has ended keeps only what matches Codex's echo of
   * it (`clientId`): its text and images are on its item, and the bridge
   * let go of its input once Codex had the turn.
   */
  function slimMessage(message) {
    message.text = undefined;
    message.images = undefined;
    message.input = null;
  }

  function forgetItem(rec) {
    items.delete(rec.snap.item_id);
    coalescing.delete(rec.snap.item_id);
  }

  // --- notifications ---

  function threadStarted(params) {
    const thread = isRecord(params.thread) ? params.thread : {};
    const id = str(thread.id);
    if (!id || id === threadId) return;
    // A subagent's thread names its parent; its frames wait for the call that spawned it.
    const spawn = isRecord(thread.source) && isRecord(thread.source.subAgent) && isRecord(thread.source.subAgent.thread_spawn)
      ? thread.source.subAgent.thread_spawn : null;
    const parent = str(thread.parentThreadId) || (spawn ? str(spawn.parent_thread_id) : '');
    if (parent) log(`Codex started subagent thread ${id} under ${parent}`);
  }

  function onTurnStarted(params) {
    if (!threadId) { hold('session', 'turn/started', params); return; }
    const thread = str(params.threadId);
    const nativeId = isRecord(params.turn) ? str(params.turn.id) : '';
    if (!nativeId) return;
    if (thread === threadId) {
      announceSession();
      openTurn(nativeId, expecting);
      return;
    }
    const child = children.get(thread);
    if (!child) { hold(`thread:${thread}`, 'turn/started', params); return; }
    // Its first run, or a follow-up task woke it: either way its call runs.
    child.active = true;
    child.nativeTurnId = nativeId;
    // The main turn it runs for: the open one (a follow-up woke it), else none (it outlived its turn).
    child.mainTurnId = turn ? turn.id : null;
    setTaskStatus(child.taskItemId, 'running');
  }

  function onTurnCompleted(params) {
    if (!threadId) { hold('session', 'turn/completed', params); return; }
    const thread = str(params.threadId);
    const t = isRecord(params.turn) ? params.turn : {};
    const nativeId = str(t.id);
    const status = str(t.status);
    if (thread !== threadId) {
      const child = children.get(thread);
      if (!child) { hold(`thread:${thread}`, 'turn/completed', params); return; }
      child.active = false;
      if (child.nativeTurnId === nativeId) child.nativeTurnId = null;
      cancelRequestsOf(thread, nativeId);
      finishChildItems(thread, status === 'completed' ? 'completed' : 'interrupted');
      const taskStatus = status === 'completed' ? 'completed' : status === 'failed' ? 'failed' : 'interrupted';
      setTaskStatus(child.taskItemId, taskStatus, childResult(child, taskStatus));
      return;
    }
    if (closedTurns.has(nativeId)) return;
    if (!turn || turn.nativeId !== nativeId) {
      // A turn whose start was missed: open it, with what was held for it, then close it.
      announceSession();
      openTurn(nativeId, expecting);
      if (!turn) return;
    }
    const duration = typeof t.durationMs === 'number' ? t.durationMs : undefined;
    if (status === 'completed') closeTurn('completed', undefined, duration);
    else if (status === 'interrupted') closeTurn('interrupted', undefined, duration);
    else if (status === 'failed') {
      const error = isRecord(t.error) ? t.error : turn.error || { message: 'Codex reported the turn failed.' };
      closeTurn('failed', classifyCodexError(error, { resetAt: blockingReset() }), duration);
    } else {
      log(`Codex completed turn ${nativeId} with status ${JSON.stringify(t.status)}; closing it as completed`);
      closeTurn('completed', undefined, duration);
    }
  }

  /** A subagent's turn ended: its items end too, but not what outlives a turn (outlivesTurn), however it ended. */
  function finishChildItems(thread, status) {
    const at = nowIso();
    for (const rec of Array.from(items.values())) {
      if (rec.meta.thread !== thread) continue;
      if (outlivesTurn(rec)) {
        becomeTask(rec);
        continue;
      }
      if (!FINAL_ITEM.has(rec.snap.status) && rec.snap.kind !== 'todo_list') finish(rec, status, at);
      settle(rec);
    }
  }

  /**
   * What goes on after the turn that started it ends, main or a
   * subagent's, however it ended: the task call of a subagent it launched
   * (whose own turns end it), and a command still running. Codex's unified
   * exec keeps a command's process and completes its item when the process
   * exits, turn or no turn. Each becomes a task (becomeTask).
   */
  function outlivesTurn(rec) {
    // One still waiting on its request never started: it ends with its turn.
    if (FINAL_ITEM.has(rec.snap.status) || rec.snap.status === 'waiting') return false;
    // One Codex's reviewer still holds has no process yet (onReview).
    if (rec.snap.tool_kind === 'command') return !rec.meta.reviewing;
    return !!rec.meta.childThread && children.has(rec.meta.childThread);
  }

  /**
   * Work that outlived its turn is a task (`task.updated`), as Claude's
   * background commands and subagents are: the contract's one signal for
   * it, which crowd's idle reaper (`liveTasks`) and the runner's idle stop
   * read. The row stays its `item_id`, so the session counts a subagent
   * once. It ends with the row (putTask). A subagent woken again after its
   * task ended is a new run of it: `<item id>#run<n>`, since a task's end
   * is final.
   */
  function becomeTask(rec) {
    if (rec.meta.task && !rec.meta.task.ended) return;
    rec.meta.runs = (rec.meta.runs || 0) + 1;
    const id = rec.meta.runs === 1 ? rec.snap.item_id : `${rec.snap.item_id}#run${rec.meta.runs}`;
    const startedAt = rec.meta.runs === 1 && rec.snap.started_at ? rec.snap.started_at : nowIso();
    rec.meta.task = { id, startedAt, emitted: null, ended: false };
    putTask(rec);
  }

  /** The task `rec` became, as its row now stands: one `task.updated` when it changed. */
  function putTask(rec) {
    const t = rec.meta.task;
    if (!t || t.ended) return;
    const command = rec.snap.tool_kind === 'command';
    const input = isRecord(rec.snap.input) ? rec.snap.input : {};
    const status = TASK_STATUS[rec.snap.status] || 'running';
    // Never a full command line (the contract's rule): a command is its program.
    const description = command ? (commandProgram(str(input.command)) || 'a command') : oneLine(str(input.description), 1000) || 'subagent';
    const snap = {
      task_id: t.id, kind: command ? 'shell' : 'subagent', status, description,
      item_id: rec.snap.item_id, started_at: t.startedAt, is_backgrounded: true,
    };
    if (status !== 'running') {
      snap.ended_at = rec.snap.completed_at || nowIso();
      if (!command && rec.snap.output_text) snap.summary = utf8Prefix(redactSecrets(rec.snap.output_text), MAX_TASK_SUMMARY_BYTES);
    }
    const json = JSON.stringify(snap);
    if (json === t.emitted) return;
    t.emitted = json;
    if (status === 'running') liveTasks.set(t.id, snap);
    else {
      t.ended = true;
      liveTasks.delete(t.id);
    }
    emitEvent('task.updated', snap);
  }

  /** An item that has ended outside the open turn: nothing will change it again. */
  function settle(rec) {
    if (!FINAL_ITEM.has(rec.snap.status) || (turn && turn.items.has(rec.snap.item_id)) || keptTask(rec)) return;
    forgetItem(rec);
  }

  /**
   * A subagent's task call, kept while the subagent is known: Codex's
   * `followup_task` can wake a finished subagent in a later turn, and its
   * call runs again (setTaskStatus), its items under it.
   */
  function keptTask(rec) {
    const child = rec.meta.childThread ? children.get(rec.meta.childThread) : null;
    return !!child && child.taskItemId === rec.snap.item_id;
  }

  /** A subagent Codex named: past MAX_KEPT_SUBAGENTS, the oldest finished one is forgotten. */
  function addChild(thread, child) {
    children.set(thread, child);
    for (const [t, c] of children) {
      if (children.size <= MAX_KEPT_SUBAGENTS) return;
      const rec = items.get(c.taskItemId);
      if (c.active || (rec && !FINAL_ITEM.has(rec.snap.status))) continue;
      children.delete(t);
      if (rec) settle(rec);
    }
  }

  function setTaskStatus(taskItemId, status, extra = {}) {
    const rec = items.get(taskItemId);
    if (!rec) return;
    const changes = { status, ...extra };
    if (FINAL_ITEM.has(status)) {
      changes.completed_at = rec.snap.completed_at || nowIso();
      if (changes.is_error === undefined) changes.is_error = status === 'failed';
    } else {
      changes.completed_at = undefined;
      if (FINAL_ITEM.has(rec.snap.status)) {
        // At work again (a follow-up task woke it): its last result is
        // history now, and its next one is the call's.
        Object.assign(changes, { is_error: undefined, output_text: undefined, output_truncated: undefined });
        const child = children.get(rec.meta.childThread);
        if (child) child.lastMessage = null;
        put(rec, changes);
        // Woken outside the turn that launched it: work past its turn again.
        if (!(turn && turn.items.has(rec.snap.item_id))) becomeTask(rec);
        return;
      }
    }
    put(rec, changes);
    settle(rec);
  }

  function blockingReset() {
    let latest;
    for (const limit of rateLimits.values()) {
      if (limit.status === 'rejected' && limit.resets_at && (!latest || limit.resets_at > latest)) latest = limit.resets_at;
    }
    return latest;
  }

  // --- items ---

  function baseSnap(ctx, itemId, kind, status, startedAt) {
    return {
      item_id: itemId, turn_id: ctx.turnId, parent_item_id: ctx.parentItemId, kind, status,
      started_at: startedAt || nowIso(),
    };
  }

  function itemRec(ctx, itemId, kind, status, startedAt, meta = {}) {
    let rec = items.get(itemId);
    if (!rec) rec = newItem(baseSnap(ctx, itemId, kind, status, startedAt), { thread: ctx.thread, ...meta });
    else if (turn && rec.snap.turn_id === turn.id) turn.items.add(itemId);
    return rec;
  }

  function toolChanges(rec, name, kind, input) {
    const capped = capToolInput(input, maxInput);
    return { tool_name: name, tool_kind: kind, input: capped.input, input_truncated: capped.truncated || undefined };
  }

  // The result gets what the rest of the item leaves of `maxItem`, up to its
  // own cap, as crowd writes it (runtime-events.mjs `addResult`).
  function withResult(rec, changes, structured) {
    const room = Math.min(maxResult, maxItem - wireBytes({ ...rec.snap, ...changes, result_truncated: true }));
    let capped = capToolResult(structured, Math.max(room, 0));
    const escapes = capped.input === undefined ? 0 : wireBytes(capped.input) - compactBytes(capped.input);
    if (escapes > 0 && compactBytes(capped.input) + escapes > room) capped = capToolResult(structured, Math.max(room - escapes, 0));
    changes.result = capped.input;
    changes.result_truncated = capped.truncated || undefined;
    return changes;
  }

  function onItem(method, params) {
    const ctx = route(method, params);
    if (!ctx) return;
    const item = isRecord(params.item) ? params.item : null;
    if (!item || typeof item.id !== 'string' || !item.id) return;
    const done = method === 'item/completed';
    const startedAt = isoFromMs(item.startedAtMs) || isoFromMs(params.startedAtMs);
    const completedAt = done ? (isoFromMs(item.completedAtMs) || isoFromMs(params.completedAtMs)) : undefined;
    const itemId = codexIds.item(ctx.thread, item.id);
    switch (item.type) {
      case 'userMessage': return userMessageItem(ctx, item);
      case 'agentMessage': case 'plan': return textItem(ctx, itemId, 'assistant_message', str(item.text), done, startedAt, completedAt);
      case 'reasoning': return reasoningItem(ctx, itemId, item, done, startedAt, completedAt);
      case 'commandExecution': return commandItem(ctx, itemId, item, done, startedAt, completedAt);
      case 'fileChange': return fileChangeItems(ctx, item, done, startedAt, completedAt);
      case 'mcpToolCall': return mcpItem(ctx, itemId, item, done, startedAt, completedAt);
      case 'dynamicToolCall': return dynamicItem(ctx, itemId, item, done, startedAt, completedAt);
      case 'webSearch': return webSearchItem(ctx, itemId, item, done, startedAt, completedAt);
      case 'collabAgentToolCall': return collabItem(ctx, itemId, item, done, startedAt, completedAt);
      case 'subAgentActivity': return subAgentActivity(ctx, itemId, item, startedAt);
      case 'imageView':
        // Codex names the file, not its bytes: read now, while it is what Codex saw.
        return simpleTool(ctx, itemId, 'view_image', 'file_read', { file_path: str(item.path) }, done, startedAt, completedAt,
          done ? { images: imageRefs([saveImage({ path: str(item.path) })]) } : {});
      case 'sleep': return simpleTool(ctx, itemId, 'sleep', 'other', { duration_ms: count(item.durationMs) }, done, startedAt, completedAt);
      case 'imageGeneration': return simpleTool(ctx, itemId, 'image_generation', 'other', {}, done, startedAt, completedAt);
      case 'contextCompaction':
        if (done) compacted(ctx);
        return undefined;
      case 'enteredReviewMode': case 'exitedReviewMode': case 'hookPrompt': case 'functionCallOutput':
        return undefined;
      default:
        log(`Codex sent a ${String(item.type)} item, which Crow doesn't show`);
        return undefined;
    }
  }

  function userMessageItem(ctx, item) {
    if (ctx.child) return; // a subagent's prompt is its task call's input
    const byClient = typeof item.clientId === 'string' ? messages.get(item.clientId) : null;
    if (byClient) {
      byClient.nativeItemId = item.id;
      if (byClient.delivery === 'steer' && !byClient.turnId && turn && ctx.turnId === turn.id) steerTaken(byClient);
      return;
    }
    // The turn's own message, from a Codex that doesn't echo the client id.
    if (turn && turn.userItemId && ctx.turnId === turn.id && !turn.userMatched) { turn.userMatched = true; return; }
    const text = (Array.isArray(item.content) ? item.content : [])
      .map((c) => (isRecord(c) && c.type === 'text' ? str(c.text) : '')).filter(Boolean).join('\n');
    const rec = itemRec(ctx, codexIds.item(ctx.thread, item.id), 'user_message', 'completed', undefined);
    put(rec, { text, completed_at: rec.snap.completed_at || nowIso() });
  }

  function textItem(ctx, itemId, kind, text, done, startedAt, completedAt) {
    const rec = itemRec(ctx, itemId, kind, 'running', startedAt);
    if (!done) {
      if (!rec.snap.text && text) appendText(rec, kind === 'reasoning' ? 'thinking' : 'text', text);
      return;
    }
    flushItem(itemId);
    coalescing.delete(itemId);
    if (!text && !rec.snap.text) { Object.assign(rec.snap, { status: 'completed' }); return; }
    put(rec, { text: text || rec.snap.text, status: 'completed', completed_at: completedAt || nowIso() });
    // A subagent's last word is what its task call returns.
    if (ctx.child && kind === 'assistant_message') ctx.child.lastMessage = rec.snap.text;
  }

  function reasoningText(item) {
    const summary = Array.isArray(item.summary) ? item.summary.filter((s) => typeof s === 'string' && s) : [];
    if (summary.length) return summary.join('\n\n');
    const content = Array.isArray(item.content) ? item.content.filter((s) => typeof s === 'string' && s) : [];
    return content.join('\n\n');
  }

  function reasoningItem(ctx, itemId, item, done, startedAt, completedAt) {
    const rec = itemRec(ctx, itemId, 'reasoning', 'running', startedAt);
    if (!done) return;
    flushItem(itemId);
    coalescing.delete(itemId);
    const text = reasoningText(item);
    if (!text && !rec.snap.text) {
      // Thinking the model kept to itself: nothing to show.
      Object.assign(rec.snap, { status: 'completed' });
      return;
    }
    put(rec, { text: text || rec.snap.text, status: 'completed', completed_at: completedAt || nowIso() });
  }

  function onTextDelta(params) {
    const ctx = route('item/agentMessage/delta', params);
    if (!ctx) return;
    const itemId = codexIds.item(ctx.thread, str(params.itemId));
    const rec = itemRec(ctx, itemId, 'assistant_message', 'running');
    if (FINAL_ITEM.has(rec.snap.status)) return;
    appendText(rec, 'text', str(params.delta));
  }

  function onReasoningDelta(method, params) {
    const ctx = route(method, params);
    if (!ctx) return;
    const itemId = codexIds.item(ctx.thread, str(params.itemId));
    const rec = itemRec(ctx, itemId, 'reasoning', 'running');
    if (FINAL_ITEM.has(rec.snap.status)) return;
    // The summary is what a reader is shown; raw reasoning only when there is no summary.
    const source = method === 'item/reasoning/summaryTextDelta' ? 'summary' : 'content';
    if (!rec.meta.source) rec.meta.source = source;
    if (rec.meta.source !== source) return;
    const index = source === 'summary' ? params.summaryIndex : params.contentIndex;
    if (Number.isInteger(index) && rec.meta.index !== undefined && index !== rec.meta.index && rec.snap.text) {
      appendText(rec, 'thinking', '\n\n');
    }
    if (Number.isInteger(index)) rec.meta.index = index;
    appendText(rec, 'thinking', str(params.delta));
  }

  function commandItem(ctx, itemId, item, done, startedAt, completedAt) {
    const rec = itemRec(ctx, itemId, 'tool_call', 'running', startedAt);
    const input = { command: commandLine(item) };
    if (typeof item.cwd === 'string' && item.cwd) input.cwd = item.cwd;
    const changes = toolChanges(rec, 'shell', 'command', input);
    if (!done && !FINAL_ITEM.has(rec.snap.status)) {
      put(rec, changes);
      return;
    }
    const timer = outputTimers.get(itemId);
    if (timer) clock.clearTimeout(timer);
    outputTimers.delete(itemId);
    if (typeof item.aggregatedOutput === 'string') rec.meta.output = item.aggregatedOutput;
    const out = capOutputText(rec.meta.output || '', maxOutput);
    const status = CALL_STATUS[item.status] || 'completed';
    const failed = status === 'failed' || (Number.isInteger(item.exitCode) && item.exitCode !== 0);
    changes.output_text = out.text;
    changes.output_truncated = out.truncated || undefined;
    changes.is_error = failed || status === 'cancelled';
    changes.status = status === 'completed' && failed ? 'failed' : status;
    changes.completed_at = completedAt || nowIso();
    // Codex merges the two streams, so a result carries them only to say the
    // command was cut short (the contract's rule): else they would repeat
    // the output. It carries the exit code whenever Codex reports one, for
    // the view's command row (crow#1873).
    const exitCode = Number.isInteger(item.exitCode) ? { exit_code: item.exitCode } : {};
    if (status === 'interrupted') {
      withResult(rec, changes, { type: 'command', stdout: out.text, stderr: '', interrupted: true, ...exitCode });
    } else if (exitCode.exit_code !== undefined) {
      withResult(rec, changes, { type: 'command', ...exitCode });
    }
    put(rec, changes);
    // One that ended after its turn: nothing will change it again.
    settle(rec);
  }

  /**
   * Codex's auto-review of a command (`auto` mode, one that leaves the
   * sandbox). Codex shows the command's item as the review starts, before
   * anything runs, so until the reviewer approves it is no process and
   * doesn't outlive its turn (outlivesTurn): a turn that ends first ends it
   * `cancelled`. A review that doesn't approve ends it as Codex means to
   * (`complete_command_execution_item`, bespoke_event_handling.rs at
   * rust-v0.171.0): denied or aborted is `declined` (`cancelled`), timed
   * out `failed`. Codex sends that end only while the turn still holds the
   * command's start, so after an interrupt it never comes. Only a `command`
   * review counts: an `execve` or `writeStdin` one is about a process
   * already running.
   */
  function onReview(method, params) {
    const action = isRecord(params.action) ? params.action : {};
    const target = str(params.targetItemId);
    if (action.type !== 'command' || !target) return;
    const ctx = route(method, params);
    if (!ctx) return;
    const rec = items.get(codexIds.item(ctx.thread, target));
    if (!rec || rec.snap.tool_kind !== 'command' || FINAL_ITEM.has(rec.snap.status)) return;
    if (method === 'item/autoApprovalReview/started') {
      rec.meta.reviewing = true;
      return;
    }
    const status = isRecord(params.review) ? str(params.review.status) : '';
    if (status === 'approved') {
      rec.meta.reviewing = false;
      return;
    }
    const end = REVIEW_END[status];
    if (!end) return;
    rec.meta.reviewing = false;
    finish(rec, end, isoFromMs(params.completedAtMs) || nowIso());
    settle(rec);
  }

  function onCommandOutput(params) {
    const ctx = route('item/commandExecution/outputDelta', params);
    if (!ctx) return;
    const itemId = codexIds.item(ctx.thread, str(params.itemId));
    const rec = items.get(itemId);
    if (!rec || FINAL_ITEM.has(rec.snap.status)) return;
    rec.meta.output = (rec.meta.output || '') + str(params.delta);
    // Bounded while it runs: only the first `maxOutput` bytes are ever shown.
    if (rec.meta.output.length > maxOutput * 2) rec.meta.output = rec.meta.output.slice(0, maxOutput * 2);
    if (!outputTimers.has(itemId)) outputTimers.set(itemId, clock.setTimeout(() => flushOutput(itemId), OUTPUT_FLUSH_MS));
  }

  function fileChangeItems(ctx, item, done, startedAt, completedAt) {
    applyChanges(ctx, item.id, Array.isArray(item.changes) ? item.changes : [], done ? item.status : null, startedAt, completedAt);
  }

  /** One `file_change` call per file, in the order Codex first named each path. */
  function applyChanges(ctx, nativeItemId, changes, nativeStatus, startedAt, completedAt) {
    const baseId = codexIds.item(ctx.thread, nativeItemId);
    const order = (items.get(baseId) && items.get(baseId).meta.paths) || [];
    for (const change of changes) {
      if (!isRecord(change)) continue;
      const path = str(change.path);
      let n = order.indexOf(path);
      if (n === -1) { order.push(path); n = order.length - 1; }
      const itemId = codexIds.file(ctx.thread, nativeItemId, n);
      const rec = itemRec(ctx, itemId, 'tool_call', 'running', startedAt);
      if (n === 0) rec.meta.paths = order;
      const { input, result } = fileChangeOf(change);
      const update = toolChanges(rec, 'apply_patch', 'file_change', input);
      if (nativeStatus) {
        const status = CALL_STATUS[nativeStatus] || 'completed';
        update.status = status;
        update.is_error = status === 'failed' || status === 'cancelled';
        update.completed_at = completedAt || nowIso();
      }
      put(rec, withResult(rec, update, result));
    }
    // A file named before but not in the final list keeps the item's last status.
    if (nativeStatus) {
      for (let n = 0; n < order.length; n += 1) {
        const rec = items.get(codexIds.file(ctx.thread, nativeItemId, n));
        if (rec && !FINAL_ITEM.has(rec.snap.status)) {
          finish(rec, CALL_STATUS[nativeStatus] || 'completed', completedAt);
        }
      }
    }
  }

  function onPatchUpdated(params) {
    const ctx = route('item/fileChange/patchUpdated', params);
    if (!ctx) return;
    applyChanges(ctx, str(params.itemId), Array.isArray(params.changes) ? params.changes : [], null);
  }

  function mcpItem(ctx, itemId, item, done, startedAt, completedAt) {
    const rec = itemRec(ctx, itemId, 'tool_call', 'running', startedAt);
    const args = isRecord(item.arguments) ? item.arguments : item.arguments === undefined || item.arguments === null ? {} : { arguments: item.arguments };
    const changes = toolChanges(rec, `mcp__${str(item.server)}__${str(item.tool)}`, 'mcp', args);
    if (done) {
      dropProgress(itemId);
      const status = CALL_STATUS[item.status] || 'completed';
      const error = isRecord(item.error) ? str(item.error.message) : '';
      const text = error || (isRecord(item.result) ? contentText(item.result.content) : '');
      const out = capOutputText(text, maxOutput);
      Object.assign(changes, {
        status, output_text: out.text, output_truncated: out.truncated || undefined,
        is_error: status !== 'completed' || !!error, completed_at: completedAt || nowIso(), progress: undefined,
      });
    }
    put(rec, changes);
  }

  /**
   * What a long-running MCP task says it is doing (`item/mcpToolCall/progress`,
   * sent from Codex 0.180.0; crow#1931): the call's `progress`, the newest
   * message in place of the last. Never its `output_text`, which is the
   * result. It ends with the call: at `item/completed`, or with the turn
   * (finish), since an interrupted turn can end before Codex completes the
   * call. One for a call that has ended, or that Crow never saw start, is
   * dropped.
   */
  function onMcpProgress(params) {
    const ctx = route('item/mcpToolCall/progress', params);
    if (!ctx) return;
    const itemId = codexIds.item(ctx.thread, str(params.itemId));
    const rec = items.get(itemId);
    if (!rec || rec.snap.tool_kind !== 'mcp' || FINAL_ITEM.has(rec.snap.status)) return;
    const text = oneLine(str(params.message), MAX_TOOL_PROGRESS_CHARS);
    if (!text) return;
    const pending = pendingProgress.get(itemId);
    if (pending) { pending.text = text; return; }
    const next = { text, timer: null };
    next.timer = clock.setTimeout(() => {
      pendingProgress.delete(itemId);
      if (items.get(itemId) === rec && !FINAL_ITEM.has(rec.snap.status)) put(rec, { progress: next.text });
    }, PROGRESS_FLUSH_MS);
    pendingProgress.set(itemId, next);
  }

  function dynamicItem(ctx, itemId, item, done, startedAt, completedAt) {
    const rec = itemRec(ctx, itemId, 'tool_call', 'running', startedAt);
    const name = item.namespace ? `${str(item.namespace)}__${str(item.tool)}` : str(item.tool);
    const args = isRecord(item.arguments) ? item.arguments : item.arguments == null ? {} : { arguments: item.arguments };
    const changes = toolChanges(rec, name, 'mcp', args);
    if (done) {
      const status = CALL_STATUS[item.status] || 'completed';
      const out = capOutputText(contentText(item.contentItems), maxOutput);
      Object.assign(changes, {
        status, output_text: out.text, output_truncated: out.truncated || undefined,
        is_error: status !== 'completed' || item.success === false, completed_at: completedAt || nowIso(),
      });
    }
    put(rec, changes);
  }

  function webSearchItem(ctx, itemId, item, done, startedAt, completedAt) {
    const rec = itemRec(ctx, itemId, 'tool_call', 'running', startedAt);
    const action = isRecord(item.action) ? item.action : { type: 'search' };
    let input;
    if (action.type === 'openPage') input = { url: str(action.url) };
    else if (action.type === 'findInPage') input = { url: str(action.url), pattern: str(action.pattern) };
    else {
      // Codex starts a search before it has the query: show none until it does.
      const query = str(action.query) || str(item.query) || (Array.isArray(action.queries) ? action.queries.filter((q) => typeof q === 'string').join(' | ') : '');
      input = query ? { query } : {};
    }
    const changes = toolChanges(rec, 'web_search', 'web', input);
    if (!done) { put(rec, changes); return; }
    Object.assign(changes, { status: 'completed', is_error: false, completed_at: completedAt || nowIso() });
    if (action.type !== 'openPage' && action.type !== 'findInPage') {
      const links = (Array.isArray(item.results) ? item.results : [])
        .filter((r) => isRecord(r) && typeof r.url === 'string' && r.url)
        .map((r) => ({ title: str(r.title), url: r.url }));
      withResult(rec, changes, { type: 'web_search', query: input.query || '', links });
    }
    put(rec, changes);
  }

  function simpleTool(ctx, itemId, name, kind, input, done, startedAt, completedAt, extra = {}) {
    const rec = itemRec(ctx, itemId, 'tool_call', 'running', startedAt);
    const changes = { ...toolChanges(rec, name, kind, input), ...extra };
    if (done) Object.assign(changes, { status: 'completed', is_error: false, completed_at: completedAt || nowIso() });
    put(rec, changes);
  }

  /**
   * A multi-agent call. `spawnAgent` is a subagent's `task` call: the
   * threads it names (`receiverThreadIds`) are the subagent's, their items
   * land under it, and its status follows the subagent's state, not the
   * call's, which completes as soon as the subagent is spawned. The other
   * calls (wait, send input, close) are plain calls.
   */
  function collabItem(ctx, itemId, item, done, startedAt, completedAt) {
    const rec = itemRec(ctx, itemId, 'tool_call', 'running', startedAt);
    const tool = str(item.tool);
    const name = COLLAB_TOOL_NAMES[tool] || tool || 'agent';
    const receivers = Array.isArray(item.receiverThreadIds) ? item.receiverThreadIds.filter((t) => typeof t === 'string' && t) : [];
    const states = isRecord(item.agentsStates) ? item.agentsStates : {};
    if (tool !== 'spawnAgent') {
      const changes = toolChanges(rec, name, 'other', {
        ...(receivers.length ? { agents: receivers } : {}), ...(item.prompt ? { prompt: str(item.prompt) } : {}),
      });
      if (done) {
        const status = CALL_STATUS[item.status] || 'completed';
        const message = receivers.map((t) => (isRecord(states[t]) ? str(states[t].message) : '')).filter(Boolean).join('\n\n');
        const out = capOutputText(message, maxOutput);
        Object.assign(changes, { status, is_error: status === 'failed', output_text: out.text, output_truncated: out.truncated || undefined, completed_at: completedAt || nowIso() });
      }
      put(rec, changes);
      for (const t of receivers) agentState(t, states[t]);
      return;
    }
    const input = { description: promptTitle(item.prompt), prompt: str(item.prompt) };
    if (typeof item.model === 'string' && item.model) input.model = item.model;
    const changes = toolChanges(rec, name, 'task', input);
    const callStatus = CALL_STATUS[item.status] || (done ? 'completed' : 'running');
    for (const t of receivers) {
      if (!children.has(t)) {
        rec.meta.childThread = t;
        addChild(t, { taskItemId: itemId, active: false });
      }
    }
    const state = receivers.length && isRecord(states[receivers[0]]) ? states[receivers[0]] : null;
    let status = 'running';
    if (callStatus === 'failed' || callStatus === 'cancelled' || callStatus === 'interrupted') status = callStatus;
    else if (state && AGENT_STATUS[state.status]) status = AGENT_STATUS[state.status];
    else if (callStatus === 'completed' && !receivers.length) status = 'completed';
    changes.status = status;
    if (FINAL_ITEM.has(status)) {
      changes.completed_at = completedAt || nowIso();
      changes.is_error = status === 'failed';
      const message = state ? str(state.message) : '';
      if (message) {
        const out = capOutputText(message, maxOutput);
        changes.output_text = out.text;
        changes.output_truncated = out.truncated || undefined;
      }
    }
    put(rec, changes);
    // Frames that came before the call named the thread.
    for (const t of receivers) release(`thread:${t}`);
  }

  /** What a later call (wait, close) says of a subagent, on its task call. */
  function agentState(thread, state) {
    const child = children.get(thread);
    if (!child || !isRecord(state) || !AGENT_STATUS[state.status]) return;
    const status = AGENT_STATUS[state.status];
    const extra = {};
    if (FINAL_ITEM.has(status) && str(state.message)) {
      const out = capOutputText(str(state.message), maxOutput);
      extra.output_text = out.text;
      extra.output_truncated = out.truncated || undefined;
      extra.is_error = status === 'failed';
    }
    setTaskStatus(child.taskItemId, status, extra);
  }

  /**
   * What a subagent did, as Codex's multi-agent tools (`spawn_agent`,
   * `wait_agent`, …) report it: no `spawnAgent` call, but a `started`
   * activity whose id is the spawning call's. That activity is the
   * subagent's `task` call, as `spawnAgent` is; later activities (a
   * message, its end) move that call's status. Codex completes the
   * `started` item at once: the task runs until the subagent ends.
   */
  function subAgentActivity(ctx, itemId, item, startedAt) {
    const thread = str(item.agentThreadId);
    let child = children.get(thread);
    if (!child && item.kind === 'started' && thread) {
      const rec = itemRec(ctx, itemId, 'tool_call', 'running', startedAt);
      const path = str(item.agentPath);
      const input = { description: path.split('/').filter(Boolean).pop() || 'subagent' };
      if (path) input.agent_path = path;
      if (typeof item.model === 'string' && item.model) input.model = item.model;
      // A `spawnAgent` call that already holds this id keeps its name and input.
      put(rec, rec.snap.tool_name ? { status: 'running' } : { ...toolChanges(rec, 'spawn_agent', 'task', input), status: 'running' });
      child = { taskItemId: itemId, active: false };
      rec.meta.childThread = thread;
      addChild(thread, child);
      release(`thread:${thread}`);
      return;
    }
    if (!child) return;
    const status = ACTIVITY_STATUS[item.kind];
    if (!status) return;
    setTaskStatus(child.taskItemId, status, childResult(child, status));
  }

  /** A finished subagent's last message, as its task call's output, unless the call has one. */
  function childResult(child, status) {
    const rec = items.get(child.taskItemId);
    if (status !== 'completed' || !child.lastMessage || !rec || rec.snap.output_text) return {};
    const out = capOutputText(child.lastMessage, maxOutput);
    return { output_text: out.text, output_truncated: out.truncated || undefined };
  }

  function onPlan(params) {
    const ctx = route('turn/plan/updated', params);
    // A subagent's own plan isn't the session's (as with Claude's).
    if (!ctx || ctx.child) return;
    const itemId = codexIds.todoList(ctx.thread, str(params.turnId));
    const todos = codexTodos(params.plan);
    if (lastTodoId && lastTodoId !== itemId) {
      const previous = items.get(lastTodoId);
      if (previous) forgetItem(previous);
    }
    lastTodoId = itemId;
    const rec = itemRec(ctx, itemId, 'todo_list', 'running');
    const allDone = todos.length > 0 && todos.every((t) => t.status === 'completed');
    put(rec, { todos, status: allDone ? 'completed' : 'running', completed_at: allDone ? (rec.snap.completed_at || nowIso()) : undefined });
  }

  function compacted(ctx) {
    if (turn && turn.compacted) return;
    if (turn && (!ctx || !ctx.child)) turn.compacted = true;
    notice('info', 'compacted', 'Codex compacted the conversation to fit its context window.');
  }

  // --- usage ---

  function onTokenUsage(params) {
    if (!threadId) { hold('session', 'thread/tokenUsage/updated', params); return; }
    const thread = str(params.threadId);
    const tokenUsage = isRecord(params.tokenUsage) ? params.tokenUsage : null;
    if (!tokenUsage) return;
    const { delta, total } = usageDelta(baselines.get(thread), tokenUsage);
    baselines.set(thread, total);
    const ownTurn = thread === threadId && turn && turn.nativeId === str(params.turnId);
    // A subagent's tokens count in the turn open while it spends them. Once
    // the turn that launched it has closed, they count in none: a turn's
    // usage is final at turn.completed, and the contract carries usage
    // outside a turn only as a background task's `task_usage`, which a
    // Codex subagent (a task call) isn't. Claude's turn usage likewise sums
    // only the results that come while the turn is open.
    const childTurn = thread !== threadId && children.has(thread) && turn;
    if (ownTurn || childTurn) {
      for (const key of Object.keys(NO_USAGE)) turn.usage[key] += Math.max(0, delta[key] || 0);
    }
    if (thread !== threadId) return;
    const last = breakdown(tokenUsage.last);
    const context = { used_tokens: last.total || last.input + last.output };
    if (Number.isInteger(tokenUsage.modelContextWindow) && tokenUsage.modelContextWindow > 0) {
      context.window_tokens = tokenUsage.modelContextWindow;
    }
    const json = JSON.stringify(context);
    if (json === lastContext) return;
    lastContext = json;
    const payload = { context };
    if (turn) payload.turn_id = turn.id;
    emitEvent('usage.updated', payload);
  }

  function onRateLimits(params) {
    const limits = codexRateLimits(params && params.rateLimits);
    if (!limits.length) return;
    // Codex's update is sparse and each flush re-sends every window seen, so
    // a window carries when Codex reported it: crowd keeps the newest reading
    // of each across sessions (crow#1875), and a re-sent one isn't newer.
    const at = nowIso();
    for (const limit of limits) {
      limit.observed_at = at;
      rateLimits.delete(limit.window);
      rateLimits.set(limit.window, limit);
    }
    rateLimitsDirty = true;
    if (!rateLimitTimer) rateLimitTimer = clock.setTimeout(() => { rateLimitTimer = null; flushRateLimits(); }, COALESCE_MS);
  }

  function flushRateLimits() {
    if (rateLimitTimer) { clock.clearTimeout(rateLimitTimer); rateLimitTimer = null; }
    if (!rateLimitsDirty) return;
    rateLimitsDirty = false;
    const payload = { rate_limits: Array.from(rateLimits.values()).map((r) => ({ ...r })), rate_limits_available: true };
    if (turn) payload.turn_id = turn.id;
    emitEvent('usage.updated', payload);
    for (const limit of rateLimits.values()) {
      if (limit.status !== 'rejected') continue;
      const key = `${limit.window}:${limit.resets_at || ''}`;
      if (announcedLimits.has(key)) continue;
      announcedLimits.add(key);
      const data = { window: limit.window };
      if (limit.resets_at) data.resets_at = limit.resets_at;
      notice('warning', 'usage_limit',
        limit.resets_at ? `Usage limit reached. It resets at ${hhmmUTC(limit.resets_at, clock.now())}.` : 'Usage limit reached.',
        { data });
    }
  }

  // --- errors and notices ---

  function onError(params) {
    const ctx = route('error', params);
    if (!ctx) return;
    const error = isRecord(params.error) ? params.error : {};
    if (params.willRetry === true) {
      const code = codexErrorCode(error.codexErrorInfo);
      const data = code ? { code } : undefined;
      notice('warning', 'api_retry', `Codex is retrying the model request: ${str(error.additionalDetails).trim() || str(error.message) || 'it failed'}`,
        data ? { data, turnId: ctx.turnId } : { turnId: ctx.turnId });
      return;
    }
    // The turn's failure, when `turn/completed` comes without one.
    if (!ctx.child && turn && turn.id === ctx.turnId) turn.error = error;
  }

  /**
   * One notification from Codex. Anything Crow doesn't show is ignored here:
   * the client already logged a method it doesn't know.
   */
  function notification(method, params) {
    const p = isRecord(params) ? params : {};
    switch (method) {
      case 'thread/started': return threadStarted(p);
      case 'turn/started': return onTurnStarted(p);
      case 'turn/completed': return onTurnCompleted(p);
      case 'item/started': case 'item/completed': return onItem(method, p);
      case 'item/agentMessage/delta': case 'item/plan/delta': return onTextDelta(p);
      case 'item/reasoning/summaryTextDelta': case 'item/reasoning/textDelta': return onReasoningDelta(method, p);
      case 'item/commandExecution/outputDelta': return onCommandOutput(p);
      case 'item/autoApprovalReview/started': case 'item/autoApprovalReview/completed': return onReview(method, p);
      case 'item/fileChange/patchUpdated': return onPatchUpdated(p);
      case 'item/mcpToolCall/progress': return onMcpProgress(p);
      case 'turn/plan/updated': return onPlan(p);
      case 'thread/tokenUsage/updated': return onTokenUsage(p);
      case 'account/rateLimits/updated': return onRateLimits(p);
      case 'error': return onError(p);
      case 'thread/compacted': {
        if (p.threadId !== threadId) return undefined;
        return compacted(null);
      }
      case 'model/rerouted':
        if (p.threadId !== threadId) return undefined;
        if (typeof p.toModel === 'string' && p.toModel) model = p.toModel;
        return notice('info', 'model_rerouted', `Codex moved this turn from ${str(p.fromModel)} to ${str(p.toModel)}.`,
          { data: { from: str(p.fromModel), to: str(p.toModel), reason: str(p.reason) } });
      case 'warning':
        // Before a thread is known (a load's warning), it is the session's.
        if (p.threadId && threadId && p.threadId !== threadId) return undefined;
        return notice('warning', 'codex_warning', str(p.message) || 'Codex reported a warning.');
      case 'configWarning':
        return notice('warning', 'config_warning', [str(p.summary), str(p.details)].filter(Boolean).join(': ') || 'Codex reported a problem with its config.',
          p.path ? { data: { path: str(p.path) } } : {});
      case 'deprecationNotice':
        return notice('info', 'deprecation', [str(p.summary), str(p.details)].filter(Boolean).join(': '));
      case 'mcpServer/startupStatus/updated':
        if (p.status !== 'failed') return undefined;
        return notice('warning', 'mcp_server_failed', `The MCP server ${str(p.name)} didn't start${p.error ? `: ${str(p.error)}` : '.'}`,
          { data: { server: str(p.name) } });
      default:
        return undefined;
    }
  }

  // --- the bridge's side ---

  /** The thread is loaded: `session.started`, and what waited for it. */
  /**
   * Codex loaded `id`. With `announce` (a resumed thread), `session.started`
   * goes out now. Without it (a new thread), it waits for announceSession:
   * Codex writes nothing for a thread until its first turn, so its id is
   * no conversation to resume yet, and crowd stores the one it is told.
   * Frames are routed by the id either way.
   */
  function sessionStartedEvent({ threadId: id, model: m, permissionMode: mode, cwd, harnessVersion }, { announce = true } = {}) {
    threadId = id;
    model = m || null;
    permissionMode = mode || null;
    const payload = { conversation_id: id, harness: CODEX_HARNESS, capabilities: CODEX_CAPABILITIES };
    if (model) payload.model = model;
    if (permissionMode) payload.permission_mode = permissionMode;
    if (cwd) payload.cwd = cwd;
    if (harnessVersion) payload.harness_version = harnessVersion;
    unannounced = payload;
    if (announce) announceSession();
    release('session');
  }

  /**
   * The loaded thread runs a turn (Codex's `turn/started`, or its answer to
   * `turn/start`): `session.started` names it, then what waited for it goes out.
   */
  function announceSession() {
    if (!unannounced) return;
    const payload = unannounced;
    unannounced = null;
    announcedThread = payload.conversation_id;
    // A new app-server on the same thread (after a force stop) says nothing new.
    const json = JSON.stringify(payload);
    if (json !== lastStarted) {
      lastStarted = json;
      stamp('session.started', payload);
    }
    sessionStarted = true;
    flushHeld();
  }

  /**
   * Send what waited for `session.started`. Also when none is coming for
   * it: a first turn that never started, or the end, shows without one, as
   * Claude's does when its query ends before its init. What comes after
   * still waits for the thread's announcement.
   */
  function flushHeld() {
    while (heldEvents.length) stamp(...heldEvents.shift());
  }

  /**
   * A message Crow sent. Its user item goes out when the turn that runs it
   * starts. A message that waits shows at once as pending: in the running
   * turn, or with none running (another message is loading Codex, or
   * waiting for its turn to open) under the turn named by its command id,
   * as Claude's waiting message is under its own. It moves to its own turn
   * when that starts, so every accepted message is on the timeline.
   */
  function userMessage({ commandId, text, images, delivery, wait }) {
    const message = {
      commandId, itemId: codexIds.item(threadId, commandId), text, images, delivery,
      startedAt: nowIso(), turnId: null,
    };
    messages.set(commandId, message);
    if (messages.size > 512) messages.delete(messages.keys().next().value);
    if (wait) put(pendingItem(message, turn ? turn.id : codexIds.turn(commandId)));
    return message;
  }

  function pendingItem(message, turnId) {
    return newItem({
      item_id: message.itemId, turn_id: turnId, kind: 'user_message', status: 'pending',
      started_at: message.startedAt, text: message.text,
      images: message.images && message.images.length ? message.images : undefined, delivery: message.delivery,
    });
  }

  /** The bridge sends `turn/start` for `message`: the next turn Codex starts is its. */
  function expectTurn(message) { expecting = message; }

  // --- earlier turns, read back (crow#1874) ---

  /**
   * An earlier turn read back from Codex (`thread/turns/list`) opens, already at
   * its final `status`, with `message` (a userMessage made with
   * `delivery: 'start'`) as its user item when one opened it. Its items
   * follow as `item/completed` notifications, and importedTurnEnded closes
   * it. Only an `imported` translator takes these.
   */
  function importedTurnStarted({ nativeTurnId, status = 'completed', message = null }) {
    if (!imported) throw new Error('importedTurnStarted needs an imported translator');
    if (turn) closeTurn('interrupted');
    importedStatus = status;
    announceSession();
    openTurn(nativeTurnId, message);
  }

  /** The read-back turn ends: Codex's own status, duration and error, as `turn/completed` gives them. */
  function importedTurnEnded({ status = 'completed', durationMs, error } = {}) {
    if (!turn) return;
    const duration = Number.isFinite(durationMs) && durationMs >= 0 ? durationMs : undefined;
    if (status === 'failed') {
      closeTurn('failed', classifyCodexError(isRecord(error) ? error : { message: 'Codex reported the turn failed.' }), duration);
    } else {
      closeTurn(status === 'interrupted' ? 'interrupted' : 'completed', undefined, duration);
    }
  }

  /** `turn/start` answered: open its turn, unless `turn/started` already did. */
  function turnStarted(nativeId, message) {
    announceSession();
    if (turn && turn.nativeId === nativeId) return;
    if (closedTurns.has(nativeId)) return;
    openTurn(nativeId, message);
  }

  /**
   * `turn/start` failed, or the app-server it needed didn't load: the
   * message never ran. It gets a turn of its own that fails at once, named
   * by its command id (Codex made none), so the timeline shows the message
   * and why it didn't run.
   */
  function turnStartFailed(message, why) {
    if (expecting === message) expecting = null;
    const failure = { class: 'unknown', message: oneLine(why) || "Codex didn't start the turn.", code: 'turn_start_failed' };
    if (!turn) {
      openTurn(message.commandId, message);
      closeTurn('failed', failure, 0);
      // A new thread's first turn: no session.started comes for it, and the failure shows anyway.
      flushHeld();
      return;
    }
    // A turn Codex runs by itself is open: the message fails inside it.
    let rec = items.get(message.itemId);
    if (!rec) {
      rec = newItem({
        item_id: message.itemId, turn_id: turn.id, kind: 'user_message', status: 'failed',
        started_at: message.startedAt, text: message.text,
        images: message.images && message.images.length ? message.images : undefined, delivery: message.delivery,
      });
    }
    put(rec, { status: 'failed', completed_at: nowIso() });
    notice('error', 'turn_start_failed', `Codex didn't start the turn: ${failure.message}`);
    forgetItem(rec);
    slimMessage(message);
  }

  /**
   * A message withdrawn before it ran (the runner stopped, or Codex died):
   * its item ends cancelled, shown now if it wasn't yet. One whose turn
   * started ends with that turn.
   */
  function messageCancelled(message) {
    messages.delete(message.commandId);
    if (expecting === message) expecting = null;
    if (message.turnId) return;
    const rec = items.get(message.itemId) || pendingItem(message, codexIds.turn(message.commandId));
    put(rec, { status: 'cancelled', completed_at: nowIso() });
    forgetItem(rec);
  }

  /** The operator asked to interrupt the open turn. */
  function interruptRequested() { if (turn) turn.interruptRequested = true; }

  /**
   * The app-server is gone with the turn still open: it ends `interrupted`
   * when the operator force-stopped it, else `failed` with `transport_error`
   * naming why, so a crash is never read as the operator's own action.
   */
  function appServerGone({ forced, message }) {
    expecting = null;
    if (turn) {
      if (forced) closeTurn('interrupted', undefined, undefined, { processGone: true });
      else {
        closeTurn('failed', {
          class: 'transport_error', message: oneLine(message) || 'Codex exited during the turn.',
          code: 'app_server_exited', retryable: true,
        }, undefined, { processGone: true });
      }
    }
    // Nothing is left to answer what Codex asked.
    for (const id of Array.from(requests.keys())) cancelRequest(id);
    // Subagents died with it: their calls and items end, and so do held frames.
    const at = nowIso();
    for (const rec of Array.from(items.values())) {
      if (FINAL_ITEM.has(rec.snap.status) || rec.snap.kind === 'todo_list' || rec.snap.kind === 'user_message') continue;
      if (rec.snap.text || rec.emitted !== null || rec.snap.kind === 'tool_call') finish(rec, 'interrupted', at);
      settle(rec);
      if (!FINAL_ITEM.has(rec.snap.status)) forgetItem(rec);
    }
    for (const child of children.values()) child.active = false;
    for (const key of Array.from(held.keys())) if (key !== 'session') held.delete(key);
    // A new thread's first turn that ended with its app-server: shown, though no session.started comes.
    flushHeld();
  }

  /** Codex took a steer into the open turn: its user item is the turn's, and done. */
  function steerTaken(message) {
    message.turnId = turn.id;
    const rec = items.get(message.itemId) || pendingItem(message, turn.id);
    turn.items.add(message.itemId);
    put(rec, { turn_id: turn.id, status: 'completed', completed_at: nowIso() });
    slimMessage(message);
  }

  /**
   * A steer Codex didn't take before its turn ended (or `turn/steer` failed):
   * it waits as a queued message for a turn of its own, under the turn its
   * command id names until that one starts (as userMessage's waiting message).
   */
  function steerRequeued(message) {
    message.delivery = 'queue';
    const rec = items.get(message.itemId) || pendingItem(message, codexIds.turn(message.commandId));
    put(rec, { delivery: 'queue', status: 'pending', turn_id: codexIds.turn(message.commandId) });
  }

  // --- requests ---

  /**
   * The native id of the MCP call an elicitation is about: the latest call of
   * `server` (and `tool`, when named) still running in `thread`, or null.
   */
  function mcpCallOf(thread, mcp) {
    const prefix = codexIds.item(thread, '');
    const name = mcp.tool ? `mcp__${mcp.server}__${mcp.tool}` : null;
    let found = null;
    for (const rec of items.values()) {
      if (rec.meta.thread !== thread || rec.snap.tool_kind !== 'mcp' || FINAL_ITEM.has(rec.snap.status)) continue;
      const tool = str(rec.snap.tool_name);
      if (name ? tool !== name : !tool.startsWith(`mcp__${mcp.server}__`)) continue;
      if (rec.snap.item_id.startsWith(prefix)) found = rec.snap.item_id.slice(prefix.length);
    }
    return found;
  }

  /**
   * The turn a request is in: the main thread's own (opened now when Codex
   * asks before its `turn/started` came), a subagent's call's, else the open
   * or the latest one.
   */
  function requestTurn(thread, nativeTurnId) {
    const ctx = thread ? contextOf(thread) : null;
    if (ctx && !ctx.child && nativeTurnId) {
      if (turn && turn.nativeId === nativeTurnId) return turn.id;
      if (closedTurns.has(nativeTurnId)) return codexIds.turn(nativeTurnId);
      announceSession();
      const opened = openTurn(nativeTurnId, expecting);
      return opened ? opened.id : codexIds.turn(nativeTurnId);
    }
    if (ctx && ctx.child && (turn || lastTurnId)) return turnIdFor(ctx, nativeTurnId || '');
    return (turn && turn.id) || lastTurnId || codexIds.turn(nativeTurnId || thread || 'session');
  }

  /** The rows a call's request holds up: its item, and each other file of a file change. */
  function requestItems(thread, nativeItemId) {
    const base = items.get(codexIds.item(thread, nativeItemId));
    if (!base) return [];
    const ids = [base.snap.item_id];
    const paths = base.meta.paths || [];
    for (let n = 1; n < paths.length; n += 1) {
      if (items.has(codexIds.file(thread, nativeItemId, n))) ids.push(codexIds.file(thread, nativeItemId, n));
    }
    return ids;
  }

  /**
   * Codex asks (codex-requests.mjs `describeCodexRequest`): the call it holds
   * up waits, and `request.opened` goes out. Returns the request snapshot.
   */
  function requestOpened(desc) {
    const thread = desc.thread || threadId;
    const turnId = requestTurn(thread, desc.nativeTurnId);
    const nativeItem = desc.nativeItemId || (desc.mcp ? mcpCallOf(thread, desc.mcp) : null);
    const anchor = nativeItem || desc.nativeTurnId || (desc.mcp ? `mcp-${desc.mcp.server}` : 'request');
    let requestId = codexIds.request(thread, anchor, desc.approvalId);
    for (let n = 2; requests.has(requestId); n += 1) requestId = `${codexIds.request(thread, anchor, desc.approvalId)}.${n}`;
    const itemIds = nativeItem ? requestItems(thread, nativeItem) : [];
    const req = {
      request_id: requestId, turn_id: turnId, kind: desc.kind, status: 'pending',
      response_capability: { type: 'live', supports_feedback: desc.supportsFeedback === true }, created_at: nowIso(),
    };
    if (itemIds.length) req.item_id = itemIds[0];
    // An elicitation is about the MCP call it holds up: it is named as that call is.
    const call = desc.mcp && itemIds.length ? items.get(itemIds[0]) : null;
    const toolName = (call && call.snap.tool_name) || desc.toolName;
    if (toolName) req.tool_name = toolName;
    if (desc.reason) req.reason = desc.reason;
    if (desc.command) req.command = desc.command;
    if (desc.cwd) req.cwd = desc.cwd;
    if (desc.blockedPath) req.blocked_path = desc.blockedPath;
    if (desc.offered) req.offered_decisions = [...desc.offered];
    if (desc.questions) req.questions = desc.questions.map((q) => ({ ...q, options: q.options.map((o) => ({ ...o })) }));
    const held = [];
    if (desc.waitItem) {
      for (const id of itemIds) {
        const rec = items.get(id);
        if (!rec || FINAL_ITEM.has(rec.snap.status)) continue;
        put(rec, { status: 'waiting' });
        held.push(id);
      }
    }
    // One that names no turn (a legacy approval, an elicitation) belongs to its
    // thread's running turn, the main thread's open one or a subagent's, and ends with it.
    const ctx = contextOf(thread);
    const nativeTurnId = desc.nativeTurnId
      || (ctx && ctx.child ? ctx.child.nativeTurnId || null : ctx && turn ? turn.nativeId : null);
    requests.set(requestId, { req, thread, nativeTurnId, itemIds: held });
    emitEvent('request.opened', { ...req });
    return { ...req };
  }

  /**
   * A request is settled: answered (`resolved`), or `cancelled`. An accepted
   * call runs again; one declined or cancelled waits for Codex to end it, or
   * for its turn's end to (finish). Returns whether it was pending.
   */
  function requestResolved(requestId, { status, decision, feedback, answers } = {}) {
    const entry = requests.get(requestId);
    if (!entry) return false;
    requests.delete(requestId);
    const { req } = entry;
    req.status = status;
    req.resolved_at = nowIso();
    if (decision) req.decision = decision;
    if (feedback) req.feedback = feedback;
    if (answers) req.answers = answers;
    emitEvent('request.resolved', { ...req });
    if (status === 'resolved' && (answers || decision === 'accept' || decision === 'accept_for_session')) {
      for (const id of entry.itemIds) {
        const rec = items.get(id);
        if (rec && rec.snap.status === 'waiting') put(rec, { status: 'running' });
      }
    }
    return true;
  }

  /** Cancel a pending request: the bridge stops waiting for its answer. */
  function cancelRequest(requestId) {
    if (requestResolved(requestId, { status: 'cancelled' })) onRequestCancelled(requestId);
  }

  /** What `thread`'s turn `nativeTurnId` asked, now that it has ended. */
  function cancelRequestsOf(thread, nativeTurnId) {
    for (const [id, entry] of Array.from(requests)) {
      if (entry.thread === thread && entry.nativeTurnId === nativeTurnId) cancelRequest(id);
    }
  }

  return {
    notification,
    sessionStarted: sessionStartedEvent,
    announceSession,
    userMessage,
    expectTurn,
    importedTurnStarted,
    importedTurnEnded,
    turnStarted,
    turnStartFailed,
    messageCancelled,
    interruptRequested,
    appServerGone,
    notice,
    flushAll,
    requestOpened,
    requestResolved,
    steerRequeued,
    /** A pending request's snapshot, or null. */
    request(requestId) {
      const entry = requests.get(requestId);
      return entry ? { ...entry.req } : null;
    },
    /**
     * The turn a pending request came from, as `turn/interrupt` names it:
     * `{threadId, turnId, main}` (`main`: the session's own thread), or null.
     */
    requestScope(requestId) {
      const entry = requests.get(requestId);
      return entry ? { threadId: entry.thread, turnId: entry.nativeTurnId, main: entry.thread === threadId } : null;
    },
    sessionEnded(reason, exitCode) {
      flushHeld();
      const payload = { reason };
      if (Number.isInteger(exitCode)) payload.exit_code = exitCode;
      stamp('session.ended', payload);
    },
    get openTurnId() { return turn ? turn.id : null; },
    get openNativeTurnId() { return turn ? turn.nativeId : null; },
    /** Whether the operator interrupted the open turn. */
    get interruptRequestedNow() { return !!(turn && turn.interruptRequested); },
    /**
     * The subagent turns running for the open turn, as `turn/interrupt`'s
     * `{threadId, turnId}`: subagents its calls launched, or whose turn
     * started while it was open (a follow-up woke them). One that outlived an
     * earlier turn is background work, which Stop leaves running.
     */
    get subagentTurns() {
      if (!turn) return [];
      const out = [];
      for (const [thread, child] of children) {
        if (!child.active || !child.nativeTurnId) continue;
        const rec = items.get(child.taskItemId);
        if (child.mainTurnId === turn.id || (rec && rec.snap.turn_id === turn.id)) out.push({ threadId: thread, turnId: child.nativeTurnId });
      }
      return out;
    },
    get pendingRequestIds() { return Array.from(requests.keys()); },
    get conversationId() { return threadId; },
    get model() { return model; },
    get permissionMode() { return permissionMode; },
    get hasStarted() { return sessionStarted; },
    /** The thread `session.started` named, once it ran a turn: the one crowd resumes. */
    get announcedThread() { return announcedThread; },
    /**
     * Work still going on after its turn (becomeTask): a subagent at any
     * depth, or a command still running. The welcome's `live_tasks`, and
     * what crowd's idle reaper and the runner's idle stop wait for.
     */
    get liveTasks() { return Array.from(liveTasks.values()); },
    get waitingMessages() { return 0; },
    /** What the translator still holds, for leak tests. */
    get held() {
      let frames = 0;
      for (const list of held.values()) frames += list.length;
      let messageBytes = 0;
      for (const m of messages.values()) messageBytes += JSON.stringify(m).length;
      return { items: items.size, heldKeys: held.size, heldFrames: frames, coalescing: coalescing.size, progress: pendingProgress.size, messages: messages.size, messageBytes, requests: requests.size };
    },
  };
}
