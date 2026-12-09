// The Agent SDK runtime's sidecar (crow#1615; first built as the crow#1524
// spike, ADR 0033).
//
// The bridge between one Claude Agent SDK `query()` and crowd. There are two:
//
// - `createCanonicalBridge` (`--protocol canonical`, crow#1617) speaks the
//   runtime event contract (ADR 0035): `runtime-events.mjs` translates every
//   SDK message, and this file owns the query, the commands (messages with
//   images, steering and queueing, approvals and answers, interrupt, usage)
//   and the deferred `canUseTool` calls.
// - `createBridge`, the default, is the chat spike's: it translates into Web
//   Chat's flat vocabulary (`user`, `assistant`, `tool_call`, `tool_result`,
//   `turn_end`, `notice`, `delta`, `permission`, `question`) for
//   `chat-sdk.js`, until crow#1632 removes both.
//
// Either way crowd relays lines without knowing a single SDK message type, and
// SDK churn stays in the sidecar. `query` is injected so the tests can drive
// the bridges with a fake.

import { createHash, randomUUID } from 'node:crypto';
import { closeSync, openSync, readFileSync, readSync, statSync } from 'node:fs';
import { basename, isAbsolute } from 'node:path';
import { contentText, createRuntimeTranslator, ids } from './runtime-events.mjs';

export { contentText };

/**
 * The version of the stdio contract between crowd and this sidecar. The first
 * line the sidecar writes is `helloEvent(...)`; crowd refuses (and kills) a
 * sidecar whose `protocol` differs from the one in the bundle's
 * `versions.json`. `scripts/build-agent-runtime.sh` reads this constant when it
 * writes that file, so the two can't drift. It is the runtime event contract's
 * version (`AgentRuntimeProtocol.version` in CrowCore, ADR 0035), and a Swift
 * test fails when they differ: bump both together, only for a change an older
 * crowd would misread.
 */
export const PROTOCOL_VERSION = 1;

/** The sidecar's first stdout line. Uses `type`, not `kind`: it is not a chat event. */
export function helloEvent({ sdkVersion, nodeVersion }) {
  return { type: 'hello', protocol: PROTOCOL_VERSION, sdk_version: sdkVersion || null, node_version: nodeVersion };
}

const MAX_TOOL_INPUT = 300;   // ChatTranscript.maxToolInputChars
const MAX_TOOL_RESULT = 2000; // ChatTranscript.maxToolResultChars

// crowd may itself run under a Claude Code session (a developer running a dev
// build from an agent). These name *that* session; the child CLI must not
// think it is part of it. The same list as crowd's
// `AgentRuntimeEnvironment.parentSessionVariables` (crow#1616), which already
// removes them; a Swift test keeps the two equal. CLAUDE_CODE_ENTRYPOINT is
// not here: crowd sets it (`crow`, unless Claude's settings say otherwise).
export const INHERITED_SESSION_VARS = [
  'CLAUDECODE', 'CLAUDE_CODE_SESSION_ID', 'CLAUDE_CODE_HOST_SESSION_ID', 'CLAUDE_CODE_CHILD_SESSION',
  'CLAUDE_CODE_SESSION_ATTENDED', 'CLAUDE_CODE_MESSAGING_SOCKET', 'CLAUDE_CODE_MESSAGING_TOKEN',
  'CLAUDE_CODE_EXECPATH', 'CLAUDE_CODE_DESKTOP_APP_VERSION', 'CLAUDE_EFFORT', 'CLAUDE_PID',
  'CLAUDE_AGENT_SDK_VERSION', 'CLAUDE_CODE_CHILD_NOTES_DIR', 'ELECTRON_RUN_AS_NODE',
];

/** A copy of `env` without the parent-session variables. */
export function stripInheritedSession(env) {
  const out = { ...env };
  for (const k of INHERITED_SESSION_VARS) delete out[k];
  return out;
}

/**
 * The `query()` options for one Crow session (the bridge adds `canUseTool`,
 * `includePartialMessages` and, for the canonical bridge, its hooks).
 *
 * - The terminal agent's prompt, settings, CLAUDE.md and skills: the
 *   `claude_code` preset and the user/project/local sources. `local` is what
 *   carries Crow's gateway env (`env` in .claude/settings.local.json).
 * - **No hooks.** `local` also carries Crow's hooks, which name the Crow
 *   session; `hook-event` would record this SDK conversation's id as the
 *   session's `harnessConversationID` (latest wins) and repoint Chat, Manager
 *   resume and handoff at it. `disableAllHooks` in the flag-settings tier (the
 *   CLI's `--settings`, above local) turns off user, project and local hooks
 *   for this run only. Managed-policy hooks still run.
 * - `permissionMode: 'default'`: omitted, the SDK starts in the settings'
 *   `defaultMode` or `auto`, which would approve most calls without asking.
 * - The operator's own `claude` (`pathToClaudeCodeExecutable`), always. The
 *   SDK is installed with --omit=optional, so it has no binary of its own.
 *
 * Those are the spike's defaults. The canonical sidecar takes the rest as
 * parameters, so the runner (crow#1618) can choose them per session: the
 * permission mode, the effort, the thinking display, and whether the settings'
 * hooks run (`disableSettingsHooks: false` turns Crow's own hooks back on).
 */
/** The SDK's `PermissionMode`, `EffortLevel` and adaptive-thinking `display` values. */
export const PERMISSION_MODES = ['default', 'acceptEdits', 'bypassPermissions', 'plan', 'dontAsk', 'auto'];
export const EFFORT_LEVELS = ['low', 'medium', 'high', 'xhigh', 'max'];
export const THINKING_DISPLAYS = ['summarized', 'omitted'];

/**
 * What is wrong with the session flags, or null. Checked at spawn, so a bad
 * value fails there instead of at the first message.
 */
export function sessionFlagProblem({ permissionMode, effort, thinkingDisplay }) {
  const checks = [
    ['--permission-mode', permissionMode, PERMISSION_MODES],
    ['--effort', effort, EFFORT_LEVELS],
    ['--thinking-display', thinkingDisplay, THINKING_DISPLAYS],
  ];
  for (const [flag, value, allowed] of checks) {
    if (value !== undefined && !allowed.includes(value)) return `${flag} must be one of ${allowed.join(', ')}`;
  }
  return null;
}

export function sidecarOptions({
  cwd, claude, resume, model, env, permissionMode = 'default', effort, thinkingDisplay,
  disableSettingsHooks = true,
}) {
  const childEnv = stripInheritedSession(env);
  const options = {
    cwd,
    env: childEnv,
    systemPrompt: { type: 'preset', preset: 'claude_code' },
    settingSources: ['user', 'project', 'local'],
    permissionMode,
  };
  if (disableSettingsHooks) options.settings = { disableAllHooks: true };
  if (claude) options.pathToClaudeCodeExecutable = claude;
  if (resume) options.resume = resume;
  if (model) options.model = model;
  if (effort) options.effort = effort;
  if (thinkingDisplay) options.extraArgs = { ...(options.extraArgs || {}), 'thinking-display': thinkingDisplay };
  return options;
}

/** A single-consumer async queue: the SDK's streaming-input prompt. */
export function createInputQueue() {
  const items = [];
  let wake = null;
  let closed = false;
  return {
    push(item) {
      if (closed) return;
      items.push(item);
      if (wake) { wake(); wake = null; }
    },
    close() {
      closed = true;
      if (wake) { wake(); wake = null; }
    },
    async *[Symbol.asyncIterator]() {
      for (;;) {
        while (items.length) yield items.shift();
        if (closed) return;
        await new Promise((resolve) => { wake = resolve; });
      }
    },
  };
}

export function clip(s, limit) {
  const str = String(s == null ? '' : s);
  return str.length > limit ? str.slice(0, limit) + '…' : str;
}

function firstLine(s) {
  const t = String(s).trim();
  const i = t.indexOf('\n');
  return i < 0 ? t : t.slice(0, i);
}

/** One-line summary of a tool's input — mirrors ChatTranscript.toolInputSummary. */
export function toolInputSummary(input) {
  if (typeof input === 'string') return clip(firstLine(input), MAX_TOOL_INPUT);
  if (!input || typeof input !== 'object') return '';
  const preferred = ['command', 'cmd', 'file_path', 'path', 'pattern', 'url', 'query',
    'description', 'prompt', 'skill', 'notebook_path'];
  for (const key of preferred) {
    const v = input[key];
    if (typeof v === 'string' && v) return clip(v, MAX_TOOL_INPUT);
    if (Array.isArray(v) && v.every((x) => typeof x === 'string')) return clip(v.join(' '), MAX_TOOL_INPUT);
  }
  try {
    const sorted = Object.keys(input).sort().reduce((o, k) => { o[k] = input[k]; return o; }, {});
    return clip(JSON.stringify(sorted), MAX_TOOL_INPUT);
  } catch (_) {
    return '';
  }
}

/** AskUserQuestion input → Web Chat's question shape (ChatQuestion). */
export function normalizeQuestions(input) {
  const qs = input && Array.isArray(input.questions) ? input.questions : [];
  return qs.map((q) => ({
    question: String(q.question || ''),
    header: String(q.header || ''),
    multi_select: !!q.multiSelect,
    options: (Array.isArray(q.options) ? q.options : []).map((o) => ({
      label: String((o && o.label) || ''),
      description: String((o && o.description) || ''),
    })),
  }));
}

/**
 * Check a `respond` for a question: every question answered, keyed by its
 * text. A value is a label, several labels joined with ", ", or free text
 * (the card's Other field) — the SDK takes all three.
 */
export function validateAnswers(questions, answers) {
  if (!answers || typeof answers !== 'object' || Array.isArray(answers)) return 'answers must be an object';
  for (const q of questions) {
    const v = answers[q.question];
    if (typeof v !== 'string' || !v.trim()) return 'unanswered: ' + q.question;
  }
  return null;
}

/**
 * @param {object} deps
 * @param {Function} deps.query  The SDK's `query` (or a fake).
 * @param {Function} deps.emit   Called with one plain event object per line.
 * @param {object}   deps.options  `query` options (cwd, resume, …) — the
 *   bridge adds `canUseTool`, `includePartialMessages` and the input queue.
 */
export function createBridge({ query, emit, options = {} }) {
  // The live query's prompt. A query ends only on an error or close; the next
  // message then starts a new one that resumes the same SDK session.
  let input = null;
  // request_id → { resolve, kind, input, questions }
  const pending = new Map();
  // Request ids are unique per bridge, so an answer meant for a sidecar that
  // has since been replaced can never match its successor's request.
  const requestPrefix = randomUUID().slice(0, 8);
  let nextRequest = 1;
  let q = null;
  let turnStartedAt = null;
  let sessionId = null;
  let running = null;

  function resolvePending(requestId, result, event) {
    const p = pending.get(requestId);
    if (!p) return false;
    pending.delete(requestId);
    emit(Object.assign({ kind: 'resolved', request_id: requestId }, event));
    p.resolve(result);
    return true;
  }

  async function canUseTool(toolName, toolInput, opts = {}) {
    const requestId = requestPrefix + '-' + (nextRequest++);
    const toolId = opts.toolUseID || null;
    return new Promise((resolve) => {
      if (toolName === 'AskUserQuestion') {
        const questions = normalizeQuestions(toolInput);
        pending.set(requestId, { resolve, kind: 'question', input: toolInput, questions });
        emit({ kind: 'question', request_id: requestId, tool_id: toolId, questions });
      } else {
        pending.set(requestId, { resolve, kind: 'permission', input: toolInput });
        emit({
          kind: 'permission',
          request_id: requestId,
          tool_id: toolId,
          tool_name: toolName,
          text: toolInputSummary(toolInput),
          reason: opts.decisionReason || null,
          blocked_path: opts.blockedPath || null,
        });
      }
      // The SDK aborts a pending call when the turn is interrupted.
      if (opts.signal) {
        opts.signal.addEventListener('abort', () => {
          resolvePending(requestId, { behavior: 'deny', message: 'Interrupted.' }, { behavior: 'cancelled' });
        }, { once: true });
      }
    });
  }

  /** One SDK message → zero or more Crow chat events. */
  function translate(msg) {
    if (!msg || typeof msg !== 'object') return;
    switch (msg.type) {
      case 'system':
        if (msg.subtype === 'init') {
          sessionId = msg.session_id || sessionId;
          emit({
            kind: 'ready',
            sdk_session_id: msg.session_id || null,
            model: msg.model || null,
            cwd: msg.cwd || null,
            permission_mode: msg.permissionMode || null,
            claude_code_version: msg.claude_code_version || null,
            api_key_source: msg.apiKeySource || null,
          });
        } else if (msg.subtype === 'compact_boundary') {
          emit({ kind: 'notice', text: 'Conversation compacted.' });
        }
        return;
      case 'stream_event': {
        if (msg.parent_tool_use_id) return; // a subagent's stream: not the main bubble
        const ev = msg.event;
        if (ev && ev.type === 'content_block_delta' && ev.delta && ev.delta.type === 'text_delta') {
          emit({ kind: 'delta', text: ev.delta.text, index: ev.index });
        }
        return;
      }
      case 'assistant': {
        if (msg.parent_tool_use_id) return;
        const blocks = (msg.message && msg.message.content) || [];
        for (const b of blocks) {
          if (b.type === 'text' && b.text && b.text.trim()) {
            emit({ kind: 'assistant', text: b.text });
          } else if (b.type === 'tool_use') {
            const ev = { kind: 'tool_call', tool_id: b.id, tool_name: b.name, text: toolInputSummary(b.input) };
            if (b.name === 'AskUserQuestion') ev.questions = normalizeQuestions(b.input);
            emit(ev);
          }
        }
        return;
      }
      case 'user': {
        if (msg.parent_tool_use_id) return;
        const content = msg.message && msg.message.content;
        if (!Array.isArray(content)) return; // our own prompt echo; `user` was emitted on send
        for (const b of content) {
          if (b.type === 'tool_result') {
            emit({
              kind: 'tool_result',
              tool_id: b.tool_use_id,
              text: clip(contentText(b.content), MAX_TOOL_RESULT),
              is_error: !!b.is_error,
            });
          }
        }
        return;
      }
      case 'result': {
        const duration = typeof msg.duration_ms === 'number' ? msg.duration_ms
          : (turnStartedAt ? Date.now() - turnStartedAt : null);
        turnStartedAt = null;
        const ev = { kind: 'turn_end', duration_ms: duration, is_error: !!msg.is_error };
        if (typeof msg.total_cost_usd === 'number') ev.cost_usd = msg.total_cost_usd;
        if (msg.usage) ev.usage = msg.usage;
        if (msg.is_error && msg.subtype !== 'success') ev.text = msg.subtype;
        emit(ev);
        return;
      }
      default:
        return;
    }
  }

  async function run(prompt) {
    const opts = Object.assign({}, options, { canUseTool, includePartialMessages: true });
    if (sessionId) opts.resume = sessionId; // a restart after an error continues the conversation
    q = query({ prompt, options: opts });
    try {
      for await (const msg of q) translate(msg);
      emit({ kind: 'exit', reason: 'done' });
    } catch (e) {
      emit({ kind: 'error', text: String((e && e.message) || e) });
      emit({ kind: 'exit', reason: 'error' });
    } finally {
      // A turn that died mid-question can't be answered any more.
      for (const id of Array.from(pending.keys())) {
        resolvePending(id, { behavior: 'deny', message: 'The session ended.' }, { behavior: 'cancelled' });
      }
      q = null;
    }
  }

  function ensureRunning() {
    if (running) return;
    input = createInputQueue();
    running = run(input).finally(() => { running = null; input = null; });
  }

  /** One command line from crowd. Returns an error string, or null. */
  function handle(cmd) {
    if (!cmd || typeof cmd !== 'object') return 'command must be an object';
    switch (cmd.op) {
      case 'message': {
        // `content`: the SDK's user content blocks (text and images), from the
        // detached runner (crow#1618). `text` alone is the chat spike's.
        const content = Array.isArray(cmd.content) && cmd.content.length ? cmd.content : null;
        const text = typeof cmd.text === 'string' ? cmd.text : (content ? contentText(content) : '');
        if (!content && !text.trim()) return 'text required';
        ensureRunning();
        turnStartedAt = Date.now();
        emit({ kind: 'user', text });
        input.push({
          type: 'user',
          message: { role: 'user', content: content || text },
          parent_tool_use_id: null,
          session_id: sessionId || '',
        });
        return null;
      }
      case 'respond': {
        const p = pending.get(cmd.request_id);
        if (!p) return 'no pending request ' + cmd.request_id;
        if (cmd.behavior === 'deny') {
          const message = (typeof cmd.message === 'string' && cmd.message.trim())
            || (p.kind === 'question' ? 'The user declined to answer.' : 'The user denied this tool call.');
          resolvePending(cmd.request_id, { behavior: 'deny', message }, { behavior: 'deny', message });
          return null;
        }
        if (cmd.behavior !== 'allow') return 'behavior must be allow or deny';
        if (p.kind === 'question') {
          const problem = validateAnswers(p.questions, cmd.answers);
          if (problem) return problem;
          const answers = {};
          for (const qq of p.questions) answers[qq.question] = cmd.answers[qq.question];
          resolvePending(cmd.request_id,
            { behavior: 'allow', updatedInput: Object.assign({}, p.input, { answers }) },
            { behavior: 'allow', answers });
          return null;
        }
        resolvePending(cmd.request_id, { behavior: 'allow', updatedInput: p.input }, { behavior: 'allow' });
        return null;
      }
      case 'interrupt':
        if (q && typeof q.interrupt === 'function') {
          q.interrupt().catch((e) => emit({ kind: 'notice', text: 'Interrupt failed: ' + ((e && e.message) || e) }));
          emit({ kind: 'notice', text: 'Interrupted.' });
        }
        return null;
      default:
        return 'unknown op ' + cmd.op;
    }
  }

  function close() {
    if (input) input.close();
    if (q && typeof q.close === 'function') q.close();
  }

  return {
    handle,
    close,
    get done() { return running; },
    get pendingCount() { return pending.size; },
    // The live query, for the runner's `set_options` (crow#1618); null between queries.
    get query() { return q; },
  };
}

// ---------------------------------------------------------------------------
// Probe mode (crow#1616): which Claude account this environment signs in as.
//
// `node agent-runtime.mjs --probe --claude <path>` starts one isolated query,
// reads the account the CLI reports at initialisation, optionally its plan
// rate limits, prints one `probe` line and exits. No prompt is ever sent (the
// prompt is an async iterable that never yields), no model request is made,
// no session is persisted, no hook, tool or MCP server runs.

export const PROBE_DEADLINE_MS = 25_000;
export const PROBE_USAGE_TIMEOUT_MS = 4_000;
export const USAGE_METHOD = 'usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET';

/** Claude Code's managed MCP config; when present it forbids `strictMcpConfig`. */
export function managedMcpConfigPath(platform = process.platform) {
  if (platform === 'darwin') return '/Library/Application Support/ClaudeCode/managed-mcp.json';
  if (platform === 'linux') return '/etc/claude-code/managed-mcp.json';
  return null;
}

/**
 * The probe's environment: the account's environment (crowd built it with
 * `claudeProcessEnvironment`) with no IDE or claude.ai MCP connection, and no
 * tool download by a version-manager shim on every status check.
 */
export function probeEnv(env) {
  return Object.assign(stripInheritedSession(env), {
    ENABLE_CLAUDEAI_MCP_SERVERS: 'false',
    CLAUDE_CODE_AUTO_CONNECT_IDE: '0',
    CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL: '1',
    MISE_OFFLINE: '1',
  });
}

/** The isolated `query()` options of a probe. */
export function probeOptions({ claude, env, hasManagedMcp, abortController }) {
  const options = {
    pathToClaudeCodeExecutable: claude,
    persistSession: false,
    settingSources: ['user', 'project', 'local'],
    settings: { disableAllHooks: true },
    allowedTools: [],
    mcpServers: {},
    env: probeEnv(env),
    stderr: () => {},
  };
  if (!hasManagedMcp) options.strictMcpConfig = true;
  if (abortController) options.abortController = abortController;
  return options;
}

/** A prompt that never yields: the query initialises and waits, sending nothing. */
export function silentPrompt(signal) {
  return {
    async *[Symbol.asyncIterator]() {
      await new Promise((resolve) => {
        if (!signal) return;
        if (signal.aborted) resolve();
        else signal.addEventListener('abort', resolve, { once: true });
      });
    },
  };
}

function str(v) {
  return typeof v === 'string' && v.trim() ? v : null;
}

/** Only the plan rate limits of the usage answer, or null. */
export function planUsage(answer) {
  if (!answer || typeof answer !== 'object') return null;
  if (typeof answer.rate_limits_available !== 'boolean') return null;
  const limits = answer.rate_limits && typeof answer.rate_limits === 'object' ? answer.rate_limits : null;
  return { rate_limits_available: answer.rate_limits_available, rate_limits: limits };
}

function withTimeout(promise, ms, what) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(what + ' timed out')), ms); }),
  ]).finally(() => clearTimeout(timer));
}

/**
 * Run one probe. Resolves to the `probe` line's object; never throws (a
 * failure is `{type:'probe', ok:false, error}`).
 */
export async function runProbe({
  query, claude, env, hasManagedMcp = false,
  deadlineMs = PROBE_DEADLINE_MS, usageTimeoutMs = PROBE_USAGE_TIMEOUT_MS,
}) {
  const abortController = new AbortController();
  const deadline = setTimeout(() => abortController.abort(), deadlineMs);
  let q = null;
  try {
    const options = probeOptions({ claude, env, hasManagedMcp, abortController });
    q = query({ prompt: silentPrompt(abortController.signal), options });
    const aborted = new Promise((_, reject) => {
      abortController.signal.addEventListener('abort', () => reject(new Error('probe timed out')), { once: true });
    });
    const init = await Promise.race([q.initializationResult(), aborted]);
    const account = (init && init.account) || {};
    let usage = null;
    if (typeof q[USAGE_METHOD] === 'function') {
      try {
        usage = planUsage(await withTimeout(q[USAGE_METHOD]({ skipBehaviors: true }), usageTimeoutMs, 'usage'));
      } catch (_) {
        usage = null;
      }
    }
    return {
      type: 'probe',
      ok: true,
      account: {
        email: str(account.email),
        organization: str(account.organization),
        subscription_type: str(account.subscriptionType),
        token_source: str(account.tokenSource),
        api_key_source: str(account.apiKeySource),
        api_provider: str(account.apiProvider),
      },
      usage,
    };
  } catch (e) {
    return { type: 'probe', ok: false, error: String((e && e.message) || e) };
  } finally {
    clearTimeout(deadline);
    abortController.abort();
    if (q && typeof q.close === 'function') {
      try { q.close(); } catch (_) { /* already closed */ }
    }
  }
}

// --- The canonical bridge (crow#1617) ---

/** Image types the API takes as content blocks. */
export const IMAGE_MEDIA_TYPES = ['image/png', 'image/jpeg', 'image/gif', 'image/webp'];
/** The API's per-image limit, checked on the base64 data (stricter than on the bytes). */
export const MAX_IMAGE_BASE64_BYTES = 5 * 1024 * 1024;
/** How long an interrupt, and then a close, may take before the next step. */
export const INTERRUPT_TIMEOUT_MS = 10_000;
/** The SDK callback hooks the canonical bridge reports. They return `{}`, so they never change a decision. */
export const HOOK_EVENTS = ['Stop', 'SubagentStart', 'SubagentStop', 'Notification', 'PreCompact'];

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const BASE64_RE = /^[A-Za-z0-9+/]*={0,2}$/;

/**
 * A `message` command's `content` (text, or an array of text and base64
 * image blocks) → `{blocks, text, images}` for the SDK and the user item, or
 * `{error}`. An unsupported type or an image over the limit is an error, so
 * no turn starts.
 */
export function parseMessageContent(content) {
  const list = typeof content === 'string' ? [{ type: 'text', text: content }] : Array.isArray(content) ? content : null;
  if (!list) return { error: 'content must be text or an array of text and image blocks' };
  const blocks = [];
  const texts = [];
  const images = [];
  for (const raw of list) {
    const b = typeof raw === 'string' ? { type: 'text', text: raw } : raw;
    if (!b || typeof b !== 'object') return { error: 'every content block must be an object' };
    if (b.type === 'text') {
      if (typeof b.text !== 'string') return { error: 'a text block needs text' };
      if (!b.text) continue;
      blocks.push({ type: 'text', text: b.text });
      texts.push(b.text);
    } else if (b.type === 'image') {
      const src = b.source && typeof b.source === 'object' ? b.source : b;
      if (src.type !== undefined && src.type !== 'base64' && src !== b) return { error: 'images must be base64' };
      const mediaType = src.media_type;
      const data = src.data;
      if (!IMAGE_MEDIA_TYPES.includes(mediaType)) {
        return { error: `unsupported image type ${mediaType || '(none)'}: use PNG, JPEG, GIF or WebP` };
      }
      if (typeof data !== 'string' || !data) return { error: 'an image block needs base64 data' };
      if (data.length > MAX_IMAGE_BASE64_BYTES) return { error: 'the image is over the 5 MB limit' };
      if (!BASE64_RE.test(data) || data.length % 4 === 1) return { error: 'the image data is not base64' };
      const bytes = Buffer.from(data, 'base64');
      images.push({ media_type: mediaType, byte_length: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') });
      blocks.push({ type: 'image', source: { type: 'base64', media_type: mediaType, data } });
    } else {
      return { error: `unsupported content block ${b.type}` };
    }
  }
  if (!texts.join('').trim() && !images.length) return { error: 'content required' };
  return { blocks, text: texts.join('\n'), images };
}

// --- Attachments (crow#1631) ---

/**
 * The images one message may carry, counted as base64: below the API's
 * 32 MB request limit, with room left for the text and the conversation.
 */
export const MESSAGE_IMAGE_BUDGET_BYTES = 20 * 1024 * 1024;

/** The image type of `bytes` from their first bytes, or null: never from a file name. */
export function sniffImageType(bytes) {
  if (!bytes || bytes.length < 4) return null;
  const at = (i, list) => list.every((b, j) => bytes[i + j] === b);
  if (bytes.length >= 8 && at(0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return 'image/png';
  if (at(0, [0xff, 0xd8, 0xff])) return 'image/jpeg';
  if (bytes.length >= 6 && (at(0, [0x47, 0x49, 0x46, 0x38, 0x37, 0x61]) || at(0, [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]))) return 'image/gif';
  if (bytes.length >= 12 && at(0, [0x52, 0x49, 0x46, 0x46]) && at(8, [0x57, 0x45, 0x42, 0x50])) return 'image/webp';
  return null;
}

/** Base64 length of `n` bytes. */
const base64Length = (n) => 4 * Math.ceil(n / 3);

/**
 * Files sent with a message (absolute paths crowd resolved inside the
 * session's artifact folder) → what Claude gets. Every path is listed in the
 * text, so Claude can open any of them. Each PNG, JPEG, GIF or WebP, sniffed
 * from its bytes, also goes as a base64 image block, while the message's
 * images stay within `budget` and each within the API's 5 MB. The rest go as
 * their path only, each with a note saying why.
 *
 * Returns `{text, images: [{block, name}], notes: [{path, name, reason, text}]}`,
 * or `{error}` for a malformed list.
 */
export function attachmentContent(text, attachments, {
  readFile = readFileSync, fileSize = (p) => statSync(p).size, readHead = readFileHead,
  budget = MESSAGE_IMAGE_BUDGET_BYTES,
} = {}) {
  if (!Array.isArray(attachments)) return { error: 'attachments must be an array of file paths' };
  const files = [];
  for (const a of attachments) {
    const path = typeof a === 'string' ? a : a && typeof a === 'object' ? a.path : null;
    if (typeof path !== 'string' || !isAbsolute(path)) return { error: 'every attachment needs an absolute path' };
    const name = a && typeof a === 'object' && typeof a.name === 'string' && a.name ? a.name : basename(path);
    files.push({ path, name });
  }
  const images = [];
  const notes = [];
  let used = 0;
  const pathOnly = (f, reason, why) => notes.push({ path: f.path, name: f.name, reason, text: `${f.name} ${why}, so Claude gets its path only.` });
  for (const f of files) {
    let bytes;
    try {
      // Too big to be an image block: its path is enough, and only its
      // first bytes are read, to say why. Anything read whole is at most
      // the 5 MB image limit.
      if (base64Length(fileSize(f.path)) > MAX_IMAGE_BASE64_BYTES) {
        const head = readHead(f.path, 16);
        if (sniffImageType(head)) pathOnly(f, 'over_image_limit', 'is over the 5 MB image limit');
        else pathOnly(f, 'not_image', 'isn\'t a PNG, JPEG, GIF or WebP image');
        continue;
      }
      bytes = readFile(f.path);
    } catch (e) {
      pathOnly(f, 'unreadable', `couldn't be read (${(e && e.code) || (e && e.message) || e})`);
      continue;
    }
    const mediaType = sniffImageType(bytes);
    if (!mediaType) { pathOnly(f, 'not_image', 'isn\'t a PNG, JPEG, GIF or WebP image'); continue; }
    const data = Buffer.from(bytes).toString('base64');
    if (data.length > MAX_IMAGE_BASE64_BYTES) { pathOnly(f, 'over_image_limit', 'is over the 5 MB image limit'); continue; }
    if (used + data.length > budget) {
      pathOnly(f, 'over_budget', `would take this message's images over ${Math.round(budget / (1024 * 1024))} MB`);
      continue;
    }
    used += data.length;
    images.push({ block: { type: 'image', source: { type: 'base64', media_type: mediaType, data } }, name: f.name });
  }
  const list = files.length ? ['Attached files:', ...files.map((f) => `- ${f.path}`)].join('\n') : '';
  const body = typeof text === 'string' ? text.replace(/\s+$/, '') : '';
  return { text: body && list ? `${body}\n\n${list}` : body || list, images, notes };
}

// The first `n` bytes of a file, without reading the rest.
function readFileHead(path, n) {
  const fd = openSync(path, 'r');
  try {
    const buf = Buffer.alloc(n);
    return buf.subarray(0, readSync(fd, buf, 0, n, 0));
  } finally {
    closeSync(fd);
  }
}

// --- Models (crow#1631) ---

/**
 * `initializationResult().models` → the catalog crowd and the composer's
 * pickers read: each model's id, name, effort levels and whether it has auto
 * mode. Entries without an id are dropped.
 */
export function modelCatalog(init) {
  const models = init && Array.isArray(init.models) ? init.models : [];
  const out = [];
  for (const m of models) {
    if (!m || typeof m.value !== 'string' || !m.value) continue;
    const levels = Array.isArray(m.supportedEffortLevels)
      ? m.supportedEffortLevels.filter((l) => EFFORT_LEVELS.includes(l)) : [];
    const entry = {
      value: m.value,
      display_name: typeof m.displayName === 'string' && m.displayName ? m.displayName : m.value,
      description: typeof m.description === 'string' ? m.description : '',
      supported_effort_levels: m.supportsEffort === false ? [] : levels,
      supports_auto_mode: m.supportsAutoMode === true,
    };
    if (typeof m.resolvedModel === 'string' && m.resolvedModel) entry.resolved_model = m.resolvedModel;
    out.push(entry);
  }
  return out;
}

/**
 * Claude's suggestions re-targeted to this session: what "Always allow"
 * grants. Without suggestions it grants nothing, so it isn't offered; a
 * made-up rule for the whole tool would allow far more than the ask (every
 * Bash command after one `make`).
 */
export function sessionPermissionUpdates(suggestions) {
  return (Array.isArray(suggestions) ? suggestions : [])
    .filter((s) => s && typeof s === 'object')
    .map((s) => ({ ...s, destination: 'session' }));
}

/** An approval's decision → the SDK's `PermissionResult`. */
export function permissionResultFromDecision({ toolName, decision, input, toolUseID, suggestions, feedback }) {
  if (decision === 'accept' || decision === 'accept_for_session') {
    // With nothing suggested there is nothing to keep: a plain accept.
    const grants = decision === 'accept_for_session' ? sessionPermissionUpdates(suggestions) : [];
    const result = {
      behavior: 'allow',
      updatedInput: input,
      toolUseID,
      decisionClassification: grants.length ? 'user_permanent' : 'user_temporary',
    };
    if (grants.length) {
      result.updatedPermissions = grants;
    } else if (toolName === 'ExitPlanMode' && Array.isArray(suggestions) && suggestions.length) {
      // Leaving plan mode the way the terminal does: its own setMode suggestion.
      result.updatedPermissions = suggestions;
    }
    return result;
  }
  // Feedback goes only with a decline; a cancel ends the turn, so there is
  // nothing for the agent to act on.
  const text = decision === 'decline' && typeof feedback === 'string' ? feedback.trim() : '';
  const result = {
    behavior: 'deny',
    message: text ? `The user declined this tool call and said:\n${text}`
      : decision === 'cancel' ? CANCEL_MESSAGE : DECLINE_MESSAGE,
    toolUseID,
    decisionClassification: 'user_reject',
  };
  if (decision === 'cancel') result.interrupt = true;
  return result;
}

/** What Claude reads for a decline without feedback, and for a cancel. */
export const DECLINE_MESSAGE = 'User declined tool execution.';
export const CANCEL_MESSAGE = 'User cancelled tool execution.';

/** The decisions `respond` takes for an approval, as the error names them. */
export const DECISIONS = ['accept', 'accept_for_session', 'decline', 'cancel'];

function normalizeDecision(d) {
  if (d === 'acceptForSession') return 'accept_for_session';
  return DECISIONS.includes(d) ? d : null;
}

/**
 * Answers keyed by question id (the contract's `{q1: ["Red"]}`; the question's
 * text works too) → `{sdk, contract}`, where `sdk` is what AskUserQuestion
 * takes (`{question text: "Red, Blue"}`), or `{error}`.
 */
export function answersForQuestions(questions, originalInput, answers) {
  if (!answers || typeof answers !== 'object' || Array.isArray(answers)) return { error: 'answers must be an object' };
  const originals = originalInput && Array.isArray(originalInput.questions) ? originalInput.questions : [];
  const sdk = {};
  const contract = {};
  const asked = [];
  questions.forEach((q, i) => {
    const text = String((originals[i] && originals[i].question) || q.question);
    asked.push({ question: text });
    let v = answers[q.id] !== undefined ? answers[q.id] : answers[text];
    if (typeof v === 'string') v = [v];
    const picked = Array.isArray(v) ? v.filter((x) => typeof x === 'string' && x.trim()).map((x) => x.trim()) : [];
    if (!picked.length) return;
    contract[q.id] = picked;
    sdk[text] = picked.join(', ');
  });
  const problem = validateAnswers(asked, sdk);
  return problem ? { error: problem } : { sdk, contract };
}

/**
 * The bridge for `--protocol canonical`: one long-lived `query()` fed by a
 * streaming-input queue, the runtime event contract on the way out.
 *
 * @param {object} deps
 * @param {Function} deps.query      The SDK's `query` (or a fake).
 * @param {Function} deps.emit       Called with one event envelope per line.
 * @param {string}   deps.sessionId  The Crow session's UUID, on every event.
 * @param {object}  [deps.options]   `query` options (`sidecarOptions`); the
 *   bridge adds `canUseTool`, its hooks, partial messages and subagent text.
 * @param {string}  [deps.sdkVersion]
 * @param {object}  [deps.clock]     `{now, setTimeout, clearTimeout}`; tests pass a fake.
 * @param {object}  [deps.limits]    Tool input/output caps (tests pass small ones).
 * @param {number}  [deps.stallMs]
 * @param {number}  [deps.interruptTimeoutMs]
 * @param {object}  [deps.files]     `{readFile, fileSize, budget}` for attachments; tests pass fakes.
 * @param {Function} [deps.onPermissionMode]  Called with the mode whenever Claude Code reports a new one.
 */
export function createCanonicalBridge({
  query, emit, sessionId, options = {}, sdkVersion = null, clock, limits, stallMs,
  interruptTimeoutMs = INTERRUPT_TIMEOUT_MS, files, onPermissionMode = () => {},
}) {
  const timers = clock || { now: () => Date.now(), setTimeout: (f, ms) => setTimeout(f, ms), clearTimeout: (h) => clearTimeout(h) };
  let input = null;
  let q = null;
  let running = null;
  let stopping = false;
  let resumeId = options.resume || null;
  // request id → { resolve, toolName, input, toolUseID, suggestions, kind, questions, turnId }
  const pending = new Map();
  // Commands are applied once: a message resent with the same id is ignored.
  const seenCommands = new Set();
  let escalation = null; // { turnId, handles }
  let stallStop = null; // { query, handles, answered }: stopping a stalled query
  // While a query being closed or killed ends, new messages wait here and go
  // to the next query, which resumes the conversation by id. Sent into the
  // ending query, they would be cancelled with it.
  let holding = null; // { query, messages: [] }
  // The live query's `initializationResult()`, read once per query.
  let initInfo = null; // { query, promise }
  // The permission mode Claude Code last reported, for `onPermissionMode`.
  let lastMode = null;

  const translator = createRuntimeTranslator({
    sessionId, emit, sdkVersion, clock: timers, limits, stallMs,
    onTurnClosed: (turnId) => { if (escalation && escalation.turnId === turnId) clearEscalation(); },
    // Claude Code's own cancel (`cancel_async_message`), not in the SDK's
    // published types, so it is feature-detected. Without it, or when the
    // message is already running, the steer stays queued and Claude's echo
    // or command_lifecycle settles it.
    withdrawMessages: (uuids) => {
      const current = q;
      if (!current || typeof current.cancelAsyncMessage !== 'function') return;
      for (const uuid of uuids) {
        Promise.resolve()
          .then(() => current.cancelAsyncMessage(uuid))
          .then((cancelled) => { if (cancelled === true) translator.messageWithdrawn(uuid); })
          .catch(() => {});
      }
    },
    onStalled: (turnId) => stopStalled(turnId),
    onConversation: (id) => { resumeId = id; },
  });

  function settle(requestId, outcome, result) {
    const p = pending.get(requestId);
    if (!p) return false;
    pending.delete(requestId);
    translator.requestResolved(requestId, outcome);
    p.resolve(result);
    return true;
  }

  function canUseTool(toolName, toolInput, opts = {}) {
    const toolUseID = opts.toolUseID || randomUUID();
    const requestId = ids.request(toolUseID);
    // The same call asked twice: only the newest ask can be answered.
    if (pending.has(requestId)) settle(requestId, { status: 'cancelled' }, { behavior: 'deny', message: 'Asked again.', toolUseID });
    return new Promise((resolve) => {
      const req = translator.requestOpened({
        toolName, input: toolInput, toolUseID, agentID: opts.agentID, decisionReason: opts.decisionReason,
        blockedPath: opts.blockedPath,
        // Claude Code may hide "Always allow"; with nothing suggested, it would grant nothing.
        offerAlwaysAllow: !opts.suppressAlwaysAllowRule && sessionPermissionUpdates(opts.suggestions).length > 0,
      });
      pending.set(requestId, {
        resolve, toolName, input: toolInput, toolUseID, suggestions: opts.suggestions,
        kind: req.kind, questions: req.questions || [], turnId: req.turn_id,
      });
      // The SDK aborts a pending call when the turn is interrupted. That is
      // a cancel: Claude reads the same answer as for the operator's Cancel.
      if (opts.signal) {
        const abort = () => settle(requestId, { status: 'cancelled', decision: 'cancel' },
          permissionResultFromDecision({ toolName, decision: 'cancel', input: toolInput, toolUseID }));
        if (opts.signal.aborted) abort();
        else opts.signal.addEventListener('abort', abort, { once: true });
      }
    });
  }

  function hooks() {
    const merged = { ...(options.hooks || {}) };
    for (const name of HOOK_EVENTS) {
      merged[name] = [...(merged[name] || []), {
        hooks: [async (hookInput) => {
          try { translator.hook(name, hookInput || {}); } catch (_) { /* a report never fails a hook */ }
          return {};
        }],
      }];
    }
    return merged;
  }

  function clearEscalation() {
    if (!escalation) return;
    for (const h of escalation.handles) timers.clearTimeout(h);
    escalation = null;
  }

  // Interrupt, then close after a timeout, then report a close that hangs
  // too, so the UI can offer Force stop (which kills the process group).
  function escalate(turnId, liveQuery, done) {
    escalation = { turnId, handles: [] };
    const mine = escalation;
    mine.handles.push(timers.setTimeout(() => {
      if (escalation !== mine || translator.openTurnId !== turnId) return;
      holdUntilEnded(liveQuery);
      try { if (typeof liveQuery.close === 'function') liveQuery.close(); } catch (_) { /* reported below if it hangs */ }
      mine.handles.push(timers.setTimeout(() => {
        if (escalation !== mine) return;
        escalation = null;
        if (done.finished) return;
        translator.notice('warning', 'interrupt_unresponsive',
          'Claude Code did not stop after an interrupt. Force stop ends its process.', { turnId });
      }, interruptTimeoutMs));
    }, interruptTimeoutMs));
  }

  /**
   * The watchdog failed a turn whose model request went silent. Stop the
   * query the way an operator's interrupt does (escalate): interrupt, close
   * when the interrupt gets no answer, then report a close that hangs too.
   * The turn is already closed, so the interrupt's answer, not the turn's
   * close, says it worked. It has its own slot, so an interrupt of a later
   * turn still escalates.
   */
  function stopStalled(turnId) {
    const liveQuery = q;
    if (!liveQuery || typeof liveQuery.interrupt !== 'function') return;
    clearStallStop();
    const mine = { query: liveQuery, handles: [], answered: false };
    stallStop = mine;
    const done = liveQuery.done || { finished: false };
    Promise.resolve()
      .then(() => liveQuery.interrupt())
      .then(() => { mine.answered = true; if (stallStop === mine) clearStallStop(); }, () => {});
    mine.handles.push(timers.setTimeout(() => {
      if (stallStop !== mine || mine.answered || done.finished) return;
      holdUntilEnded(liveQuery);
      try { if (typeof liveQuery.close === 'function') liveQuery.close(); } catch (_) { /* reported below if it hangs */ }
      mine.handles.push(timers.setTimeout(() => {
        if (stallStop !== mine) return;
        stallStop = null;
        if (done.finished) return;
        translator.notice('warning', 'interrupt_unresponsive',
          'Claude Code did not stop after its model request stalled. Force stop ends its process.', { turnId });
      }, interruptTimeoutMs));
    }, interruptTimeoutMs));
  }

  function clearStallStop() {
    if (!stallStop) return;
    for (const h of stallStop.handles) timers.clearTimeout(h);
    stallStop = null;
  }

  /** Messages wait from now until `liveQuery` (closed or killed) has ended. */
  function holdUntilEnded(liveQuery) {
    if (!liveQuery || (liveQuery.done && liveQuery.done.finished)) return;
    if (!holding || holding.query !== liveQuery) holding = { query: liveQuery, messages: holding ? holding.messages : [] };
  }

  /** The held messages go to a new query, in the order they came. */
  function releaseHeld() {
    if (!holding) return;
    const { messages } = holding;
    holding = null;
    if (stopping) return;
    for (const m of messages) deliver(m);
  }

  async function run(prompt) {
    const opts = {
      ...options, canUseTool, includePartialMessages: true, forwardSubagentText: true, hooks: hooks(),
    };
    if (resumeId) opts.resume = resumeId;
    translator.queryStarted({ resumed: !!opts.resume });
    const liveQuery = query({ prompt, options: opts });
    const done = { finished: false };
    q = liveQuery;
    q.done = done;
    let error = null;
    try {
      for await (const msg of liveQuery) {
        translator.frame(msg);
        const mode = translator.permissionMode;
        if (mode && mode !== lastMode) {
          lastMode = mode;
          try { onPermissionMode(mode); } catch (_) { /* a report never breaks the stream */ }
        }
      }
    } catch (e) {
      error = e;
    } finally {
      done.finished = true;
      translator.queryEnded({ error, stopping });
      // A call that died mid-question can't be answered any more.
      for (const id of Array.from(pending.keys())) {
        settle(id, { status: 'cancelled' }, { behavior: 'deny', message: 'The session ended.' });
      }
      if (q === liveQuery) q = null;
      clearEscalation();
      if (stallStop && stallStop.query === liveQuery) clearStallStop();
    }
  }

  function ensureRunning() {
    if (running) return;
    input = createInputQueue();
    running = run(input).finally(() => {
      running = null;
      input = null;
      releaseHeld();
    });
  }

  /** A checked message into the query: a new turn, a steer or a queued one. */
  function deliver({ id, parsed, mode }) {
    ensureRunning();
    const { delivery } = translator.userMessage({ uuid: id, text: parsed.text, images: parsed.images, mode });
    const msg = {
      type: 'user',
      message: { role: 'user', content: parsed.blocks },
      parent_tool_use_id: null,
      session_id: resumeId || '',
      uuid: id,
    };
    if (delivery === 'steer') msg.priority = 'next';
    else if (delivery === 'queue') msg.priority = 'later';
    input.push(msg);
  }

  function remember(commandId) {
    seenCommands.add(commandId);
    if (seenCommands.size > 4096) seenCommands.delete(seenCommands.values().next().value);
  }

  /** One command line from crowd. Returns an error string, or null. */
  function handle(cmd) {
    if (!cmd || typeof cmd !== 'object') return 'command must be an object';
    if (stopping) return 'the sidecar is stopping';
    switch (cmd.op) {
      case 'message': {
        const id = cmd.command_id;
        if (typeof id !== 'string' || !UUID_RE.test(id)) return 'command_id must be a UUID';
        if (seenCommands.has(id)) return null;
        const mode = cmd.mode === undefined ? 'start' : cmd.mode;
        if (!['start', 'steer', 'queue'].includes(mode)) return 'mode must be start, steer or queue';
        let content = cmd.content !== undefined ? cmd.content : cmd.text;
        let attached = null;
        if (cmd.attachments !== undefined && cmd.attachments !== null) {
          // Files by path (crow#1631): their paths go in the text, images
          // also as blocks. Read now, so a resend reads nothing twice.
          const asText = typeof content === 'string' ? content
            : Array.isArray(content) ? null : content === undefined ? '' : content;
          attached = attachmentContent(asText === null ? '' : asText, cmd.attachments, files);
          if (attached.error) return attached.error;
          // Blocks already given stay first; the text with the paths, then the images.
          const blocks = asText === null ? content.slice() : [];
          if (attached.text) blocks.push({ type: 'text', text: attached.text });
          for (const image of attached.images) blocks.push(image.block);
          content = blocks;
        }
        const parsed = parseMessageContent(content);
        if (parsed.error) return parsed.error;
        if (attached && attached.images.length) {
          // The user item names each uploaded image, so the timeline can show it.
          const first = parsed.images.length - attached.images.length;
          attached.images.forEach((image, i) => { parsed.images[first + i].name = image.name; });
        }
        remember(id);
        if (holding) holding.messages.push({ id, parsed, mode });
        else deliver({ id, parsed, mode });
        for (const note of attached ? attached.notes : []) {
          translator.notice(note.reason === 'not_image' ? 'info' : 'warning', 'attachment_as_path', note.text,
            { data: { path: note.path, reason: note.reason } });
        }
        return null;
      }
      case 'respond': {
        const p = pending.get(cmd.request_id);
        if (!p) return 'no pending request ' + cmd.request_id;
        const decision = normalizeDecision(cmd.decision);
        if (!decision) return `decision must be one of ${DECISIONS.join(', ')} (got ${JSON.stringify(cmd.decision)})`;
        const feedback = typeof cmd.feedback === 'string' && cmd.feedback.trim() ? cmd.feedback.trim() : undefined;
        if (p.kind === 'user_input' && (decision === 'accept' || decision === 'accept_for_session')) {
          const parsed = answersForQuestions(p.questions, p.input, cmd.answers);
          if (parsed.error) return parsed.error;
          settle(cmd.request_id, { status: 'resolved', answers: parsed.contract }, {
            behavior: 'allow',
            updatedInput: { ...p.input, answers: parsed.sdk },
            toolUseID: p.toolUseID,
          });
          return null;
        }
        if (p.kind !== 'user_input' && decision === 'accept_for_session' && !translator.request(cmd.request_id)?.offered_decisions?.includes('accept_for_session')) {
          return 'accept_for_session is not offered for this request';
        }
        settle(cmd.request_id, { status: 'resolved', decision, feedback: decision === 'decline' ? feedback : undefined },
          permissionResultFromDecision({
            toolName: p.toolName, decision, input: p.input, toolUseID: p.toolUseID, suggestions: p.suggestions,
            feedback: decision === 'decline' ? feedback : undefined,
          }));
        return null;
      }
      case 'interrupt': {
        const turnId = translator.openTurnId;
        const liveQuery = q;
        if (!turnId || !liveQuery) return null; // nothing is running
        translator.interruptRequested();
        Promise.resolve()
          .then(() => liveQuery.interrupt())
          .then((receipt) => translator.interruptReceipt(receipt),
            (e) => translator.notice('warning', 'interrupt_failed', `Interrupt failed: ${(e && e.message) || e}`));
        if (!escalation) escalate(turnId, liveQuery, liveQuery.done || { finished: false });
        return null;
      }
      case 'get_usage': {
        ensureRunning();
        const liveQuery = q;
        const fn = liveQuery && liveQuery.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET;
        if (typeof fn !== 'function') { translator.usageReport(null); return null; }
        Promise.resolve()
          .then(() => fn.call(liveQuery, { skipBehaviors: true }))
          .then((r) => translator.usageReport(r), () => translator.usageReport(null));
        return null;
      }
      default:
        return 'unknown op ' + cmd.op;
    }
  }

  /**
   * Claude Code's `initializationResult()` for the live query: its models,
   * among the rest. Starts the query when none runs (Claude Code starts, and
   * nothing goes to the model), as `get_usage` does, unless `start` is false:
   * then it rejects when no query runs. Rejects while a killed or closed
   * query is still ending.
   */
  function initializationResult({ start = true } = {}) {
    if (stopping) return Promise.reject(new Error('the sidecar is stopping'));
    if (holding) return Promise.reject(new Error('Claude Code is restarting'));
    if (!start && (!running || !q)) return Promise.reject(new Error("Claude Code isn't running"));
    ensureRunning();
    const liveQuery = q;
    if (!liveQuery || typeof liveQuery.initializationResult !== 'function') {
      return Promise.reject(new Error('this Claude Code does not report its models'));
    }
    if (!initInfo || initInfo.query !== liveQuery) {
      const promise = Promise.resolve().then(() => liveQuery.initializationResult());
      initInfo = { query: liveQuery, promise };
      // A failed read is tried again next time.
      promise.catch(() => { if (initInfo && initInfo.promise === promise) initInfo = null; });
    }
    return initInfo.promise;
  }

  /** A command crowd sent that the bridge refused: a notice, so crowd can tell the operator. */
  function commandError(cmd, text) {
    const data = {};
    if (cmd && typeof cmd === 'object') {
      if (typeof cmd.op === 'string') data.op = cmd.op;
      if (typeof cmd.command_id === 'string') data.command_id = cmd.command_id;
      if (typeof cmd.request_id === 'string') data.request_id = cmd.request_id;
    }
    translator.notice('error', 'command_error', text, { data, turnId: null });
  }

  function close() {
    stopping = true;
    if (input) input.close();
    if (q && typeof q.close === 'function') q.close();
  }

  /** Stop: close the query, wait for it (at most `waitMs`), then say the session ended. */
  async function shutdown(waitMs = 5000) {
    close();
    const done = running;
    if (done) {
      let handle;
      await Promise.race([done, new Promise((r) => { handle = setTimeout(r, waitMs); })]);
      clearTimeout(handle);
    }
    translator.sessionEnded('stopped');
  }

  return {
    handle,
    commandError,
    close,
    shutdown,
    /** The live query is being killed (Force stop): messages wait for its end. */
    holdUntilQueryEnds() { holdUntilEnded(q); },
    initializationResult,
    get done() { return running; },
    /** The live query, for `setPermissionMode` and `setModel`; null between queries. */
    get query() { return q; },
    get pendingCount() { return pending.size; },
    get pendingRequestIds() { return Array.from(pending.keys()); },
    /** Messages held for the next query, plus those Claude Code holds but hasn't run. */
    get waitingMessages() { return (holding ? holding.messages.length : 0) + translator.waitingMessages; },
    get translator() { return translator; },
  };
}
