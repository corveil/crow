// The canonical translator: Claude Agent SDK messages to Crow's runtime event
// contract (ADR 0035, crow#1613; this file is crow#1617).
//
// `createRuntimeTranslator` keeps the state one runner needs to turn the
// SDK's frames into typed events: the open turn, item snapshots with derived
// ids, streaming text, subagent threads, task lists, background tasks, usage
// and rate limits.
// It emits whole envelopes (`v`, `session_id`, `runner_seq`, `at`, `type`,
// `payload`) and nothing past this file knows an SDK message type.
//
// The bridge (`createCanonicalBridge` in bridge.mjs) owns the query, the
// commands from crowd and the deferred approvals; it calls in here for every
// frame and every change it makes.
//
// The contract is strict for producers: the Swift types in
// Packages/CrowCore/Sources/CrowCore/AgentRuntime/ and
// Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/schema.json. The
// Node tests validate every event this file emits against that schema.
//
// Only Node built-ins: scripts/build-agent-runtime.sh imports bridge.mjs (and
// so this file) with plain `node` to read PROTOCOL_VERSION.

import { createHash } from 'node:crypto';
import { COMPONENT_TOOL_NAME, checkComponent } from './components.mjs';
import { imageRefs } from './image-files.mjs';

/** The runtime event contract's version, `v` on every event. Equals bridge.mjs `PROTOCOL_VERSION` (tested). */
export const CONTRACT_VERSION = 1;
/** The harness this translator produces events for. */
export const HARNESS = 'claude';
/** Every harness the contract knows: `AgentRuntimeHarness.knownCases`, and schema.json's `harness` (tested). */
export const HARNESSES = Object.freeze(['claude', 'codex', 'opencode', 'grok', 'antigravity']);

/** `AgentRuntimeLimits` in CrowCore. */
export const MAX_TOOL_INPUT_BYTES = 1_048_576;
export const MAX_TOOL_OUTPUT_TEXT_BYTES = 262_144;
export const MAX_TOOL_RESULT_BYTES = 262_144;
// A tool call's item goes out in one 1 MiB frame. Its `result` gets only what
// the rest of the item leaves below this, so adding it never pushes an item
// over; the gap is room for the event around the item.
export const MAX_TOOL_ITEM_BYTES = 917_504;
/** Most characters of a running call's `progress` (`AgentRuntimeLimits.maxToolProgressCharacters`). */
export const MAX_TOOL_PROGRESS_CHARS = 1_000;

/** Text and thinking are flushed at most once per item per this many ms. */
export const COALESCE_MS = 50;
/** A model request that stays silent this long fails the turn as stalled. */
export const STALL_MS = 10 * 60 * 1000;
/** Subagent frames that arrive before their task is registered wait here. */
export const MAX_BUFFERED_PARENTS = 64;
export const MAX_BUFFERED_FRAMES = 256;
/**
 * A task that leaves the SDK's live set (`background_tasks_changed`), or
 * that `task_updated` says ended, waits this long for its `task_notification`
 * to say how it ended. The level can arrive before the notification.
 */
export const TASK_END_GRACE_MS = 5000;
/** A turn Claude starts within this long of a task's end, with no turn open between, is that task's wake. */
export const WAKE_WINDOW_MS = 60 * 1000;
/** Ended tasks kept so a late frame finds them, oldest dropped first. */
export const MAX_ENDED_TASKS = 256;
/** Most bytes of a task's `summary`. */
export const MAX_TASK_SUMMARY_BYTES = 4096;
/** Most characters of a suggested next message (`AgentRuntimeSuggestion.maxTextLength`). */
export const MAX_SUGGESTION_CHARS = 4096;

/**
 * `AgentRuntimeCapabilities.claude`: every flag on except plan mode and
 * checkpoints. `components`: the bridge gives Claude the `show_component`
 * tool (crow#1638).
 */
export const CLAUDE_CAPABILITIES = Object.freeze({
  turns: {
    supports_interrupt: true,
    supports_active_steering: true,
    supports_queued_messages: true,
    terminal_status_quality: 'strong',
  },
  streaming: { streams_assistant_text: true, streams_reasoning: true },
  tools: {
    exposes_tool_item_ids: true,
    emits_tool_started: true,
    emits_tool_completed: true,
    emits_tool_output: true,
  },
  approvals: {
    supports_command_approval: true,
    supports_file_read_approval: true,
    supports_file_change_approval: true,
    approval_callbacks_are_live_only: true,
  },
  planning: { emits_todo_list: true, supports_structured_questions: true, emits_proposed_plan: false },
  subagents: { supports_subagents: true, emits_subagent_lifecycle: true },
  input: { images_as_content_blocks: true },
  checkpointing: { supported: false },
  components: { supported: true },
});

/**
 * `AgentRuntimeCapabilities.codex` (crow#1868): Claude's set without
 * file-read approvals (Codex reads inside its sandbox without asking) or
 * components (no `show_component` tool for Codex yet). Queued messages are
 * the runner's: Codex has no queue, so it holds one and starts it with
 * `turn/start` once the running turn completes. The Codex producer
 * (crow#1870, crow#1871) sends these; a value it can't honour is turned off
 * here and in Swift together.
 */
export const CODEX_CAPABILITIES = Object.freeze({
  turns: {
    supports_interrupt: true,
    supports_active_steering: true,
    supports_queued_messages: true,
    terminal_status_quality: 'strong',
  },
  streaming: { streams_assistant_text: true, streams_reasoning: true },
  tools: {
    exposes_tool_item_ids: true,
    emits_tool_started: true,
    emits_tool_completed: true,
    emits_tool_output: true,
  },
  approvals: {
    supports_command_approval: true,
    supports_file_read_approval: false,
    supports_file_change_approval: true,
    approval_callbacks_are_live_only: true,
  },
  planning: { emits_todo_list: true, supports_structured_questions: true, emits_proposed_plan: false },
  subagents: { supports_subagents: true, emits_subagent_lifecycle: true },
  input: { images_as_content_blocks: true },
  checkpointing: { supported: false },
  components: { supported: false },
});

/**
 * `AgentRuntimeCapabilities.opencode` (crow#2036): Claude's set without a todo
 * list (OpenCode's own is off unless its user turns it on, and then shows as
 * any other tool) or components (no `show_component` tool for OpenCode yet).
 * Queued messages are the runner's: only a steer goes to OpenCode's own inbox.
 */
export const OPENCODE_CAPABILITIES = Object.freeze({
  turns: {
    supports_interrupt: true,
    supports_active_steering: true,
    supports_queued_messages: true,
    terminal_status_quality: 'strong',
  },
  streaming: { streams_assistant_text: true, streams_reasoning: true },
  tools: {
    exposes_tool_item_ids: true,
    emits_tool_started: true,
    emits_tool_completed: true,
    emits_tool_output: true,
  },
  approvals: {
    supports_command_approval: true,
    supports_file_read_approval: true,
    supports_file_change_approval: true,
    approval_callbacks_are_live_only: true,
  },
  planning: { emits_todo_list: false, supports_structured_questions: true, emits_proposed_plan: false },
  subagents: { supports_subagents: true, emits_subagent_lifecycle: true },
  input: { images_as_content_blocks: true },
  checkpointing: { supported: false },
  components: { supported: false },
});

/**
 * `AgentRuntimeCapabilities.grok` (crow#2042): OpenCode's set with a todo list
 * (Grok Build sends its own as ACP's plan) and without file-read approvals (it
 * reads without asking). Steering is off for a session once the installed
 * version turns out to have no such request (acp-bridge.mjs).
 */
export const GROK_CAPABILITIES = Object.freeze({
  turns: {
    supports_interrupt: true,
    supports_active_steering: true,
    supports_queued_messages: true,
    terminal_status_quality: 'strong',
  },
  streaming: { streams_assistant_text: true, streams_reasoning: true },
  tools: {
    exposes_tool_item_ids: true,
    emits_tool_started: true,
    emits_tool_completed: true,
    emits_tool_output: true,
  },
  approvals: {
    supports_command_approval: true,
    supports_file_read_approval: false,
    supports_file_change_approval: true,
    approval_callbacks_are_live_only: true,
  },
  planning: { emits_todo_list: true, supports_structured_questions: true, emits_proposed_plan: false },
  subagents: { supports_subagents: true, emits_subagent_lifecycle: true },
  input: { images_as_content_blocks: true },
  checkpointing: { supported: false },
  components: { supported: false },
});

/**
 * `AgentRuntimeCapabilities.antigravity` (crow#2044): what `agy` 1.6.1 and
 * 1.6.5 showed. It names no plan and no thinking, and doesn't say when a
 * subagent ends, or a turn it started by itself: the end of such a turn is a
 * guess (acp-events.mjs), so the status is `weak`.
 */
export const ANTIGRAVITY_CAPABILITIES = Object.freeze({
  turns: {
    supports_interrupt: true,
    supports_active_steering: true,
    supports_queued_messages: true,
    terminal_status_quality: 'weak',
  },
  streaming: { streams_assistant_text: true, streams_reasoning: false },
  tools: {
    exposes_tool_item_ids: true,
    emits_tool_started: true,
    emits_tool_completed: true,
    emits_tool_output: true,
  },
  approvals: {
    supports_command_approval: true,
    supports_file_read_approval: true,
    supports_file_change_approval: true,
    approval_callbacks_are_live_only: true,
  },
  planning: { emits_todo_list: false, supports_structured_questions: true, emits_proposed_plan: false },
  subagents: { supports_subagents: true, emits_subagent_lifecycle: false },
  input: { images_as_content_blocks: true },
  checkpointing: { supported: false },
  components: { supported: false },
});

/** Each known harness's set: `AgentRuntimeCapabilities.known(for:)`. */
export const CAPABILITIES = Object.freeze({ claude: CLAUDE_CAPABILITIES, codex: CODEX_CAPABILITIES, opencode: OPENCODE_CAPABILITIES, grok: GROK_CAPABILITIES, antigravity: ANTIGRAVITY_CAPABILITIES });

/** `AgentRuntimeID`: every id is derived from Claude's own ids, never random. */
export const ids = {
  /** A tool call (its tool use id) or a user message (its uuid). */
  item: (nativeId) => `item:${HARNESS}:${nativeId}`,
  /** One text or thinking block; the index counts every block of the model's message. */
  block: (messageId, blockIndex) => `item:${HARNESS}:${messageId}#${blockIndex}`,
  todoList: (toolUseId) => `item:${HARNESS}:${toolUseId}#todo_list`,
  /** The `component` item a `show_component` call shows (crow#1638). */
  component: (toolUseId) => `item:${HARNESS}:${toolUseId}#component`,
  turn: (userMessageUuid) => `turn:${HARNESS}:${userMessageUuid}`,
  request: (toolUseId) => `request:${HARNESS}:${toolUseId}`,
};

// --- Size caps (AgentRuntimeLimits.cappedToolInput / cappedOutputText) ---

function utf8Width(codePoint) {
  if (codePoint < 0x80) return 1;
  if (codePoint < 0x800) return 2;
  if (codePoint < 0x10000) return 3;
  return 4;
}

/** The longest prefix of `s` of at most `maxBytes` UTF-8 bytes, ending on a code point boundary. */
export function utf8Prefix(s, maxBytes) {
  if (Buffer.byteLength(s, 'utf8') <= maxBytes) return s;
  let bytes = 0;
  let end = 0;
  for (const ch of s) {
    const w = utf8Width(ch.codePointAt(0));
    if (bytes + w > maxBytes) break;
    bytes += w;
    end += ch.length;
  }
  return s.slice(0, end);
}

function compactBytes(value) {
  return Buffer.byteLength(JSON.stringify(value), 'utf8');
}

/** Bytes of `value` as crowd writes it: compact JSON with each `/` escaped. */
export function wireBytes(value) {
  const json = JSON.stringify(value);
  let slashes = 0;
  for (let i = json.indexOf('/'); i !== -1; i = json.indexOf('/', i + 1)) slashes += 1;
  return Buffer.byteLength(json, 'utf8') + slashes;
}

function longestString(value) {
  if (typeof value === 'string') return Buffer.byteLength(value, 'utf8');
  if (Array.isArray(value)) return value.reduce((m, v) => Math.max(m, longestString(v)), 0);
  if (value && typeof value === 'object') return Object.values(value).reduce((m, v) => Math.max(m, longestString(v)), 0);
  return 0;
}

// Every string cut to `limit` bytes, but a string that is the value of a field
// named in `keep` stays whole.
function cutStrings(value, limit, keep) {
  if (typeof value === 'string') return utf8Prefix(value, limit);
  if (Array.isArray(value)) return value.map((v) => cutStrings(v, limit, keep));
  if (value && typeof value === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      out[k] = keep && keep.has(k) && typeof v === 'string' ? v : cutStrings(v, limit, keep);
    }
    return out;
  }
  return value;
}

/**
 * A tool input cut to fit `maxBytes` of compact JSON. It keeps its shape:
 * only string values are cut, every long one to the same largest prefix that
 * makes the whole fit. `input` is undefined when even the structure doesn't fit.
 */
export function capToolInput(input, maxBytes = MAX_TOOL_INPUT_BYTES, keep) {
  if (input === undefined) return { input: undefined, truncated: false };
  if (compactBytes(input) <= maxBytes) return { input, truncated: false };
  if (compactBytes(cutStrings(input, 0, keep)) > maxBytes) return { input: undefined, truncated: true };
  let low = 0;
  let high = longestString(input);
  while (low < high) {
    const mid = Math.floor((low + high + 1) / 2);
    if (compactBytes(cutStrings(input, mid, keep)) <= maxBytes) low = mid;
    else high = mid - 1;
  }
  return { input: cutStrings(input, low, keep), truncated: true };
}

// The fields of a result that name what it is (its type, a path, a query, a
// link's URL): a cut leaves them whole, so a cut result keeps its shape and
// still describes the same thing.
export const WHOLE_RESULT_FIELDS = new Set(['type', 'change', 'file_path', 'edit_mode', 'query', 'url']);

/** A structured result cut like an input, its naming fields left whole. */
export function capToolResult(result, maxBytes = MAX_TOOL_RESULT_BYTES) {
  return capToolInput(result, maxBytes, WHOLE_RESULT_FIELDS);
}

/** Output text cut to its first `maxBytes` UTF-8 bytes. */
export function capOutputText(text, maxBytes = MAX_TOOL_OUTPUT_TEXT_BYTES) {
  const s = String(text == null ? '' : text);
  if (Buffer.byteLength(s, 'utf8') <= maxBytes) return { text: s, truncated: false };
  return { text: utf8Prefix(s, maxBytes), truncated: true };
}

// --- Small helpers ---

/** Tool-result `content` is a string or an array of `{type: text|image}`. */
export function contentText(content) {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  return content.map((b) => {
    if (b && typeof b.text === 'string') return b.text;
    if (b && b.type === 'image') return '[image]';
    return '';
  }).filter(Boolean).join('\n');
}

// --- Structured tool results ---

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function isCount(n) { return Number.isInteger(n) && n >= 0; }

/** One `structuredPatch` hunk in the contract's shape, or null. */
function diffHunk(h) {
  if (!isRecord(h) || !isCount(h.oldStart) || !isCount(h.oldLines) || !isCount(h.newStart) || !isCount(h.newLines)
    || !Array.isArray(h.lines)) return null;
  return {
    old_start: h.oldStart, old_lines: h.oldLines, new_start: h.newStart, new_lines: h.newLines,
    lines: h.lines.filter((l) => typeof l === 'string'),
  };
}

/**
 * A tool's structured result (the SDK's `tool_use_result`) in the contract's
 * own shape (`AgentRuntimeItem.result`), for the tools whose rows draw from
 * it. Only the fields a row uses are kept: an edit's whole original file, its
 * git patch and a write's text (already the input's `content`) stay out.
 * Undefined for any other tool, and for a result that isn't the object the
 * tool reports on success (a failed call's result is its error text).
 */
export function structuredToolResult(name, raw) {
  if (!isRecord(raw)) return undefined;
  switch (name) {
    case 'Bash':
      if (typeof raw.stdout !== 'string' && typeof raw.stderr !== 'string') return undefined;
      return {
        type: 'command',
        // Image data (`isImage`) isn't text to show or keep: it reads as
        // `[image]`, as an image block does in the output text.
        stdout: raw.isImage === true ? '[image]' : typeof raw.stdout === 'string' ? raw.stdout : '',
        stderr: typeof raw.stderr === 'string' ? raw.stderr : '',
        interrupted: raw.interrupted === true,
      };
    case 'Edit': case 'MultiEdit': case 'Write': {
      if (typeof raw.filePath !== 'string' || !Array.isArray(raw.structuredPatch)) return undefined;
      const out = {
        type: 'file_change',
        change: raw.type === 'create' ? 'create' : 'update',
        file_path: raw.filePath,
        hunks: raw.structuredPatch.map(diffHunk).filter(Boolean),
      };
      // Held for review instead of written: the file is unchanged.
      if (raw.staged === true) out.staged = true;
      // An update with no hunks changed nothing only when the old text is known
      // and the same as the new. Otherwise the diff timed out or the file was
      // too large to diff (an Edit always changes something), and the hunks
      // don't describe the change.
      const unchanged = name === 'Write' && typeof raw.originalFile === 'string' && raw.originalFile === raw.content;
      if (out.change === 'update' && !out.hunks.length && !unchanged) out.diff_unavailable = true;
      return out;
    }
    case 'NotebookEdit': {
      if (typeof raw.notebook_path !== 'string' || typeof raw.new_source !== 'string') return undefined;
      const out = { type: 'notebook_edit', file_path: raw.notebook_path, new_source: raw.new_source };
      if (typeof raw.old_source === 'string') out.old_source = raw.old_source;
      if (typeof raw.edit_mode === 'string' && raw.edit_mode) out.edit_mode = raw.edit_mode;
      return out;
    }
    case 'WebSearch': {
      if (!Array.isArray(raw.results)) return undefined;
      const links = [];
      for (const r of raw.results) {
        if (!isRecord(r) || !Array.isArray(r.content)) continue; // a string is the model's commentary
        for (const hit of r.content) {
          if (isRecord(hit) && typeof hit.url === 'string') {
            links.push({ title: typeof hit.title === 'string' ? hit.title : '', url: hit.url });
          }
        }
      }
      return { type: 'web_search', query: typeof raw.query === 'string' ? raw.query : '', links };
    }
    default:
      return undefined;
  }
}

// Leading blank lines and trailing whitespace, which a tool's result text
// trims from the output it reports.
function trimBlank(s) {
  return String(s == null ? '' : s).replace(/^(?:[ \t]*\r?\n)+/, '').replace(/\s+$/, '');
}

/**
 * Whether a command's structured result only repeats its result text: no
 * stderr, not interrupted, and stdout the same text. A reader falls back to
 * the result text, so such a result isn't kept and the output isn't stored
 * twice.
 */
export function commandResultRepeats(result, text) {
  return isRecord(result) && result.type === 'command' && !result.stderr && result.interrupted !== true
    && trimBlank(result.stdout) === trimBlank(text);
}

const TASK_TOOLS = new Set(['Task', 'Agent']);

// Claude Code's own words for a call that never ran, as its transcript keeps
// them: the operator interrupted the turn, or declined or cancelled the call.
const INTERRUPTED_TEXT = '[Request interrupted by user';
const DECLINED_TEXTS = [
  "The user doesn't want to proceed with this tool use",
  "The user doesn't want to take this action right now",
];
// A transcript record's `toolDenialKind` → the item's status. The rest
// (a permission rule, auto mode) blocked the call: a plain failure.
const DENIAL_STATUS = { 'user-rejected': 'cancelled', cancelled: 'cancelled', interrupted: 'interrupted' };

/**
 * How a failed call read back from the transcript ended (crow#1686), or null
 * for a plain failure: `cancelled` when the operator declined or cancelled
 * it, `interrupted` when the operator stopped the turn. Claude Code records
 * it as the record's `toolDenialKind` (set when the record holds one result)
 * and in the result's text. Live, the bridge knows it from the request
 * instead.
 */
export function readBackOutcome(msg, text) {
  const content = msg && msg.message && Array.isArray(msg.message.content) ? msg.message.content : [];
  const results = content.filter((b) => b && b.type === 'tool_result').length;
  const kind = msg && results === 1 && typeof msg.toolDenialKind === 'string' ? msg.toolDenialKind : null;
  if (kind && DENIAL_STATUS[kind]) return DENIAL_STATUS[kind];
  const s = String(text == null ? '' : text);
  if (s.startsWith(INTERRUPTED_TEXT)) return 'interrupted';
  if (DECLINED_TEXTS.some((t) => s.startsWith(t))) return 'cancelled';
  return null;
}

/** What a tool does, so a reader can pick a row without knowing every tool name. */
export function toolKind(name) {
  if (typeof name !== 'string') return 'other';
  if (name.startsWith('mcp__')) return 'mcp';
  switch (name) {
    case 'Bash': case 'BashOutput': case 'KillShell': case 'KillBash': case 'PowerShell': return 'command';
    case 'Read': case 'NotebookRead': return 'file_read';
    case 'Edit': case 'Write': case 'MultiEdit': case 'NotebookEdit': return 'file_change';
    case 'Grep': case 'Glob': case 'LS': return 'search';
    case 'WebFetch': case 'WebSearch': return 'web';
    case 'Task': case 'Agent': return 'task';
    case 'AskUserQuestion': return 'question';
    default: return 'other';
  }
}

/** What a runtime request asks the operator for. */
export function requestKind(name) {
  if (name === 'AskUserQuestion') return 'user_input';
  switch (toolKind(name)) {
    case 'command': return 'command';
    case 'file_read': case 'search': return 'file_read';
    case 'file_change': return 'file_change';
    default: return 'permission';
  }
}

/** AskUserQuestion input → the contract's questions, with ids q1, q2, … in order. */
export function contractQuestions(input) {
  const qs = input && Array.isArray(input.questions) ? input.questions : [];
  return qs.map((q, i) => {
    const out = { id: `q${i + 1}`, question: String((q && q.question) || '') || `Question ${i + 1}`,
      multi_select: !!(q && q.multiSelect), options: [] };
    if (q && typeof q.header === 'string' && q.header) out.header = q.header;
    for (const o of (q && Array.isArray(q.options) ? q.options : [])) {
      const label = String((o && o.label) || '');
      if (!label) continue;
      const opt = { label };
      if (o && typeof o.description === 'string' && o.description) opt.description = o.description;
      out.options.push(opt);
    }
    return out;
  });
}

function iso(ms) {
  return new Date(ms).toISOString();
}

function isoFromEpochSeconds(s) {
  return typeof s === 'number' && Number.isFinite(s) && s > 0 ? new Date(s * 1000).toISOString() : undefined;
}

/**
 * `api_retry`'s `usage_limit` (Agent SDK 0.3.348), set while the retry waits
 * for the account's usage limit to reset: `{rate_limit_type?, resets_at?}`,
 * the reset as an ISO time. Null when it is absent or says nothing usable.
 */
export function apiRetryUsageLimit(u) {
  if (!u || typeof u !== 'object') return null;
  const out = {};
  if (typeof u.rate_limit_type === 'string' && u.rate_limit_type) out.rate_limit_type = u.rate_limit_type;
  const resets = isoFromEpochSeconds(u.resets_at);
  if (resets) out.resets_at = resets;
  return Object.keys(out).length ? out : null;
}

function count(n) {
  return typeof n === 'number' && Number.isFinite(n) && n > 0 ? Math.floor(n) : 0;
}

const SECRET_PATTERNS = [
  // Corveil's credentials: gateway keys, and the crv_ family (machine keys, run and OAuth tokens).
  /sk-citadel-[A-Za-z0-9_-]{8,}/g,
  /crv_[a-z0-9]+_[A-Za-z0-9._-]{16,}/g,
  /sk-ant-[A-Za-z0-9_-]+/g,
  /sk-[A-Za-z0-9]{20,}/g,
  /(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{8,}/gi,
  /(x-api-key|api[_-]?key|authorization|token)(["']?\s*[:=]\s*["']?)[^\s"',}]+/gi,
];

/** `text` with credentials and tokens removed, its whitespace kept. */
export function redactSecrets(text) {
  let s = String(text == null ? '' : text);
  for (const re of SECRET_PATTERNS) {
    s = s.replace(re, (m, a, b) => (b !== undefined && typeof a === 'string' && /[:=]/.test(b) ? a + b + '[redacted]' : '[redacted]'));
  }
  return s;
}

/** One readable line, with credentials and tokens removed, at most `max` characters. */
export function oneLine(text, max = 4096) {
  const s = redactSecrets(String(text == null ? '' : text).replace(/\s+/g, ' ').trim());
  return s.length > max ? s.slice(0, max - 1) + '…' : s;
}

// --- Tasks (crow#1695) ---

// Claude Code's task types. A Monitor that runs a command is a `local_bash`
// task: only its tool call (`Monitor`) tells it from a command.
const TASK_TYPE_KINDS = new Map([
  ['local_bash', 'shell'],
  ['monitor_mcp', 'monitor'], ['monitor_ws', 'monitor'],
  ['local_agent', 'subagent'], ['remote_agent', 'subagent'], ['in_process_teammate', 'subagent'],
  ['local_workflow', 'workflow'],
]);

/** What a task runs (`AgentTaskKind`), from Claude Code's task type and the tool that launched it. */
export function taskKind(taskType, toolName) {
  if (toolName === 'Monitor') return 'monitor';
  if (typeof taskType === 'string' && TASK_TYPE_KINDS.has(taskType)) return TASK_TYPE_KINDS.get(taskType);
  // Claude Code before task types: the launching tool says.
  if (taskType === undefined) {
    if (TASK_TOOLS.has(toolName)) return 'subagent';
    if (toolKind(toolName) === 'command') return 'shell';
  }
  return 'other';
}

const COMMAND_WRAPPERS = new Set(['sudo', 'env', 'time', 'nohup', 'exec', 'command']);

/**
 * The program a shell command runs, by its base name, never its arguments:
 * `swift` for `cd Packages/CrowCore && FOO=1 /usr/bin/swift test`. The same
 * rule as `AgentProjection.programName`.
 */
export function commandProgram(command) {
  for (const segment of String(command == null ? '' : command).split('&&')) {
    let program = null;
    for (const word of segment.split(/[ \t\n]+/).filter(Boolean)) {
      if (word.includes('=') && !word.startsWith('=')) continue; // FOO=bar
      if (COMMAND_WRAPPERS.has(word) || word.startsWith('-')) continue;
      program = word;
      break;
    }
    if (!program) continue;
    const trimmed = program.replace(/^["'()]+|["'()]+$/g, '');
    const base = trimmed.split('/').filter(Boolean).pop() || trimmed;
    if (!base || base === 'cd') continue;
    return base;
  }
  return null;
}

// Claude Code cuts a long description to 1,000 characters and marks the cut.
const CLIP_MARKER = /… \[\+\d+ chars\]$/;

/** Whether a task's description is (the start of) the command it runs: Claude Code's stand-in when the call gave none. */
function isCommandLine(description, command) {
  if (typeof command !== 'string' || !command.trim()) return false;
  const d = String(description || '').trim();
  if (!d) return true;
  if (d === command.trim()) return true;
  const clipped = d.replace(CLIP_MARKER, '');
  return clipped !== d && clipped.length > 0 && command.trim().startsWith(clipped);
}

function nonNegative(n) {
  return typeof n === 'number' && Number.isFinite(n) && n >= 0 ? Math.floor(n) : undefined;
}

/** A task's `usage` in the contract's shape, or undefined when it says nothing. */
function taskUsage(usage, durationMs) {
  const out = {};
  if (usage && typeof usage === 'object') {
    for (const key of ['total_tokens', 'tool_uses', 'duration_ms']) {
      const n = nonNegative(usage[key]);
      if (n !== undefined) out[key] = n;
    }
  }
  if (out.duration_ms === undefined && nonNegative(durationMs) !== undefined) out.duration_ms = nonNegative(durationMs);
  return Object.keys(out).length ? out : undefined;
}

/** A task's final status from `task_notification` or a `task_updated` patch. */
function taskEndStatus(s) {
  if (s === 'completed' || s === 'failed') return s;
  if (s === 'stopped' || s === 'killed') return 'stopped';
  return null;
}

/** The item status a launching tool call takes when its task ends. */
function itemStatusForTask(status) {
  if (status === 'completed' || status === 'failed') return status;
  return 'interrupted';
}

/** Tokens of one turn, added up over every result it took (`turn_usage`). */
export function normalizeTurnUsage(usages) {
  let input = 0; let cacheRead = 0; let cacheCreation = 0; let output = 0; let thinking = 0;
  for (const u of usages) {
    if (!u || typeof u !== 'object') continue;
    input += count(u.input_tokens);
    cacheRead += count(u.cache_read_input_tokens);
    cacheCreation += count(u.cache_creation_input_tokens);
    output += count(u.output_tokens);
    const details = u.output_tokens_details;
    if (details && typeof details === 'object') thinking += count(details.thinking_tokens);
  }
  const usage = { total_input_tokens: input + cacheRead + cacheCreation, output_tokens: output };
  if (cacheRead) usage.cache_read_input_tokens = cacheRead;
  if (cacheCreation) usage.cache_creation_input_tokens = cacheCreation;
  if (thinking) usage.reasoning_output_tokens = Math.min(thinking, output);
  return usage;
}

/** The Anthropic API's error type for an HTTP status, the failure's `code`. */
function apiErrorType(status) {
  switch (status) {
    case 400: return 'invalid_request_error';
    case 401: return 'authentication_error';
    case 403: return 'permission_error';
    case 404: return 'not_found_error';
    case 413: return 'request_too_large';
    case 429: return 'rate_limit_error';
    case 500: return 'api_error';
    case 529: return 'overloaded_error';
    default: return typeof status === 'number' ? `api_error_${status}` : undefined;
  }
}

const AUTH_ERRORS = new Set(['authentication_failed', 'oauth_org_not_allowed', 'account_on_hold',
  'verification_required', 'cloud_credential_error']);
const PROVIDER_ERRORS = new Set(['overloaded', 'server_error', 'max_output_tokens']);
const VALIDATION_ERRORS = new Set(['invalid_request', 'model_not_found']);

/** Why auto mode refused a call unchecked (`permission_denials[].auto_mode_unchecked`), in the failure's words. */
const UNCHECKED_REASONS = {
  no_check_in_session: "its safety check doesn't run in this session",
  no_verdict: 'its safety check gave no verdict',
  nobody_to_ask: 'nobody was there to approve it',
};

/** The `permission_denials` entries auto mode refused without its check (Agent SDK 0.3.337). */
function uncheckedDenials(denials) {
  if (!Array.isArray(denials)) return [];
  return denials.filter((d) => d && typeof d === 'object' && typeof d.auto_mode_unchecked === 'string'
    && d.auto_mode_unchecked);
}

/** A turn that failed because auto mode refused calls it couldn't check: which tools, and why. */
function uncheckedMessage(denials) {
  const tools = Array.from(new Set(denials.map((d) => (typeof d.tool_name === 'string' && d.tool_name) || 'a tool')));
  const reasons = Array.from(new Set(denials.map((d) => d.auto_mode_unchecked)));
  const why = reasons.length === 1 && UNCHECKED_REASONS[reasons[0]] ? `: ${UNCHECKED_REASONS[reasons[0]]}` : '';
  const what = denials.length === 1 ? `one ${tools[0]} call` : `${denials.length} calls (${tools.join(', ')})`;
  return oneLine(`Auto mode refused ${what} without checking ${denials.length === 1 ? 'it' : 'them'}${why}.`);
}

/**
 * `terminal_reason: 'conversation_ended'` (Agent SDK 0.3.357's types): Claude
 * closed the conversation with its EndConversation tool, and Claude Code sends
 * no further request for it. The turn fails with this text whatever `is_error`
 * or a pending interrupt says: read as completed, a job would look done and
 * the next message would go nowhere with no reason given.
 */
const CONVERSATION_ENDED = 'Claude ended this conversation. Start a new session, or send /clear, to continue.';

/**
 * How a `result` ends its turn: `{status, failure?}`. `facts` is what the turn
 * saw before it: an interrupt the operator asked for, a plan limit that
 * blocked it (`blockedResetAt`), and the error a synthetic assistant message
 * carried.
 */
export function classifyResult(result, facts = {}) {
  const r = result || {};
  if (r.terminal_reason === 'conversation_ended') {
    return { status: 'failed', failure: { class: 'unknown', message: CONVERSATION_ENDED, code: 'conversation_ended', retryable: false } };
  }
  if (facts.interruptRequested && r.terminal_reason !== 'completed') return { status: 'interrupted' };
  const status = typeof r.api_error_status === 'number' ? r.api_error_status : null;
  const assistantError = facts.assistantError || null;
  const failed = r.subtype !== 'success' || !!r.is_error;
  if (!failed) return { status: 'completed' };

  const text = (r.subtype === 'success' ? r.result : Array.isArray(r.errors) ? r.errors.join(' ') : '')
    || facts.assistantErrorText || '';
  const unchecked = uncheckedDenials(r.permission_denials);
  let cls = 'unknown';
  let code;
  let retryable;
  let resetAt;
  if (facts.blocked || status === 429 || assistantError === 'rate_limit' || assistantError === 'billing_error') {
    cls = 'usage_limit';
    code = assistantError === 'billing_error' ? 'billing_error' : 'rate_limit_error';
    // A plan limit waits for its reset; a bare 429 may clear on its own.
    retryable = !(facts.blocked || assistantError === 'billing_error');
    if (facts.blocked && facts.blockedResetAt) resetAt = facts.blockedResetAt;
  } else if (status === 401 || status === 403 || AUTH_ERRORS.has(assistantError)) {
    cls = 'permission_error';
    retryable = false;
  } else if (status === 400 || status === 404 || status === 413 || status === 422
    || VALIDATION_ERRORS.has(assistantError)
    || r.terminal_reason === 'prompt_too_long' || r.terminal_reason === 'image_error') {
    cls = 'validation_error';
    retryable = false;
  } else if ((status !== null && status >= 500) || PROVIDER_ERRORS.has(assistantError)
    || r.terminal_reason === 'model_error' || r.terminal_reason === 'api_error') {
    cls = 'provider_error';
    retryable = true;
  } else if (unchecked.length) {
    // Claude Code 2.1.337 ends a turn `is_error: true` when auto mode
    // couldn't check an action it refused; `result` is then Claude's last
    // text, not an error, so the failure says what happened instead.
    cls = 'permission_error';
    code = 'auto_mode_unchecked';
    retryable = false;
  }
  if (code === undefined) {
    code = apiErrorType(status) || (assistantError && assistantError !== 'unknown' ? assistantError : undefined)
      || (r.subtype !== 'success' ? r.subtype : r.terminal_reason) || undefined;
  }
  const fallback = {
    usage_limit: 'Claude usage limit reached.',
    permission_error: 'Claude could not sign in or is not allowed to use this model.',
    validation_error: 'Claude rejected the request.',
    provider_error: 'The Claude API returned an error.',
    unknown: r.subtype === 'error_max_turns' ? 'The turn reached its turn limit.'
      : r.subtype === 'error_max_budget_usd' ? 'The turn reached its budget.' : 'The turn failed.',
  }[cls];
  const message = code === 'auto_mode_unchecked' ? uncheckedMessage(unchecked) : oneLine(text) || fallback;
  const failure = { class: cls, message };
  if (code) failure.code = String(code).slice(0, 128);
  if (retryable !== undefined) failure.retryable = retryable;
  if (resetAt) failure.reset_at = resetAt;
  return { status: 'failed', failure };
}

function rateLimitStatus(s) {
  if (s === 'rejected') return 'rejected';
  if (s === 'allowed_warning') return 'warning';
  return 'allowed';
}

function percent(n) {
  if (typeof n !== 'number' || !Number.isFinite(n)) return undefined;
  return Math.min(100, Math.max(0, Math.round(n * 100) / 100));
}

/** The plan windows the SDK's experimental usage call reports, as the contract's rate limits. */
export function usageResponseRateLimits(response) {
  const limits = response && response.rate_limits;
  if (!response || !response.rate_limits_available || !limits || typeof limits !== 'object') return null;
  const out = [];
  for (const window of ['five_hour', 'seven_day', 'seven_day_opus', 'seven_day_sonnet', 'seven_day_oauth_apps']) {
    const w = limits[window];
    if (!w || typeof w !== 'object') continue;
    const entry = { window, status: 'allowed' };
    // `utilization_precise` (Agent SDK 0.3.335) is the same percentage to one
    // decimal, for display; whether the limit is reached stays `utilization`'s
    // call, since a blocked account can read just under 100 there.
    const whole = percent(w.utilization);
    const used = percent(w.utilization_precise) ?? whole;
    if (used !== undefined) entry.used_percent = used;
    if (whole !== undefined && whole >= 100) entry.status = 'rejected';
    const resets = typeof w.resets_at === 'string' && !Number.isNaN(Date.parse(w.resets_at))
      ? new Date(Date.parse(w.resets_at)).toISOString() : undefined;
    if (resets) entry.resets_at = resets;
    out.push(entry);
  }
  return out;
}

function hhmmUTC(isoString, nowMs) {
  const d = new Date(isoString);
  const hhmm = `${String(d.getUTCHours()).padStart(2, '0')}:${String(d.getUTCMinutes()).padStart(2, '0')} UTC`;
  const sameDay = new Date(nowMs).toISOString().slice(0, 10) === isoString.slice(0, 10);
  return sameDay ? hhmm : `${hhmm} on ${isoString.slice(0, 10)}`;
}

function echoedUuids(msg) {
  if (Array.isArray(msg.user_message_uuids)) return msg.user_message_uuids.filter((u) => typeof u === 'string');
  return typeof msg.user_message_uuid === 'string' ? [msg.user_message_uuid] : [];
}

function hasEchoFields(msg) {
  return Array.isArray(msg.user_message_uuids) || typeof msg.user_message_uuid === 'string';
}

const FINAL_ITEM = new Set(['completed', 'failed', 'cancelled', 'interrupted']);
const ORDERED_EVENTS = new Set(['turn.started', 'turn.completed', 'item.upserted', 'item.delta',
  'request.opened', 'request.resolved', 'task.updated', 'suggestion.updated']);

const realClock = {
  now: () => Date.now(),
  setTimeout: (fn, ms) => setTimeout(fn, ms),
  clearTimeout: (h) => clearTimeout(h),
};

/**
 * @param {object} deps
 * @param {string}   deps.sessionId   The Crow session's UUID.
 * @param {Function} deps.emit        Called with one envelope object per event.
 * @param {object}  [deps.clock]      `{now, setTimeout, clearTimeout}`; tests pass a fake.
 * @param {string}  [deps.sdkVersion] The Agent SDK's version, for `session.started`.
 * @param {object}  [deps.limits]     `{maxToolInputBytes, maxToolOutputTextBytes}` (tests use small caps).
 * @param {number}  [deps.stallMs]
 * @param {Function} [deps.onTurnClosed]   `(turnId) => void`.
 * @param {Function} [deps.withdrawMessages] `(uuids) => void`: ask Claude Code to drop these queued
 *   messages; the bridge calls `messageWithdrawn` for each one it confirms.
 * @param {Function} [deps.onStalled]      `(turnId) => void`: the bridge stops the stalled query.
 * @param {Function} [deps.onConversation] `(conversationId) => void`: the SDK session id to resume.
 * @param {Function} [deps.saveImage]      `({data}) => ref | null`: keeps an image Claude read
 *   (image-files.mjs). Without it, as for turns read back, the item lists none.
 * @param {boolean}  [deps.imported]  A translator for a conversation's earlier turns, read back from
 *   Claude Code's transcript (crow#1686, runtime-history.mjs), not for a live query. Its events go out
 *   at once (no live session comes first), its turns are opened and closed with `importedTurnStarted`
 *   and `importedTurnEnded` and carry `imported: true`, and its `clock` gives each record's own time.
 */
export function createRuntimeTranslator(deps) {
  const {
    sessionId, emit, sdkVersion,
    clock = realClock,
    limits = {},
    stallMs = STALL_MS,
    onTurnClosed = () => {},
    withdrawMessages = () => {},
    onStalled = () => {},
    onConversation = () => {},
    saveImage = () => null,
    imported = false,
  } = deps;
  const maxInput = limits.maxToolInputBytes || MAX_TOOL_INPUT_BYTES;
  const maxOutput = limits.maxToolOutputTextBytes || MAX_TOOL_OUTPUT_TEXT_BYTES;
  const maxResult = limits.maxToolResultBytes || MAX_TOOL_RESULT_BYTES;
  const maxItem = limits.maxToolItemBytes || MAX_TOOL_ITEM_BYTES;

  let runnerSeq = 0;
  // Turn and item events wait for the first `session.started`, so a reader
  // sees the session before its first turn. If Claude Code dies before it
  // starts, the query's end lets them out anyway, without one, so the turn
  // and its failure are still recorded. Earlier turns read back have no live
  // session to wait for.
  let sessionStarted = imported;
  const held = [];
  let conversation = null; // the last session.started payload
  // The permission mode and model Claude Code reported last (init, status).
  let reportedMode = null;
  let reportedModel = null;

  let turn = null; // the open turn
  // The turn closed last: a suggestion Claude Code makes after it follows it.
  let lastClosedTurnId = null;
  // The turn the stall watchdog failed before Claude Code reported its
  // result. Claude Code is still in it until that result comes: its late
  // frames and its result open and close nothing, and a new message waits.
  let stalledTurn = null;
  /** item id → { snap, meta } */
  const items = new Map();
  /** request id → snapshot */
  const requests = new Map();
  /** user message uuid → { itemId, delivery, turnId } for messages Claude hasn't taken in yet */
  const waiting = new Map();
  const queued = []; // uuids of queued messages, oldest first
  // Claude Code names the user messages a turn runs (echo fields on its first
  // stream event and its result, or command_lifecycle). Once it has, a turn
  // that names none is one Claude started itself, not the next queued message.
  let cliEchoes = false;
  const openedTurns = new Set(); // turn ids already used: a turn id is never reused

  // Streaming: per thread ('' = main), the message being streamed.
  const streams = new Map();
  /** message id → blocks seen in its assistant records (the read-back block index) */
  const recordBlocks = new Map();
  /** item id → { stream, buffer, timer } */
  const coalescing = new Map();

  // Subagents.
  const registered = new Set(); // parent tool use ids whose task has started
  const buffers = new Map(); // parent tool use id → frames
  const droppedFor = new Set();
  const agentParents = new Map(); // SDK agent id → parent tool use id

  // Task list (TodoWrite, TaskCreate / TaskUpdate).
  let todoList = null; // { itemId, turnId, startedAt, completed, source }
  const tasks = new Map(); // TaskCreate id → todo

  // The harness's tasks (crow#1695): background commands, Monitors,
  // subagents and workflows, by task id, independent of turns. Live ones,
  // and the last MAX_ENDED_TASKS ended ones, for late frames.
  const runTasks = new Map();
  // A task that ended while no turn was open: the turn Claude starts next
  // is its wake. { taskId, at }
  let pendingWake = null;

  // Usage.
  let windowTokens = null;
  const rootUsage = { input: 0, cacheRead: 0, cacheCreation: 0, output: 0, seen: false };
  let lastContext = null; // JSON of the last context emitted
  const rateLimits = new Map(); // window → rate_limit
  let rateLimitsDirty = false;
  let rateLimitTimer = null;
  const announcedLimits = new Set();
  // The query's running cost so far. Null when unknown: a resumed query
  // starts from the total its transcript saved, and no frame states it.
  let lastTotalCost = 0;

  let stallTimer = null;

  // --- emission ---

  function stamp(type, payload) {
    runnerSeq += 1;
    emit({ v: CONTRACT_VERSION, session_id: sessionId, runner_seq: runnerSeq, at: iso(clock.now()), type, payload });
  }

  function emitEvent(type, payload) {
    if (!sessionStarted && ORDERED_EVENTS.has(type)) { held.push([type, payload]); return; }
    stamp(type, payload);
  }

  function releaseHeld() {
    sessionStarted = true;
    while (held.length) stamp(...held.shift());
  }

  function notice(level, code, text, extra = {}) {
    const payload = { level, code, text: oneLine(text, 1000) || code };
    const turnId = extra.turnId !== undefined ? extra.turnId : turn && turn.id;
    if (turnId) payload.turn_id = turnId;
    if (extra.data !== undefined) payload.data = extra.data;
    emitEvent('notice', payload);
  }

  // --- items ---

  function snapshotOf(rec) {
    const out = {};
    for (const [k, v] of Object.entries(rec.snap)) if (v !== undefined) out[k] = v;
    return out;
  }

  function put(rec, changes = {}, force = false) {
    const before = rec.emitted;
    Object.assign(rec.snap, changes);
    const snap = snapshotOf(rec);
    const json = JSON.stringify(snap);
    if (!force && json === before) return false;
    rec.emitted = json;
    emitEvent('item.upserted', snap);
    return true;
  }

  function newItem(snap, meta = {}) {
    const rec = { snap, meta, emitted: null };
    items.set(snap.item_id, rec);
    if (turn && snap.turn_id === turn.id) turn.items.add(snap.item_id);
    // A subagent's thread is released with it (releaseThread), whichever
    // turn its items were made in.
    const parent = snap.parent_item_id ? items.get(snap.parent_item_id) : null;
    if (parent) (parent.meta.children || (parent.meta.children = new Set())).add(snap.item_id);
    return rec;
  }

  /** Forget a finished item, the request it answered and, for a subagent, its thread's stream. */
  function forget(rec) {
    items.delete(rec.snap.item_id);
    const toolUseId = rec.snap.item_id.slice(`item:${HARNESS}:`.length);
    const reqId = ids.request(toolUseId);
    const req = requests.get(reqId);
    if (req && req.status !== 'pending') requests.delete(reqId);
    if (rec.meta.task) {
      streams.delete(threadKey(toolUseId));
      droppedFor.delete(toolUseId);
    }
  }

  function nowIso() { return iso(clock.now()); }

  // --- turns ---

  // `status` is the turn's run status. A turn read back from the transcript
  // has already ended, so it starts with its final status: a reader never
  // takes it for one at work. `cause` says why Claude began a turn of its
  // own (a task's wake, crow#1695).
  function openTurn(turnId, userItemId, status = 'running', cause = undefined) {
    openedTurns.add(turnId);
    if (openedTurns.size > 4096) openedTurns.delete(openedTurns.values().next().value);
    turn = {
      id: turnId, userItemId, startedMs: clock.now(), items: new Set(), results: [],
      interruptRequested: false, assistantError: null, assistantErrorText: null,
      blocked: false, blockedResetAt: null, steers: new Set(),
    };
    if (userItemId) turn.items.add(userItemId);
    else if (cause) turn.cause = cause;
    // Whatever turn opens, a task's end can wake no later one.
    pendingWake = null;
    rootUsage.seen = false;
    const payload = { turn_id: turnId, status };
    if (userItemId) payload.user_item_id = userItemId;
    else if (cause) payload.cause = cause;
    if (imported) payload.imported = true;
    emitEvent('turn.started', payload);
    return turn;
  }

  /**
   * Why Claude starts a turn of its own: a task that just ended while no turn
   * was open woke it. Inferred: no frame before a wake turn says so.
   */
  function wakeCause() {
    if (!pendingWake || clock.now() - pendingWake.at > WAKE_WINDOW_MS) return undefined;
    return { kind: 'task_notification', task_id: pendingWake.taskId };
  }

  /**
   * What a self-started turn's result says began it, which replaces what
   * `wakeCause` inferred when the turn began. A `task-notification` with no
   * `subkind` is `task_notification`: a task's end or a Monitor's event, or
   * a delivery the harness frames as one (sdk.d.ts: plugin, background
   * event, some webhook and PR-steward deliveries). It names a task only on
   * evidence: its `runId`, which sdk.d.ts says a task's own notification
   * carries when the task has one, or the inferred wake, unless that task
   * had a run id this one doesn't carry. Any other origin is `other`: the
   * inferred cause was wrong. No origin says nothing.
   */
  function resultCause(origin, t) {
    if (!isRecord(origin)) return undefined;
    if (origin.kind !== 'task-notification' || origin.subkind !== undefined) return { kind: 'other' };
    let taskId;
    if (typeof origin.runId === 'string' && origin.runId) {
      for (const task of runTasks.values()) if (task.runId === origin.runId) taskId = task.id;
    } else if (t.cause && t.cause.task_id) {
      const inferred = runTasks.get(t.cause.task_id);
      if (!inferred || !inferred.runId) taskId = t.cause.task_id;
    }
    return taskId ? { kind: 'task_notification', task_id: taskId } : { kind: 'task_notification' };
  }

  /** Make sure a frame of the main thread has a turn to land in. */
  function ensureTurn(msg) {
    if (turn) return turn;
    const echoed = msg ? echoedUuids(msg) : [];
    if (echoed.some((u) => waiting.has(u))) { acceptMessages(echoed); if (turn) return turn; }
    // A CLI that never echoes: the oldest queued message is the one it runs next.
    if (!cliEchoes && queued.length) { acceptMessages([queued[0]]); if (turn) return turn; }
    // A turn Claude started on its own (a background task's wake, for example);
    // queued messages keep waiting for the turn that names them.
    const frameUuid = msg && typeof msg.uuid === 'string' && msg.uuid;
    let anchor = echoed[0] || frameUuid || `${sessionId}-${runnerSeq + 1}`;
    if (openedTurns.has(ids.turn(anchor))) anchor = frameUuid || `${sessionId}-${runnerSeq + 1}`;
    return openTurn(ids.turn(anchor), undefined, 'running', wakeCause());
  }

  /** Claude took these user messages in: steers join the open turn, a queued message opens its own. */
  function acceptMessages(uuids) {
    const mine = uuids.filter((u) => waiting.has(u));
    if (!mine.length) return;
    if (!turn) {
      // A batch runs as one turn named for its last member.
      const anchor = mine[mine.length - 1];
      openTurn(ids.turn(anchor), ids.item(anchor));
    }
    for (const uuid of mine) {
      const w = waiting.get(uuid);
      waiting.delete(uuid);
      const qi = queued.indexOf(uuid);
      if (qi >= 0) queued.splice(qi, 1);
      if (turn) { turn.steers.delete(uuid); turn.held = null; }
      const rec = items.get(w.itemId);
      if (!rec) continue;
      if (turn) turn.items.add(w.itemId);
      put(rec, { status: 'completed', completed_at: nowIso(), turn_id: turn ? turn.id : rec.snap.turn_id });
    }
  }

  function cancelMessage(uuid) {
    const w = waiting.get(uuid);
    if (!w) return;
    waiting.delete(uuid);
    const qi = queued.indexOf(uuid);
    if (qi >= 0) queued.splice(qi, 1);
    if (turn) turn.steers.delete(uuid);
    const rec = items.get(w.itemId);
    if (rec) put(rec, { status: 'cancelled', completed_at: nowIso() });
    closeIfDone();
  }

  /**
   * Still running in the background past its turn: a background subagent
   * that hasn't finished, or a tool call (a background command or Monitor)
   * whose task still runs. Its thread outlives turns.
   */
  function liveBackground(rec) {
    if (!rec || FINAL_ITEM.has(rec.snap.status)) return false;
    if (rec.meta.runTaskId) {
      const t = runTasks.get(rec.meta.runTaskId);
      return !!(t && t.status === 'running');
    }
    return !!(rec.meta.task && rec.meta.background && !rec.meta.taskDone);
  }

  /** The item is a running background subagent, or sits in one's thread. */
  function inLiveBackground(rec) {
    for (let r = rec, depth = 0; r && depth < 8; depth++) {
      if (liveBackground(r)) return true;
      r = r.snap.parent_item_id ? items.get(r.snap.parent_item_id) : null;
    }
    return false;
  }

  /**
   * A turn whose result is in, held open for steers Claude hadn't taken in,
   * closes once the last of them is dropped, unless Claude took one in and
   * is running again (acceptMessages clears the hold).
   */
  function closeIfDone() {
    if (turn && turn.held && !turn.closing && !turn.steers.size) closeTurn(turn.held.status, turn.held.failure);
  }

  /**
   * A subagent ended after the turn that launched it closed, so no turn
   * close will forget its thread: finish what it left open and forget it,
   * task row included. A background subagent it launched that still runs
   * keeps its own thread until it ends.
   */
  function releaseThread(taskRec, taskStatus) {
    const thread = [];
    const walk = (rec) => {
      for (const id of rec.meta.children || []) {
        const child = items.get(id);
        if (!child || liveBackground(child)) continue;
        thread.push(child);
        walk(child);
      }
    };
    walk(taskRec);
    const at = nowIso();
    for (const rec of thread) {
      flushItem(rec.snap.item_id);
      coalescing.delete(rec.snap.item_id);
      if (FINAL_ITEM.has(rec.snap.status)) continue;
      const { kind } = rec.snap;
      if (kind === 'assistant_message' || kind === 'reasoning') {
        put(rec, { status: taskStatus === 'completed' ? 'completed' : 'interrupted', completed_at: at });
      } else {
        put(rec, { status: 'interrupted', completed_at: at });
      }
    }
    for (const rec of [taskRec, ...thread]) {
      if (todoList && todoList.itemId === rec.snap.item_id) continue;
      forget(rec);
    }
  }

  /**
   * A steer Claude hasn't taken in becomes a queued message: Claude Code keeps
   * it in its queue and runs it as the next turn, under its own turn id.
   */
  function requeue(uuid) {
    const w = waiting.get(uuid);
    if (!w || w.delivery !== 'steer') return;
    if (turn) turn.steers.delete(uuid);
    w.delivery = 'queue';
    w.turnId = ids.turn(uuid);
    if (!queued.includes(uuid)) queued.push(uuid);
    const rec = items.get(w.itemId);
    if (rec) put(rec, { delivery: 'queue', turn_id: w.turnId });
  }

  function closeTurn(status, failure) {
    if (!turn || turn.closing) return;
    const t = turn;
    t.closing = true;
    flushAll();
    // Every block got its last delta; a block cut off without its stop
    // frame must not keep a coalescer for the rest of the sidecar's life.
    coalescing.clear();
    flushRateLimits();
    // Subagent frames still held for this turn land before it closes.
    for (const parent of Array.from(buffers.keys())) {
      const rec = items.get(ids.item(parent));
      if (!rec || rec.snap.turn_id === t.id) register(parent);
    }
    // Open requests are not settled here: Claude Code withdraws its own
    // prompts (the SDK aborts them), and a background subagent's request
    // stays answerable after the turn that launched it ends.
    const at = nowIso();
    for (const id of t.items) {
      const rec = items.get(id);
      if (!rec || FINAL_ITEM.has(rec.snap.status)) continue;
      // A background subagent outlives the turn that launched it; its own
      // task_notification, or the query's end, finishes its thread.
      if (inLiveBackground(rec)) continue;
      const { kind } = rec.snap;
      if (kind === 'assistant_message' || kind === 'reasoning') {
        put(rec, { status: status === 'completed' ? 'completed' : 'interrupted', completed_at: at });
      } else if (kind === 'tool_call' && (status !== 'completed' || imported)) {
        // Read back, a call the transcript holds no result for never
        // finished, whatever the turn did.
        put(rec, { status: 'interrupted', completed_at: at });
      }
    }
    // Steers the turn never took in stay queued in Claude Code, which runs
    // them next. After a failure, the bridge asks it to drop them instead;
    // each is cancelled only when Claude Code confirms (messageWithdrawn).
    const orphans = Array.from(t.steers);
    for (const uuid of orphans) requeue(uuid);
    if (rootUsage.seen) emitContext(true);
    const usage = normalizeTurnUsage(t.results.map((r) => r.usage));
    const payload = { turn_id: t.id, status, usage, duration_ms: 0 };
    if (failure) payload.failure = failure;
    if (imported) payload.imported = true;
    if (t.resultCause) payload.cause = t.resultCause;
    const durations = t.results.map((r) => r.duration_ms).filter((d) => typeof d === 'number' && d >= 0);
    payload.duration_ms = Math.round(durations.length ? durations.reduce((a, b) => a + b, 0) : clock.now() - t.startedMs);
    // A turn with a result of unknown cost reports none, not part of it.
    if (!t.results.some((r) => r._cost === null)) {
      const cost = t.results.reduce((sum, r) => sum + (r._cost || 0), 0);
      if (cost > 0) payload.cost_usd = Math.round(cost * 1e6) / 1e6;
    }
    turn = null;
    lastClosedTurnId = t.id;
    disarmStall();
    emitEvent('turn.completed', payload);
    // Keep what a later frame may still update; forget the rest.
    for (const id of t.items) {
      const rec = items.get(id);
      if (rec && FINAL_ITEM.has(rec.snap.status) && !(todoList && todoList.itemId === id)) forget(rec);
    }
    // A resolved request is kept while its tool runs (finishTool reads the
    // decision); a background subagent's goes with its thread.
    for (const [id, req] of requests) {
      if (req.turn_id !== t.id || req.status === 'pending') continue;
      const owner = items.get(req.item_id);
      if (!owner || FINAL_ITEM.has(owner.snap.status)) requests.delete(id);
    }
    onTurnClosed(t.id);
    if (status === 'failed' && orphans.length) withdrawMessages(orphans);
  }

  // --- usage ---

  function emitContext(atTurnEnd) {
    const used = rootUsage.input + rootUsage.cacheRead + rootUsage.cacheCreation + rootUsage.output;
    if (!atTurnEnd && windowTokens === null) return; // live updates once the window is known
    const context = { used_tokens: used };
    if (windowTokens !== null) context.window_tokens = windowTokens;
    const json = JSON.stringify(context);
    if (json === lastContext) return;
    lastContext = json;
    const payload = { context };
    if (turn) payload.turn_id = turn.id;
    emitEvent('usage.updated', payload);
  }

  function learnWindow(result) {
    const mu = result && result.modelUsage;
    if (!mu || typeof mu !== 'object') return;
    const model = conversation && conversation.model;
    let best = null;
    for (const [name, u] of Object.entries(mu)) {
      if (!u || typeof u.contextWindow !== 'number' || u.contextWindow <= 0) continue;
      if (model && (name === model || name.startsWith(model))) { best = u.contextWindow; break; }
      best = Math.max(best || 0, u.contextWindow);
    }
    if (best) windowTokens = best;
  }

  function flushRateLimits() {
    if (rateLimitTimer) { clock.clearTimeout(rateLimitTimer); rateLimitTimer = null; }
    if (!rateLimitsDirty) return;
    rateLimitsDirty = false;
    const payload = { rate_limits: Array.from(rateLimits.values()).map((r) => ({ ...r })), rate_limits_available: true };
    if (turn) payload.turn_id = turn.id;
    emitEvent('usage.updated', payload);
    for (const limit of rateLimits.values()) {
      if (limit.status !== 'rejected' || !limit.blocking) continue;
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

  function rateLimit(info) {
    if (!info || typeof info !== 'object') return;
    const window = typeof info.rateLimitType === 'string' && info.rateLimitType ? info.rateLimitType : 'unknown';
    const entry = { window, status: rateLimitStatus(info.status) };
    const used = percent(typeof info.utilization === 'number' ? info.utilization * 100 : undefined);
    if (used !== undefined) entry.used_percent = used;
    const resets = isoFromEpochSeconds(info.resetsAt);
    if (resets) entry.resets_at = resets;
    const overage = info.overageStatus === 'allowed' || info.overageStatus === 'allowed_warning'
      || info.isUsingOverage === true || info.overageInUse === true;
    const blocking = entry.status === 'rejected' && !overage;
    // Kept apart from the entry so it never reaches the wire.
    Object.defineProperty(entry, 'blocking', { value: blocking, enumerable: false });
    rateLimits.delete(window);
    rateLimits.set(window, entry);
    rateLimitsDirty = true;
    // A limit that blocks this turn explains its failure (classifyResult).
    if (turn && blocking) {
      turn.blocked = true;
      if (resets && (!turn.blockedResetAt || resets > turn.blockedResetAt)) turn.blockedResetAt = resets;
    }
    // Several limits arrive together: one update for the burst.
    if (!rateLimitTimer) rateLimitTimer = clock.setTimeout(() => { rateLimitTimer = null; flushRateLimits(); }, COALESCE_MS);
  }

  // --- streaming text and thinking ---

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
    rec.meta.streamedText = (rec.meta.streamedText || '') + text;
    // A delta changes the reader's text, so the next snapshot must go out.
    rec.emitted = null;
    emitEvent('item.delta', payload);
  }

  function flushAll() {
    for (const id of Array.from(coalescing.keys())) flushItem(id);
  }

  function appendText(rec, stream, text) {
    if (!text) return;
    rec.snap.text = (rec.snap.text || '') + text;
    let c = coalescing.get(rec.snap.item_id);
    if (!c) { c = { stream, buffer: '', timer: null }; coalescing.set(rec.snap.item_id, c); }
    c.buffer += text;
    if (!c.timer) c.timer = clock.setTimeout(() => { c.timer = null; flushItem(rec.snap.item_id); }, COALESCE_MS);
  }

  function completeBlock(rec, finalText) {
    flushItem(rec.snap.item_id);
    coalescing.delete(rec.snap.item_id);
    const changes = { status: 'completed', completed_at: rec.snap.completed_at || nowIso() };
    if (typeof finalText === 'string') changes.text = finalText;
    if (!changes.text && !rec.snap.text && !rec.meta.streamedText) {
      // Nothing to show (thinking the model kept to itself).
      Object.assign(rec.snap, changes);
      return;
    }
    put(rec, changes);
  }

  function threadKey(parent) { return parent || ''; }

  function parentItemId(parent) { return parent ? ids.item(parent) : undefined; }

  function turnFor(parent) {
    if (!parent) return turn && turn.id;
    const rec = items.get(ids.item(parent));
    return (rec && rec.snap.turn_id) || (turn && turn.id) || null;
  }

  function streamEvent(ev, parent) {
    if (!ev || typeof ev !== 'object') return;
    const key = threadKey(parent);
    switch (ev.type) {
      case 'message_start': {
        const m = ev.message || {};
        streams.set(key, { messageId: m.id || null, blocks: new Map() });
        if (!parent && m.usage) {
          rootUsage.input = count(m.usage.input_tokens);
          rootUsage.cacheRead = count(m.usage.cache_read_input_tokens);
          rootUsage.cacheCreation = count(m.usage.cache_creation_input_tokens);
          rootUsage.output = count(m.usage.output_tokens);
          rootUsage.seen = true;
        }
        return;
      }
      case 'content_block_start': {
        const s = streams.get(key);
        const block = ev.content_block || {};
        if (!s || !s.messageId || (block.type !== 'text' && block.type !== 'thinking')) return;
        const turnId = turnFor(parent);
        if (!turnId) return;
        const itemId = ids.block(s.messageId, ev.index);
        s.blocks.set(ev.index, itemId);
        let rec = items.get(itemId);
        if (!rec) {
          rec = newItem({
            item_id: itemId, turn_id: turnId, parent_item_id: parentItemId(parent),
            kind: block.type === 'thinking' ? 'reasoning' : 'assistant_message',
            status: 'running', started_at: nowIso(), text: '',
          });
        }
        const initial = block.type === 'thinking' ? block.thinking : block.text;
        if (initial) appendText(rec, block.type === 'thinking' ? 'thinking' : 'text', initial);
        return;
      }
      case 'content_block_delta': {
        const s = streams.get(key);
        const d = ev.delta || {};
        if (!s) return;
        const rec = items.get(s.blocks.get(ev.index));
        if (!rec || FINAL_ITEM.has(rec.snap.status)) return;
        if (d.type === 'text_delta') appendText(rec, 'text', d.text);
        else if (d.type === 'thinking_delta') appendText(rec, 'thinking', d.thinking);
        return;
      }
      case 'content_block_stop': {
        const s = streams.get(key);
        if (!s) return;
        const rec = items.get(s.blocks.get(ev.index));
        if (rec && !FINAL_ITEM.has(rec.snap.status)) completeBlock(rec);
        return;
      }
      case 'message_delta': {
        if (!parent && ev.usage) {
          const u = ev.usage;
          if (typeof u.input_tokens === 'number') rootUsage.input = count(u.input_tokens);
          if (typeof u.cache_read_input_tokens === 'number') rootUsage.cacheRead = count(u.cache_read_input_tokens);
          if (typeof u.cache_creation_input_tokens === 'number') rootUsage.cacheCreation = count(u.cache_creation_input_tokens);
          if (typeof u.output_tokens === 'number') rootUsage.output = count(u.output_tokens);
          rootUsage.seen = true;
          emitContext(false);
        }
        return;
      }
      default:
        return;
    }
  }

  // --- assistant and user records ---

  function toolItem(block, parent, turnId, status) {
    const itemId = ids.item(block.id);
    let rec = items.get(itemId);
    const capped = capToolInput(block.input, maxInput);
    const changes = { tool_name: block.name, input: capped.input, input_truncated: capped.truncated || undefined };
    if (!rec) {
      rec = newItem({
        item_id: itemId, turn_id: turnId, parent_item_id: parentItemId(parent), kind: 'tool_call',
        status, started_at: nowIso(), tool_name: block.name, tool_kind: toolKind(block.name),
      }, { rawInput: block.input });
    }
    const created = !rec.meta.seenCall;
    rec.meta.seenCall = true;
    rec.meta.rawInput = block.input;
    if (TASK_TOOLS.has(block.name)) {
      rec.meta.task = true;
      // A hint only: Claude Code runs agents in the background by default,
      // so the launch's result (finishTool) has the final word.
      if (block.input && block.input.run_in_background === true) rec.meta.background = true;
    }
    put(rec, changes);
    if (created) linkLateCall(block.id);
    return rec;
  }

  function assistantRecord(msg, parent) {
    const m = msg.message || {};
    const blocks = Array.isArray(m.content) ? m.content : [];
    if (!parent && msg.error) {
      // A synthetic API-error message: it explains the result, it isn't a reply.
      if (turn) {
        turn.assistantError = msg.error;
        turn.assistantErrorText = contentText(blocks) || turn.assistantErrorText;
      }
      return;
    }
    const turnId = turnFor(parent);
    if (!turnId) return;
    const messageId = m.id || msg.uuid;
    const base = recordBlocks.get(messageId) || 0;
    recordBlocks.set(messageId, base + blocks.length);
    if (recordBlocks.size > 512) recordBlocks.delete(recordBlocks.keys().next().value);
    blocks.forEach((b, j) => {
      if (!b || typeof b !== 'object') return;
      if (b.type === 'text' || b.type === 'thinking') {
        const text = b.type === 'thinking' ? b.thinking : b.text;
        const itemId = ids.block(messageId, base + j);
        let rec = items.get(itemId);
        if (!rec) {
          if (typeof text !== 'string' || !text) return;
          rec = newItem({
            item_id: itemId, turn_id: turnId, parent_item_id: parentItemId(parent),
            kind: b.type === 'thinking' ? 'reasoning' : 'assistant_message',
            status: 'running', started_at: nowIso(),
          });
        }
        completeBlock(rec, typeof text === 'string' && text ? text : undefined);
      } else if (b.type === 'tool_use' && b.id) {
        toolItem(b, parent, turnId, 'running');
      }
    });
  }

  // The result gets what the rest of the item leaves of `maxItem`, up to its
  // own cap, measured as crowd writes it; left out (flagged) when not even
  // its structure fits.
  function addResult(rec, changes, structured) {
    const room = Math.min(maxResult, maxItem - wireBytes({ ...rec.snap, ...changes, result_truncated: true }));
    let capped = capToolResult(structured, Math.max(room, 0));
    // Its own escaped `/` count too. A tighter cut only shortens strings, so
    // it never adds one.
    const escapes = capped.input === undefined ? 0 : wireBytes(capped.input) - compactBytes(capped.input);
    if (escapes > 0 && compactBytes(capped.input) + escapes > room) {
      capped = capToolResult(structured, Math.max(room - escapes, 0));
    }
    changes.result = capped.input;
    changes.result_truncated = capped.truncated || undefined;
  }

  function finishTool(rec, b, msg) {
    const text = contentText(b.content);
    const out = capOutputText(text, maxOutput);
    const isError = !!b.is_error;
    const changes = { output_text: out.text, is_error: isError, output_truncated: out.truncated || undefined };
    const req = requests.get(ids.request(rec.snap.item_id.slice(`item:${HARNESS}:`.length)));
    let status = 'completed';
    if (isError) {
      if (req && (req.decision === 'decline' || req.decision === 'cancel')) status = 'cancelled';
      else if (turn && turn.interruptRequested && rec.snap.turn_id === turn.id) status = 'interrupted';
      else status = (imported && readBackOutcome(msg, text)) || 'failed';
    }
    if (rec.meta.task) {
      const launch = msg && msg.tool_use_result;
      if (launch && typeof launch === 'object'
        && (launch.status === 'async_launched' || launch.status === 'remote_launched' || launch.isAsync === true)) {
        rec.meta.background = true;
      }
      const toolUseId = b.tool_use_id;
      if (buffers.has(toolUseId)) register(toolUseId); // its frames land before it finishes
      if (FINAL_ITEM.has(rec.snap.status)) { put(rec, changes); return; } // finished by task_notification
      // A background subagent keeps running after its launch returns.
      if (rec.meta.background && !isError && !rec.meta.taskDone) { put(rec, changes); return; }
    }
    // A background command or Monitor: the result only says it launched. Its
    // task's end finishes the item (settleTaskItem).
    if (!isError && !rec.meta.task) linkLaunchResult(rec, msg);
    const running = !isError && liveBackground(rec);
    if (!running && (!FINAL_ITEM.has(rec.snap.status) || rec.snap.status !== status)) {
      changes.status = status;
      changes.completed_at = nowIso();
    }
    // An image it opened: kept for the view to show (image-files.mjs).
    if (!isError && rec.snap.tool_name === 'Read' && Array.isArray(b.content)) {
      changes.images = imageRefs(b.content.filter((c) => c && c.type === 'image' && c.source && c.source.type === 'base64')
        .map((c) => saveImage({ data: c.source.data })));
    }
    // Last, so the item it has to fit is otherwise complete.
    const structured = structuredToolResult(rec.snap.tool_name, msg && msg.tool_use_result);
    if (structured && !commandResultRepeats(structured, text)) addResult(rec, changes, structured);
    put(rec, changes);
    if (!isError) taskListFromTool(rec, msg);
    if (!isError && rec.snap.tool_name === COMPONENT_TOOL_NAME) componentFromTool(rec);
  }

  // --- components (crow#1638) ---

  /**
   * A `show_component` call came back without an error: the component it
   * showed, as one finished item beside the call. Nothing is kept for it.
   * An input the check refuses (the tool refused it too, so this is another
   * server's answer) shows nothing.
   */
  function componentFromTool(rec) {
    const checked = checkComponent(rec.meta.rawInput);
    if (checked.error) return;
    const toolUseId = rec.snap.item_id.slice(`item:${HARNESS}:`.length);
    const at = nowIso();
    const snap = { item_id: ids.component(toolUseId), turn_id: rec.snap.turn_id };
    if (rec.snap.parent_item_id) snap.parent_item_id = rec.snap.parent_item_id;
    Object.assign(snap, { kind: 'component', status: 'completed', started_at: at, completed_at: at, component: checked.component });
    emitEvent('item.upserted', snap);
  }

  function userRecord(msg, parent) {
    const content = msg.message && msg.message.content;
    if (!Array.isArray(content) || msg.isReplay) return;
    const results = content.filter((b) => b && b.type === 'tool_result' && b.tool_use_id);
    if (!results.length) return;
    if (!parent) ensureTurn(msg);
    for (const b of results) {
      const rec = items.get(ids.item(b.tool_use_id));
      if (!rec) continue;
      finishTool(rec, b, msg);
    }
  }

  // --- task lists ---

  function emitTodoList(todos, toolUseId, turnId, source) {
    const allDone = todos.length === 0 || todos.every((t) => t.status === 'completed');
    if (!todoList || (todoList.completed && source === 'todo_write')) {
      todoList = { itemId: ids.todoList(toolUseId), turnId, startedAt: nowIso(), completed: false, source };
    }
    let rec = items.get(todoList.itemId);
    if (!rec) {
      rec = newItem({ item_id: todoList.itemId, turn_id: todoList.turnId, kind: 'todo_list',
        status: 'running', started_at: todoList.startedAt });
    }
    todoList.completed = allDone;
    put(rec, {
      todos: todos.map((t) => ({ ...t })),
      status: allDone ? 'completed' : 'running',
      completed_at: allDone ? (rec.snap.completed_at || nowIso()) : undefined,
    });
  }

  function todoStatus(s) {
    return s === 'in_progress' || s === 'completed' ? s : 'pending';
  }

  function taskListFromTool(rec, msg) {
    const name = rec.snap.tool_name;
    const input = rec.meta.rawInput || {};
    const toolUseId = rec.snap.item_id.slice(`item:${HARNESS}:`.length);
    if (rec.snap.parent_item_id) return; // a subagent's own list isn't the session's
    if (name === 'TodoWrite' && Array.isArray(input.todos)) {
      const todos = input.todos.filter((t) => t && typeof t.content === 'string').map((t) => {
        const todo = { content: t.content, status: todoStatus(t.status) };
        if (typeof t.activeForm === 'string' && t.activeForm) todo.active_form = t.activeForm;
        return todo;
      });
      emitTodoList(todos, toolUseId, rec.snap.turn_id, 'todo_write');
    } else if (name === 'TaskCreate') {
      const structured = msg && msg.tool_use_result;
      let id = structured && structured.task && structured.task.id;
      if (!id) {
        const m = /Task #?(\S+?)\b created/i.exec(rec.snap.output_text || '');
        id = m && m[1];
      }
      if (!id) id = String(tasks.size + 1);
      const todo = { content: String(input.subject || (structured && structured.task && structured.task.subject) || ''), status: 'pending' };
      if (typeof input.activeForm === 'string' && input.activeForm) todo.active_form = input.activeForm;
      tasks.set(String(id), todo);
      emitTodoList(Array.from(tasks.values()), toolUseId, rec.snap.turn_id, 'tasks');
    } else if (name === 'TaskUpdate' && input.taskId !== undefined) {
      const id = String(input.taskId);
      const todo = tasks.get(id);
      if (!todo) return;
      if (input.status === 'deleted') tasks.delete(id);
      else {
        if (input.status) todo.status = todoStatus(input.status);
        if (typeof input.subject === 'string' && input.subject) todo.content = input.subject;
        if (typeof input.activeForm === 'string' && input.activeForm) todo.active_form = input.activeForm;
      }
      emitTodoList(Array.from(tasks.values()), toolUseId, rec.snap.turn_id, 'tasks');
    }
  }

  // --- subagents ---

  function register(parent) {
    registered.add(parent);
    if (registered.size > 4096) registered.delete(registered.values().next().value);
    const frames = buffers.get(parent);
    buffers.delete(parent);
    if (frames) for (const f of frames) childFrame(parent, f);
  }

  function bufferChild(parent, msg) {
    let frames = buffers.get(parent);
    if (!frames) {
      if (buffers.size >= MAX_BUFFERED_PARENTS) {
        const oldest = buffers.keys().next().value;
        buffers.delete(oldest);
        dropped(oldest);
      }
      frames = [];
      buffers.set(parent, frames);
    }
    if (frames.length >= MAX_BUFFERED_FRAMES) { frames.shift(); dropped(parent); }
    frames.push(msg);
  }

  function dropped(parent) {
    if (droppedFor.has(parent)) return;
    droppedFor.add(parent);
    notice('warning', 'subagent_frames_dropped',
      'Some of a subagent\'s messages arrived before it started and were dropped.',
      { data: { parent_item_id: ids.item(parent) } });
  }

  function childFrame(parent, msg) {
    switch (msg.type) {
      case 'stream_event': return streamEvent(msg.event, parent);
      case 'assistant': return assistantRecord(msg, parent);
      case 'user': return userRecord(msg, parent);
      default: return undefined;
    }
  }

  function taskRecord(toolUseId) {
    if (typeof toolUseId !== 'string') return null;
    const rec = items.get(ids.item(toolUseId));
    return rec && rec.meta.task ? rec : null;
  }

  // --- the harness's tasks (crow#1695) ---
  //
  // Every task Claude Code runs, whatever its type, by task id: a background
  // command, a Monitor, a subagent (foreground or background), a workflow.
  // `task_started` fills a task in; `task_progress` and `task_updated` keep it
  // current; `task_notification` ends it with its status, summary and usage.
  // `background_tasks_changed` is the SDK's live background set, replaced
  // whole each time: a task that leaves it waits TASK_END_GRACE_MS for its
  // notification, then ends as completed. Each change is one `task.updated`
  // carrying the whole task.

  function toolUseIdOf(rec) {
    return rec.snap.item_id.slice(`item:${HARNESS}:`.length);
  }

  function clearTaskTimers(t) {
    if (t.endTimer) { clock.clearTimeout(t.endTimer); t.endTimer = null; }
    if (t.holdTimer) { clock.clearTimeout(t.holdTimer); t.holdTimer = null; }
  }

  function newRunTask(taskId, runId) {
    const old = runTasks.get(taskId);
    if (old) clearTaskTimers(old);
    const t = {
      id: taskId, runId, taskType: undefined, toolUseId: undefined, toolName: undefined, command: undefined,
      status: 'running', description: '', parentTaskId: undefined, startedAt: nowIso(), endedAt: undefined,
      summary: undefined, usage: undefined, lastToolName: undefined, isBackgrounded: false, ambient: false,
      seenInLevel: false, ending: null, endedBy: null, endTimer: null, holdTimer: null, emitted: null,
    };
    // Re-inserted, so the map's order is the order runs began.
    runTasks.delete(taskId);
    runTasks.set(taskId, t);
    return t;
  }

  /**
   * The task a frame is about, or null for a late frame. `mode` is `start`
   * (task_started: a task that ended starts a new run), `level` or `end`
   * (either makes a task it doesn't know), or `update`.
   */
  function runTaskFor(msg, mode) {
    const id = msg.task_id;
    if (typeof id !== 'string' || !id) return null;
    const runId = typeof msg.run_id === 'string' && msg.run_id ? msg.run_id : undefined;
    const t = runTasks.get(id);
    if (!t) return mode === 'update' ? null : newRunTask(id, runId);
    // Run ids sort in the order the runs opened: an older one is late.
    if (runId && t.runId && runId < t.runId) return null;
    if (runId && t.runId && runId > t.runId) return newRunTask(id, runId);
    if (mode === 'start' && t.status !== 'running' && !(runId && runId === t.runId)) return newRunTask(id, runId);
    if (runId && !t.runId) t.runId = runId;
    return t;
  }

  /** A task that runs a command line (a background Bash, or a Monitor of one): Claude Code may describe it by that command. */
  function commandTask(t) {
    if (t.taskType === 'local_bash') return true;
    return t.taskType === undefined && (t.toolName === 'Monitor' || toolKind(t.toolName) === 'command');
  }

  /** What a command task goes by when its program can't be told. */
  function neutralTaskLabel(t) {
    return taskKind(t.taskType, t.toolName) === 'monitor' ? 'a watch' : 'a command';
  }

  /**
   * What the task does, never a full command line: a command with no
   * description of its own is named by its program. Until the call that
   * launched a command task is seen, its description may be the command line
   * itself (the set announces it first; a subagent's frames may still wait),
   * so it goes by a neutral label until then.
   */
  function taskDescription(t) {
    if (commandTask(t)) {
      if (typeof t.command !== 'string') return neutralTaskLabel(t);
      if (isCommandLine(t.description, t.command)) return commandProgram(t.command) || neutralTaskLabel(t);
    }
    return oneLine(t.description, 1000);
  }

  /** How the task ended, in Claude Code's words, with a command line its description stood in for named as the description is. */
  function taskSummary(t) {
    if (typeof t.summary !== 'string' || !t.summary) return undefined;
    let s = t.summary;
    if (commandTask(t)) {
      const known = typeof t.command === 'string';
      if (!known || isCommandLine(t.description, t.command)) {
        const label = taskDescription(t);
        for (const whole of known ? [t.description, t.command] : [t.description]) {
          for (const form of new Set([whole, String(whole || '').trim()])) if (form) s = s.split(form).join(label);
        }
      }
    }
    return utf8Prefix(redactSecrets(s), MAX_TASK_SUMMARY_BYTES);
  }

  function taskSnapshot(t) {
    const snap = { task_id: t.id };
    if (t.runId) snap.run_id = t.runId;
    snap.kind = taskKind(t.taskType, t.toolName);
    snap.status = t.status;
    snap.description = taskDescription(t);
    if (t.toolUseId) snap.item_id = ids.item(t.toolUseId);
    if (t.parentTaskId) snap.parent_task_id = t.parentTaskId;
    snap.started_at = t.startedAt;
    if (t.endedAt) snap.ended_at = t.endedAt;
    const summary = taskSummary(t);
    if (summary) snap.summary = summary;
    if (t.usage) snap.usage = { ...t.usage };
    if (t.lastToolName) snap.last_tool_name = t.lastToolName;
    snap.is_backgrounded = t.isBackgrounded === true;
    if (t.ambient) snap.ambient = true;
    return snap;
  }

  /** One `task.updated` with the whole task, when it changed. A task the level announced waits for its task_started. */
  function emitTask(t) {
    if (t.holdTimer) return false;
    const snap = taskSnapshot(t);
    const json = JSON.stringify(snap);
    if (json === t.emitted) return false;
    t.emitted = json;
    emitEvent('task.updated', snap);
    return true;
  }

  /**
   * Ties a task to the tool call that launched it: the tool names the kind
   * (a Monitor is a `local_bash` task), and the call of a background command
   * or Monitor stays running until the task ends. A subagent's call keeps
   * its own rules.
   */
  function linkTaskItem(t) {
    if (!t.toolUseId) return;
    const rec = items.get(ids.item(t.toolUseId));
    if (!rec || rec.snap.kind !== 'tool_call') return;
    t.toolName = rec.snap.tool_name;
    const input = rec.meta.rawInput;
    if (input && typeof input.command === 'string') t.command = input.command;
    if (rec.meta.task || !t.isBackgrounded || t.status !== 'running') return;
    rec.meta.runTaskId = t.id;
    // Its launch result came first and completed it: the task runs on.
    if (rec.snap.status === 'completed') put(rec, { status: 'running', completed_at: undefined });
  }

  /** A task that started before its call was seen (the call's frames waited for its subagent): link it now. */
  function linkLateCall(toolUseId) {
    for (const t of runTasks.values()) {
      if (t.toolUseId !== toolUseId || t.toolName !== undefined) continue;
      linkTaskItem(t);
      emitTask(t);
    }
  }

  /** A command's or Monitor's launch result names the task it left running. */
  function linkLaunchResult(rec, msg) {
    const r = msg && msg.tool_use_result;
    if (!isRecord(r)) return;
    const id = typeof r.backgroundTaskId === 'string' ? r.backgroundTaskId
      : rec.snap.tool_name === 'Monitor' && typeof r.taskId === 'string' ? r.taskId : null;
    const t = id && runTasks.get(id);
    if (!t || t.status !== 'running') return;
    if (!t.toolUseId) t.toolUseId = toolUseIdOf(rec);
    if (t.toolUseId !== toolUseIdOf(rec)) return;
    t.isBackgrounded = true;
    linkTaskItem(t);
    emitTask(t);
  }

  /**
   * The call that launched `t` ends with it: the task's status, and its
   * summary as the call's output. An end the level or a `task_updated` patch
   * only assumed (`endedBy`) may be corrected by a notification after the
   * grace, so the call stays in reach until then (`t.settled`), and is
   * settled again from what its launch left: the correction's status,
   * summary and `is_error` replace the assumed ones.
   */
  function settleTaskItem(t) {
    if (!t.toolUseId) return;
    let rec = items.get(ids.item(t.toolUseId));
    const again = !!t.settled && (!rec || rec === t.settled.rec);
    if (again) rec = t.settled.rec;
    if (!rec || rec.meta.runTaskId !== t.id || (!again && FINAL_ITEM.has(rec.snap.status))) return;
    const launched = again ? t.settled.launched : {
      output_text: rec.snap.output_text, output_truncated: rec.snap.output_truncated, is_error: rec.snap.is_error,
    };
    const changes = {
      ...launched, status: itemStatusForTask(t.status), completed_at: again ? rec.snap.completed_at : nowIso(),
    };
    const summary = taskSummary(t);
    if (summary) {
      const out = capOutputText(summary, maxOutput);
      changes.output_text = out.text;
      changes.output_truncated = out.truncated || undefined;
    }
    if (t.status === 'failed') changes.is_error = true;
    put(rec, changes);
    t.settled = t.endedBy === 'level' || t.endedBy === 'update' ? { rec, launched } : null;
    // Its turn closed already: nothing else will forget it.
    if (!turn || turn.id !== rec.snap.turn_id) forget(rec);
  }

  function pruneEndedTasks() {
    let ended = 0;
    for (const t of runTasks.values()) if (t.status !== 'running') ended += 1;
    for (const [id, t] of runTasks) {
      if (ended <= MAX_ENDED_TASKS) break;
      if (t.status !== 'running') { runTasks.delete(id); ended -= 1; }
    }
  }

  function endTask(t, status, { summary, usage, by }) {
    clearTaskTimers(t);
    t.ending = null;
    if (t.status === 'running') t.endedAt = nowIso();
    t.status = status;
    t.endedBy = by;
    if (typeof summary === 'string' && summary) t.summary = summary;
    if (usage) t.usage = usage;
    emitTask(t);
    settleTaskItem(t);
    pruneEndedTasks();
  }

  /** The task looks over (it left the level, or task_updated said so): its notification has a while to say how. */
  function armTaskEnd(t) {
    if (t.endTimer) return;
    t.endTimer = clock.setTimeout(() => {
      t.endTimer = null;
      if (t.status === 'running' && t.ending) endTask(t, t.ending.status, { summary: t.ending.summary, by: t.ending.by });
    }, TASK_END_GRACE_MS);
  }

  function taskStarted(msg) {
    const t = runTaskFor(msg, 'start');
    if (!t || t.status !== 'running') return;
    if (typeof msg.task_type === 'string' && msg.task_type) t.taskType = msg.task_type;
    if (typeof msg.tool_use_id === 'string' && msg.tool_use_id) t.toolUseId = msg.tool_use_id;
    if (typeof msg.description === 'string' && msg.description) t.description = msg.description;
    if (typeof msg.parent_task_id === 'string' && msg.parent_task_id) t.parentTaskId = msg.parent_task_id;
    t.isBackgrounded = msg.is_backgrounded === true || t.seenInLevel;
    if (msg.ambient === true || msg.skip_transcript === true) t.ambient = true;
    if (t.holdTimer) { clock.clearTimeout(t.holdTimer); t.holdTimer = null; }
    linkTaskItem(t);
    emitTask(t);
  }

  function taskProgress(msg) {
    const t = runTaskFor(msg, 'update');
    if (!t || t.status !== 'running') return;
    if (typeof msg.description === 'string' && msg.description) t.description = msg.description;
    if (typeof msg.last_tool_name === 'string' && msg.last_tool_name) t.lastToolName = msg.last_tool_name;
    const usage = taskUsage(msg.usage);
    if (usage) t.usage = usage;
    emitTask(t);
  }

  function taskUpdated(msg) {
    const t = runTaskFor(msg, 'update');
    if (!t || t.status !== 'running') return;
    const patch = isRecord(msg.patch) ? msg.patch : {};
    if (typeof patch.description === 'string' && patch.description) t.description = patch.description;
    if (patch.is_backgrounded === true && !t.isBackgrounded) {
      t.isBackgrounded = true;
      linkTaskItem(t);
    }
    const end = taskEndStatus(patch.status);
    if (end) {
      t.ending = { status: end, summary: typeof patch.error === 'string' ? patch.error : undefined, by: 'update' };
      armTaskEnd(t);
    }
    emitTask(t);
  }

  function taskNotification(msg) {
    // A task an earlier Claude Code process left: its end was recorded when
    // that process ended. `unfinished_at_resume` (Agent SDK 0.3.337) is a
    // resumed process closing a task its transcript shows no end for; one
    // this runner never saw is the same leftover.
    const leftover = msg.reason === 'worker_restart' || msg.reason === 'unfinished_at_resume';
    if (leftover && !runTasks.has(msg.task_id)) return;
    const t = runTaskFor(msg, 'end');
    if (!t) return;
    if (t.taskType === undefined && typeof msg.task_type === 'string' && msg.task_type) t.taskType = msg.task_type;
    const status = taskEndStatus(msg.status) || 'stopped';
    const usage = taskUsage(msg.usage, msg.duration_ms);
    if (t.status === 'running') {
      if (typeof msg.tool_use_id === 'string' && msg.tool_use_id && !t.toolUseId) {
        t.toolUseId = msg.tool_use_id;
        linkTaskItem(t);
      }
      if (msg.ambient === true || msg.skip_transcript === true) t.ambient = true;
      endTask(t, status, { summary: msg.summary, usage, by: 'notification' });
    } else if (t.endedBy === 'level' || t.endedBy === 'update') {
      // Ended on the level or its patch alone: the notification says how
      // after all, for the task and for the call that launched it.
      t.status = status;
      t.endedBy = 'notification';
      if (typeof msg.summary === 'string' && msg.summary) t.summary = msg.summary;
      if (usage) t.usage = usage;
      emitTask(t);
      settleTaskItem(t);
    } else {
      return;
    }
    // Claude Code wakes Claude to read it. With no turn open, the turn it
    // starts next is this wake. It starts none for a task closed at resume.
    if (msg.reason === 'unfinished_at_resume') return;
    if (!t.ambient && !turn && !stalledTurn && !pendingWake) pendingWake = { taskId: t.id, at: clock.now() };
  }

  function backgroundTasksChanged(msg) {
    const next = new Set();
    for (const e of Array.isArray(msg.tasks) ? msg.tasks : []) {
      if (!isRecord(e) || typeof e.task_id !== 'string' || !e.task_id) continue;
      next.add(e.task_id);
      const before = runTasks.get(e.task_id);
      const t = runTaskFor(e, 'level');
      // An ended task the level still lists is on its way out, not back.
      if (!t || t.status !== 'running') continue;
      const fresh = t !== before;
      t.seenInLevel = true;
      t.isBackgrounded = true;
      if (typeof e.task_type === 'string' && e.task_type && !t.taskType) t.taskType = e.task_type;
      if (fresh && typeof e.description === 'string') t.description = e.description;
      if (fresh && nonNegative(e.start_time)) t.startedAt = iso(nonNegative(e.start_time));
      if (typeof e.parent_task_id === 'string' && e.parent_task_id) t.parentTaskId = e.parent_task_id;
      if (e.ambient === true) t.ambient = true;
      // Back in the set: the end its absence suggested was wrong.
      if (t.ending && t.ending.by === 'level') {
        t.ending = null;
        if (t.endTimer) { clock.clearTimeout(t.endTimer); t.endTimer = null; }
      }
      // A task usually joins the level just before its task_started, which
      // names the call that launched it (and so its kind): wait for that.
      if (fresh) t.holdTimer = clock.setTimeout(() => { t.holdTimer = null; emitTask(t); }, COALESCE_MS);
      emitTask(t);
    }
    for (const t of runTasks.values()) {
      if (t.status !== 'running' || !t.seenInLevel || next.has(t.id) || t.ending) continue;
      t.ending = { status: 'completed', by: 'level' };
      armTaskEnd(t);
    }
  }

  /** Every task still running ends: the Claude Code process that ran it is gone, or a new one starts. */
  function endRunningTasks() {
    for (const t of Array.from(runTasks.values())) {
      if (t.status === 'running') endTask(t, 'interrupted', { by: 'query' });
    }
    pendingWake = null;
  }

  // --- system frames ---

  function sessionInit(msg) {
    if (typeof msg.session_id === 'string' && msg.session_id) onConversation(msg.session_id);
    if (typeof msg.permissionMode === 'string' && msg.permissionMode) reportedMode = msg.permissionMode;
    if (typeof msg.model === 'string' && msg.model) reportedModel = msg.model;
    const payload = { conversation_id: msg.session_id || (conversation && conversation.conversation_id) || 'unknown', harness: HARNESS };
    for (const [key, value] of [['model', msg.model], ['permission_mode', msg.permissionMode], ['cwd', msg.cwd],
      ['harness_version', msg.claude_code_version], ['sdk_version', sdkVersion], ['api_key_source', msg.apiKeySource]]) {
      if (typeof value === 'string' && value) payload[key] = value;
    }
    payload.capabilities = CLAUDE_CAPABILITIES;
    const changed = !conversation || conversation.conversation_id !== payload.conversation_id;
    conversation = payload;
    if (changed) stamp('session.started', JSON.parse(JSON.stringify(payload)));
    if (!sessionStarted) releaseHeld();
  }

  function systemFrame(msg) {
    switch (msg.subtype) {
      case 'init': return sessionInit(msg);
      case 'status':
        // The mode in effect, which a model change can move (auto falls back
        // to default on a model without it). Only kept: the runner reports it.
        if (typeof msg.permissionMode === 'string' && msg.permissionMode) reportedMode = msg.permissionMode;
        if (msg.status === 'requesting') armStall();
        else if (msg.status === 'compacting') notice('info', 'compacting', 'Compacting the conversation.');
        if (msg.compact_result === 'failed') {
          notice('warning', 'compact_failed', `Compaction failed${msg.compact_error ? ': ' + msg.compact_error : '.'}`);
        }
        return undefined;
      case 'compact_boundary': {
        const meta = msg.compact_metadata || {};
        const data = {};
        if (meta.trigger) data.trigger = meta.trigger;
        if (typeof meta.pre_tokens === 'number') data.pre_tokens = meta.pre_tokens;
        if (typeof meta.post_tokens === 'number') data.post_tokens = meta.post_tokens;
        // The window was just emptied: the next update must go out.
        lastContext = null;
        return notice('info', 'compacted', 'Conversation compacted.', Object.keys(data).length ? { data } : {});
      }
      case 'api_retry': {
        const what = msg.error_status ? `${msg.error_status}` : String(msg.error || 'connection error').replace(/_/g, ' ');
        const secs = Math.max(0, Math.round((msg.retry_delay_ms || 0) / 1000));
        const data = { attempt: msg.attempt, max_retries: msg.max_retries, retry_delay_ms: msg.retry_delay_ms,
          error_status: msg.error_status === undefined ? null : msg.error_status, error: msg.error || null };
        // Agent SDK 0.3.348: the retry waits for the account's usage limit to
        // reset (unattended retry mode). Which limit, when, and a turn that
        // still fails at it fails as blocked until then.
        const limit = apiRetryUsageLimit(msg.usage_limit);
        if (limit) {
          data.usage_limit = limit;
          if (turn && limit.resets_at) {
            turn.blocked = true;
            if (!turn.blockedResetAt || limit.resets_at > turn.blockedResetAt) turn.blockedResetAt = limit.resets_at;
          }
          const resets = limit.resets_at ? ` It resets at ${hhmmUTC(limit.resets_at, clock.now())}.` : '';
          return notice('warning', 'api_retry',
            `Usage limit reached; Claude Code waits for it and retries in ${secs}s (attempt ${msg.attempt} of ${msg.max_retries}).${resets}`,
            { data });
        }
        return notice('warning', 'api_retry',
          `Claude API error (${what}); retrying in ${secs}s (attempt ${msg.attempt} of ${msg.max_retries}).`,
          { data });
      }
      case 'task_started': {
        const parent = typeof msg.tool_use_id === 'string' ? msg.tool_use_id : null;
        const rec = taskRecord(parent);
        if (rec && rec.snap.status !== 'running' && !FINAL_ITEM.has(rec.snap.status)) put(rec, { status: 'running' });
        // A subagent's task_id is its agent_id: an approval it asks before
        // any of its frames is read still lands in its thread.
        const agentTask = msg.task_type === undefined || msg.task_type === 'local_agent';
        if (parent && agentTask && typeof msg.task_id === 'string' && msg.task_id) {
          agentParents.set(msg.task_id, parent);
          if (agentParents.size > 1024) agentParents.delete(agentParents.keys().next().value);
        }
        taskStarted(msg);
        return parent ? register(parent) : undefined;
      }
      case 'task_progress': {
        const rec = taskRecord(msg.tool_use_id);
        if (rec && (rec.snap.status === 'pending' || rec.snap.status === 'waiting')) put(rec, { status: 'running' });
        taskProgress(msg);
        return undefined;
      }
      case 'task_updated':
        return taskUpdated(msg);
      case 'background_tasks_changed':
        return backgroundTasksChanged(msg);
      case 'task_notification': {
        taskNotification(msg);
        const rec = taskRecord(msg.tool_use_id);
        if (!rec) return undefined;
        rec.meta.taskDone = true;
        const status = msg.status === 'completed' ? 'completed' : msg.status === 'failed' ? 'failed' : 'interrupted';
        // Every frame of the subagent comes before its notification. Still
        // in its own turn, that turn's close forgets the thread instead.
        const release = () => { if (!turn || turn.id !== rec.snap.turn_id) releaseThread(rec, status); };
        if (FINAL_ITEM.has(rec.snap.status)) { release(); return undefined; }
        const changes = { status, completed_at: nowIso() };
        if (rec.snap.output_text === undefined && typeof msg.summary === 'string') {
          const out = capOutputText(msg.summary, maxOutput);
          changes.output_text = out.text;
          if (out.truncated) changes.output_truncated = true;
        }
        if (status === 'failed') changes.is_error = true;
        const emitted = put(rec, changes);
        release();
        return emitted;
      }
      case 'informational':
        return notice(msg.level === 'warning' ? 'warning' : 'info', 'informational', msg.content || 'Claude Code note.');
      case 'notification':
        return notice('info', 'notification', msg.text || 'Claude Code notification.', { data: { key: msg.key } });
      case 'model_refusal_fallback':
      case 'model_refusal_no_fallback':
        return notice('warning', 'model_refusal', msg.content || 'The model declined the request.');
      default:
        return undefined;
    }
  }

  // --- the watchdog ---

  function armStall() {
    disarmStall();
    if (!turn) return;
    const turnId = turn.id;
    stallTimer = clock.setTimeout(() => {
      stallTimer = null;
      if (!turn || turn.id !== turnId) return;
      const minutes = Math.round(stallMs / 60000);
      closeTurn('failed', {
        class: 'transport_error',
        message: `Claude's model request got no response for ${minutes} minute${minutes === 1 ? '' : 's'}.`,
        code: 'stalled',
        retryable: true,
      });
      stalledTurn = turnId;
      onStalled(turnId);
    }, stallMs);
  }

  function disarmStall() {
    if (stallTimer) { clock.clearTimeout(stallTimer); stallTimer = null; }
  }

  // --- results ---

  function resultFrame(msg) {
    flushAll();
    flushRateLimits();
    // Per-turn cost: the CLI reports the query's running total. With no
    // known start (the first result of a resumed query) the turn's own
    // spend is unknown (null), and no cost is reported rather than the
    // conversation's. A total that drops was restarted (/clear).
    let cost = 0;
    if (typeof msg.total_cost_usd === 'number' && msg.total_cost_usd >= 0) {
      if (lastTotalCost === null) cost = null;
      else cost = msg.total_cost_usd >= lastTotalCost ? msg.total_cost_usd - lastTotalCost : msg.total_cost_usd;
      lastTotalCost = msg.total_cost_usd;
    }
    learnWindow(msg);
    acceptMessages(echoedUuids(msg));
    // With no turn open this is the result of a turn already closed (the
    // stalled one, for example): its cost is counted above, nothing closes.
    stalledTurn = null;
    if (!turn) return;
    turn.results.push({ usage: msg.usage, duration_ms: msg.duration_ms, _cost: cost });
    if (!turn.userItemId && !turn.resultCause) turn.resultCause = resultCause(msg.origin, turn);
    const outcome = classifyResult(msg, turn);
    // A steer Claude hasn't taken in runs next, as part of this turn.
    if (outcome.status === 'completed' && turn.steers.size && hasEchoFields(msg)) { turn.held = outcome; return; }
    // Without echoes there is no telling; count the steers in.
    if (outcome.status === 'completed' && turn.steers.size) acceptMessages(Array.from(turn.steers));
    closeTurn(outcome.status, outcome.failure);
  }

  // --- suggested next message (crow#1734) ---

  /**
   * Claude Code's guess at the operator's next message, sent after a turn's
   * result when the query asks for `promptSuggestions`. It is for the message
   * that opens the next turn, so one that comes once a turn is open (a queued
   * message went first) is already stale and goes nowhere. Readers clear it
   * themselves at the next `turn.started` or `session.started`.
   */
  function promptSuggestion(msg) {
    const text = typeof msg.suggestion === 'string' ? msg.suggestion.trim() : '';
    if (!text || turn || stalledTurn) return;
    // By code point, so a cut never splits a surrogate pair.
    const chars = Array.from(text);
    const payload = { text: chars.length > MAX_SUGGESTION_CHARS ? chars.slice(0, MAX_SUGGESTION_CHARS).join('').trimEnd() : text };
    if (lastClosedTurnId) payload.turn_id = lastClosedTurnId;
    emitEvent('suggestion.updated', payload);
  }

  // --- the one switch ---

  /** A main-thread frame Claude Code sent for the turn the watchdog failed: it opens no turn. */
  function lateForStalledTurn(msg) {
    if (!stalledTurn || turn) return false;
    return !echoedUuids(msg).some((u) => waiting.has(u));
  }

  function frame(msg) {
    if (!msg || typeof msg !== 'object') return;
    disarmStall();
    if (hasEchoFields(msg) || msg.type === 'command_lifecycle') cliEchoes = true;
    const parent = typeof msg.parent_tool_use_id === 'string' && msg.parent_tool_use_id ? msg.parent_tool_use_id : null;
    if (parent && (msg.type === 'stream_event' || msg.type === 'assistant' || msg.type === 'user')) {
      if (typeof msg.agent_id === 'string') {
        agentParents.set(msg.agent_id, parent);
        if (agentParents.size > 1024) agentParents.delete(agentParents.keys().next().value);
      }
      if (!registered.has(parent)) { bufferChild(parent, msg); return; }
      childFrame(parent, msg);
      return;
    }
    switch (msg.type) {
      case 'system': systemFrame(msg); return;
      case 'stream_event':
        if (lateForStalledTurn(msg)) return;
        acceptMessages(echoedUuids(msg));
        ensureTurn(msg);
        streamEvent(msg.event, null);
        return;
      case 'assistant':
        if (lateForStalledTurn(msg)) return;
        acceptMessages(echoedUuids(msg));
        ensureTurn(msg);
        assistantRecord(msg, null);
        return;
      case 'user':
        if (lateForStalledTurn(msg)) return;
        userRecord(msg, null);
        return;
      case 'result': resultFrame(msg); return;
      case 'rate_limit_event': rateLimit(msg.rate_limit_info); return;
      case 'command_lifecycle':
        if (typeof msg.command_uuid !== 'string') return;
        if (msg.state === 'started') acceptMessages([msg.command_uuid]);
        else if (msg.state === 'cancelled' || msg.state === 'discarded' || msg.state === 'refused') cancelMessage(msg.command_uuid);
        return;
      case 'conversation_reset':
        if (typeof msg.new_conversation_id === 'string' && conversation) {
          sessionInit({ ...conversation, session_id: msg.new_conversation_id, permissionMode: conversation.permission_mode,
            claude_code_version: conversation.harness_version, apiKeySource: conversation.api_key_source });
        }
        return;
      case 'auth_status':
        if (msg.error) notice('error', 'auth', `Claude sign-in failed: ${msg.error}`);
        return;
      case 'prompt_suggestion': promptSuggestion(msg); return;
      default:
        return;
    }
  }

  // --- what the bridge tells us ---

  /**
   * The operator sent a message. `mode` is `start`, `steer` or `queue`; a
   * steer or a queued message with no turn running starts one, and a start
   * while one is running waits as a queued message.
   */
  function userMessage({ uuid, text, images = [], mode = 'start' }) {
    // With no turn open, a message still waits while Claude Code holds
    // queued ones (a steer an interrupt kept, a queued message whose turn
    // hasn't begun) or is still in a turn the watchdog failed: those come
    // first, and its turn opens when it is named.
    const delivery = turn ? (mode === 'steer' ? 'steer' : 'queue') : (queued.length || stalledTurn) ? 'queue' : 'start';
    const itemId = ids.item(uuid);
    const at = nowIso();
    const turnId = delivery === 'steer' ? turn.id : ids.turn(uuid);
    const snap = { item_id: itemId, turn_id: turnId, kind: 'user_message',
      status: delivery === 'start' ? 'completed' : 'pending', started_at: at, delivery };
    if (text) snap.text = text;
    if (images.length) snap.images = images.map((i) => ({ ...i }));
    if (delivery === 'start') snap.completed_at = at;
    const rec = newItem(snap);
    if (delivery !== 'start') {
      waiting.set(uuid, { itemId, delivery, turnId });
      if (delivery === 'steer') { turn.steers.add(uuid); turn.items.add(itemId); } else queued.push(uuid);
    }
    put(rec, {}, true);
    if (delivery === 'start') openTurn(turnId, itemId);
    return { delivery, turnId, itemId };
  }

  /** `canUseTool` asked: the tool's item waits, and a request opens. Returns the request snapshot. */
  function requestOpened({ toolName, input, toolUseID, agentID, decisionReason, blockedPath, offerAlwaysAllow }) {
    const parent = (agentID && agentParents.get(agentID)) || null;
    const itemId = ids.item(toolUseID);
    let rec = items.get(itemId);
    if (!rec && !parent && !stalledTurn) ensureTurn({ uuid: toolUseID });
    const turnId = (rec && rec.snap.turn_id) || turnFor(parent) || (turn && turn.id) || stalledTurn;
    rec = toolItem({ id: toolUseID, name: toolName, input: rec ? rec.meta.rawInput : input }, parent, turnId, 'waiting');
    put(rec, { status: 'waiting' });
    const kind = requestKind(toolName);
    const req = {
      request_id: ids.request(toolUseID), item_id: itemId, turn_id: turnId, kind, status: 'pending',
      response_capability: { type: 'live', supports_feedback: kind !== 'user_input' },
      created_at: nowIso(), tool_name: toolName,
    };
    if (typeof decisionReason === 'string' && decisionReason) req.reason = decisionReason;
    if (typeof blockedPath === 'string' && blockedPath) req.blocked_path = blockedPath;
    if (kind === 'user_input') req.questions = contractQuestions(input);
    else req.offered_decisions = offerAlwaysAllow ? ['accept', 'accept_for_session', 'decline', 'cancel'] : ['accept', 'decline', 'cancel'];
    requests.set(req.request_id, req);
    emitEvent('request.opened', { ...req });
    return req;
  }

  /** A request is settled: by the operator (`resolved`), or because the turn or the query ended (`cancelled`). */
  function requestResolved(requestId, { status, decision, feedback, answers }) {
    const req = requests.get(requestId);
    if (!req || req.status !== 'pending') return;
    req.status = status;
    req.resolved_at = nowIso();
    if (decision) req.decision = decision;
    if (feedback) req.feedback = feedback;
    if (answers) req.answers = answers;
    emitEvent('request.resolved', { ...req });
    const rec = items.get(req.item_id);
    if (rec && status === 'resolved' && (decision === 'accept' || decision === 'accept_for_session' || answers)) {
      if (!FINAL_ITEM.has(rec.snap.status)) put(rec, { status: 'running' });
    }
    // Kept only while its tool runs, for finishTool to read the decision.
    const owner = items.get(req.item_id);
    if (status !== 'resolved' || !owner || FINAL_ITEM.has(owner.snap.status)) requests.delete(requestId);
  }

  /** The operator asked to stop the open turn. */
  function interruptRequested() {
    if (turn) turn.interruptRequested = true;
  }

  /** `query.interrupt()` answered; `still_queued` lists steers that now run as their own turn. */
  function interruptReceipt(receipt) {
    const survivors = receipt && Array.isArray(receipt.still_queued) ? receipt.still_queued : [];
    for (const uuid of survivors) requeue(uuid);
    // A turn held only for those steers has its result: it closes with it
    // (which also ends the interrupt's escalation), and they run on their own.
    closeIfDone();
  }

  /**
   * The query's stream ended. With a turn still open: the operator's stop
   * (`stopping`) or an interrupt closes it as interrupted; anything else is
   * a broken transport.
   */
  /**
   * The bridge started a query. A fresh one's cost runs from zero; a resumed
   * one's from its transcript's saved total, which isn't known here.
   */
  function queryStarted({ resumed } = {}) {
    lastTotalCost = resumed ? null : 0;
    // A new Claude Code process: none of the last one's tasks run in it, and
    // its live set starts empty (it sends none until one changes).
    endRunningTasks();
  }

  function queryEnded({ error, stopping } = {}) {
    disarmStall();
    if (!sessionStarted) releaseHeld();
    lastTotalCost = null; // until the next query says where it starts
    stalledTurn = null; // nothing more comes from that process
    streams.clear();
    if (error) notice('error', 'query_error', `Claude Code stopped: ${(error && error.message) || error}`);
    if (turn) {
      if (stopping || turn.interruptRequested) closeTurn('interrupted');
      else {
        closeTurn('failed', {
          class: 'transport_error',
          message: error ? oneLine(`Claude Code stopped during the turn: ${(error && error.message) || error}`)
            : 'Claude Code stopped during the turn.',
          retryable: true,
        });
      }
    }
    for (const uuid of Array.from(waiting.keys())) cancelMessage(uuid);
    // Every task ran in that process, background commands and Monitors
    // with their calls: they end with it.
    endRunningTasks();
    // Background subagents ran in that process: their threads end with it.
    for (const rec of Array.from(items.values()).filter(liveBackground)) {
      if (!items.has(rec.snap.item_id)) continue; // released with an outer one
      rec.meta.taskDone = true;
      put(rec, { status: 'interrupted', completed_at: nowIso() });
      releaseThread(rec, 'interrupted');
    }
  }

  /** The SDK ran one of the hooks the bridge registers. Hooks never change a decision. */
  function hook(name, input = {}) {
    const data = { hook_event_name: name };
    for (const key of ['agent_id', 'agent_type', 'notification_type', 'title', 'trigger', 'stop_hook_active']) {
      if (input[key] !== undefined && input[key] !== null) data[key] = input[key];
    }
    switch (name) {
      case 'Stop': return notice('info', 'hook_stop', 'Claude finished responding.', { data });
      case 'SubagentStart': return notice('info', 'hook_subagent_start', `A subagent (${input.agent_type || 'agent'}) started.`, { data });
      case 'SubagentStop': return notice('info', 'hook_subagent_stop', `A subagent (${input.agent_type || 'agent'}) finished.`, { data });
      case 'Notification': return notice('info', 'hook_notification', input.message || 'Claude Code notification.', { data });
      case 'PreCompact': return notice('info', 'hook_pre_compact', 'Claude Code is about to compact the conversation.', { data });
      default: return notice('info', 'hook', `${name} hook.`, { data });
    }
  }

  /** The answer to `get_usage`; null when the SDK couldn't give rate limits. */
  function usageReport(response) {
    const limitsList = usageResponseRateLimits(response);
    const payload = limitsList ? { rate_limits: limitsList, rate_limits_available: true } : { rate_limits_available: false };
    if (turn) payload.turn_id = turn.id;
    emitEvent('usage.updated', payload);
  }

  // --- earlier turns, read back (crow#1686) ---

  /**
   * An earlier turn read back from the transcript opens: the operator's
   * message as its user item when one opened it (`text` or `images`; a turn
   * Claude started itself, on a background task's notification, has none),
   * then the turn, already at its final `status`. Its records follow through
   * `frame`, and `importedTurnEnded` closes it.
   */
  function importedTurnStarted({ uuid, text, images = [], status = 'completed' }) {
    if (turn) importedTurnEnded();
    const turnId = ids.turn(uuid);
    const userItemId = text || images.length ? importedUserItem(uuid, turnId, 'start', text, images) : undefined;
    openTurn(turnId, userItemId, status);
  }

  /** A message the operator sent while a read-back turn ran, which Claude took in then. */
  function importedMessage({ uuid, text, images = [] }) {
    if (!turn || (!text && !images.length)) return;
    importedUserItem(uuid, turn.id, 'steer', text, images);
  }

  function importedUserItem(uuid, turnId, delivery, text, images) {
    const itemId = ids.item(uuid);
    const at = nowIso();
    const snap = { item_id: itemId, turn_id: turnId, kind: 'user_message', status: 'completed',
      started_at: at, completed_at: at, delivery };
    if (text) snap.text = text;
    if (images.length) snap.images = images.map((i) => ({ ...i }));
    put(newItem(snap), {}, true);
    return itemId;
  }

  /**
   * The read-back turn ends. No result frame of it was kept, so what one
   * would say comes from its records: the tokens of each model message
   * (`usages`) and how long it took (`durationMs`, else from its first record
   * to its last). Its cost is unknown, so none is reported.
   */
  function importedTurnEnded({ status = 'completed', durationMs, usages = [] } = {}) {
    if (!turn) return;
    for (const usage of usages) turn.results.push({ usage, _cost: null });
    const ms = typeof durationMs === 'number' && durationMs >= 0 ? durationMs : clock.now() - turn.startedMs;
    turn.results.push({ duration_ms: Math.max(0, ms), _cost: null });
    // A turn that failed did so on the model's error message, which the
    // records kept (`assistantRecord`).
    const failure = status === 'failed' ? classifyResult({ subtype: 'success', is_error: true }, turn).failure : undefined;
    closeTurn(status, failure);
  }

  return {
    frame,
    userMessage,
    requestOpened,
    requestResolved,
    interruptRequested,
    interruptReceipt,
    queryStarted,
    queryEnded,
    hook,
    usageReport,
    notice,
    flushAll,
    importedTurnStarted,
    importedMessage,
    importedTurnEnded,
    /** Claude Code confirmed it dropped this queued message. */
    messageWithdrawn(uuid) { cancelMessage(uuid); },
    sessionEnded(reason, exitCode) {
      const payload = { reason };
      if (Number.isInteger(exitCode)) payload.exit_code = exitCode;
      stamp('session.ended', payload);
    },
    get openTurnId() { return turn ? turn.id : null; },
    /** User messages Claude Code holds but hasn't run yet (steered or queued). */
    get waitingMessages() { return waiting.size; },
    get conversationId() { return conversation ? conversation.conversation_id : null; },
    /** The permission mode and model Claude Code last reported (init and status frames), or null. */
    get permissionMode() { return reportedMode; },
    get model() { return reportedModel; },
    /** The model changed since that report: `model` is null until Claude Code reports again. */
    forgetModel() { reportedModel = null; },
    get sessionStarted() { return sessionStarted; },
    request(id) { return requests.get(id) || null; },
    get bufferedParents() { return buffers.size; },
    get coalescingItems() { return coalescing.size; },
    /** The tasks still running, as their last `task.updated` said, ambient ones included. */
    get liveTasks() {
      return Array.from(runTasks.values()).filter((t) => t.status === 'running').map(taskSnapshot);
    },
    /** One task, live or recently ended, as its `task.updated` says; null for one never seen (or long gone). */
    task(id) {
      const t = runTasks.get(id);
      return t ? taskSnapshot(t) : null;
    },
    /**
     * How a running task's end was announced before its notification came
     * (a `task_updated` patch, or leaving the live set), or null: the status
     * it ends with if the notification never does (crow#1697).
     */
    taskEnding(id) {
      const t = runTasks.get(id);
      return t && t.status === 'running' && t.ending ? t.ending.status : null;
    },
    /** Tasks kept, live and recently ended, for leak tests. */
    get keptTasks() { return runTasks.size; },
    /** What the translator still holds, for leak tests. */
    get held() { return { items: items.size, requests: requests.size, streams: streams.size }; },
  };
}
