// The Agent SDK runtime's sidecar (crow#1615; first built as the crow#1524
// spike, ADR 0033).
//
// The bridge between one Claude Agent SDK `query()` and crowd.
// `createCanonicalBridge` (crow#1617) speaks the runtime event contract (ADR
// 0035): `runtime-events.mjs` translates every SDK message, and this file owns
// the query, the commands (messages with images, steering and queueing,
// approvals and answers, interrupt, usage) and the deferred `canUseTool`
// calls. The detached runner (`runner.mjs`) and the stdio sidecar
// (`sidecar.mjs`) both drive it.
//
// crowd relays events without knowing a single SDK message type, and SDK
// churn stays in the sidecar. `query` is injected so the tests can drive the
// bridge with a fake.

import { createHash, randomUUID } from 'node:crypto';
import { closeSync, existsSync, openSync, readFileSync, readSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename, isAbsolute, join } from 'node:path';
import {
  COMPONENT_TOOL_NAME, componentHookAllow, componentServerProblem, isOwnComponentCall, withComponentServer,
} from './components.mjs';
import { sniffImageType, viewedImageSaver } from './image-files.mjs';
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

// crowd may also have been started from inside a host terminal that tracks
// the agents run in it (crow#1797). cmux exports `CMUX_SURFACE_ID` and
// `CMUX_SOCKET_PATH`, and its `claude` wrapper, when those name a live cmux
// socket, adds `--session-id` and `--settings` (cmux's notification hooks) to
// every `claude` it starts. A review passes its settings with
// `--initialize-fields=settings` (crow#1759), which Claude Code refuses next to
// `--settings`, so the review exits at launch. Every variable with one of
// these prefixes is removed. The same list as crowd's
// `AgentRuntimeEnvironment.hostTerminalVariablePrefixes`; a Swift test keeps
// the two equal. Without them the wrapper passes through to the real CLI.
export const HOST_TERMINAL_VAR_PREFIXES = ['CMUX_'];

/** A copy of `env` without the parent-session and host-terminal variables. */
export function stripInheritedSession(env) {
  const out = { ...env };
  for (const k of INHERITED_SESSION_VARS) delete out[k];
  for (const k of Object.keys(out)) {
    if (HOST_TERMINAL_VAR_PREFIXES.some((p) => k.startsWith(p))) delete out[k];
  }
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
 * permission mode, the effort, the thinking display, whether the settings'
 * hooks run (`disableSettingsHooks: false` turns Crow's own hooks back on),
 * and Claude in Chrome (`chrome`: see `chromeExtraArgs`).
 */
/** The SDK's `PermissionMode`, `EffortLevel` and adaptive-thinking `display` values. */
export const PERMISSION_MODES = ['default', 'acceptEdits', 'bypassPermissions', 'plan', 'dontAsk', 'auto'];
export const EFFORT_LEVELS = ['low', 'medium', 'high', 'xhigh', 'max'];
export const THINKING_DISPLAYS = ['summarized', 'omitted'];

/**
 * How every query hands its inline `settings` to Claude Code (crow#1759):
 * over stdin once it has started, not as `--settings` on its command line.
 * A review's flag settings carry Crow's hook block and the bundled allowlist
 * (`ReviewSDKLaunch`), and a command line is readable by every user of the
 * machine. Agent SDK 0.3.345 deprecated leaving this unset, and a later
 * release makes `'initialize'` the default.
 *
 * It needs Claude Code `CLAUDE_CODE_MIN` or newer: an older one exits at
 * startup with an unknown-option error. crowd's host check refuses one
 * (`AgentRuntimeHost.claudeMinimum`), so it never gets that far. With no
 * inline settings nothing is sent, so a query without any is unchanged.
 */
export const SETTINGS_DELIVERY = 'initialize';

/**
 * The oldest Claude Code the bundle can drive: 2.1.327 reads inline settings
 * over stdin (`SETTINGS_DELIVERY`). It also covers 2.1.326, the oldest that
 * reads `mcpServers` there, the SDK's default since 0.3.333 (the runner and
 * the probes pass only in-process servers or none, which it doesn't affect).
 * crowd's copy is `AgentRuntimeHost.claudeMinimum`; a test keeps them equal.
 */
export const CLAUDE_CODE_MIN = '2.1.327';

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

/**
 * Claude Code's global config file, as the spawned `claude` resolves it:
 * `.claude.json` in `$CLAUDE_CONFIG_DIR` (an account's own config folder),
 * else in the home folder.
 */
export function claudeGlobalConfigPath(env, home = homedir()) {
  const dir = typeof env.CLAUDE_CONFIG_DIR === 'string' ? env.CLAUDE_CONFIG_DIR.trim() : '';
  return join(dir || home, '.claude.json');
}

/**
 * Whether the operator turned on Claude in Chrome's "Enabled by default"
 * (`/chrome` in a terminal `claude`; `claudeInChromeDefaultEnabled` in the
 * global config). An interactive `claude` follows it on its own; one the SDK
 * spawns doesn't, and has no Chrome tools without `--chrome` (crow#1682). A
 * missing or unreadable file, or the key unset, reads as off.
 */
export function chromeEnabledByDefault(env, { readFile = readFileSync, home } = {}) {
  try {
    const config = JSON.parse(readFile(claudeGlobalConfigPath(env, home), 'utf8'));
    return !!config && config.claudeInChromeDefaultEnabled === true;
  } catch (_) {
    return false;
  }
}

/**
 * The `extraArgs` (CLI flags) for a Claude in Chrome choice: `true` is
 * `--chrome`, `false` is `--no-chrome`, anything else leaves the flag out.
 * Without a claude.ai sign-in (an API key, a gateway) Claude Code ignores
 * `--chrome` and starts without the tools.
 */
export function chromeExtraArgs(chrome) {
  if (chrome === true) return { chrome: null };
  if (chrome === false) return { 'no-chrome': null };
  return {};
}

export function sidecarOptions({
  cwd, claude, resume, model, env, permissionMode = 'default', effort, thinkingDisplay,
  disableSettingsHooks = true, chrome,
}) {
  const childEnv = stripInheritedSession(env);
  const options = {
    cwd,
    env: childEnv,
    systemPrompt: { type: 'preset', preset: 'claude_code' },
    settingSources: ['user', 'project', 'local'],
    permissionMode,
    // A suggested next message after each turn (crow#1734). The stdio
    // session has no setting for it; the runner's is `runnerQueryOptions`.
    promptSuggestions: true,
    settingsDelivery: SETTINGS_DELIVERY,
  };
  if (disableSettingsHooks) options.settings = { disableAllHooks: true };
  if (claude) options.pathToClaudeCodeExecutable = claude;
  if (resume) options.resume = resume;
  if (model) options.model = model;
  if (effort) options.effort = effort;
  if (thinkingDisplay) options.extraArgs = { ...(options.extraArgs || {}), 'thinking-display': thinkingDisplay };
  const chromeArgs = chromeExtraArgs(chrome);
  if (Object.keys(chromeArgs).length) options.extraArgs = { ...(options.extraArgs || {}), ...chromeArgs };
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

/**
 * Check a question's answers: every question answered, keyed by its text. A
 * value is a label, several labels joined with ", ", or the operator's own
 * words; the SDK takes all three.
 */
export function validateAnswers(questions, answers) {
  if (!answers || typeof answers !== 'object' || Array.isArray(answers)) return 'answers must be an object';
  for (const q of questions) {
    const v = answers[q.question];
    if (typeof v !== 'string' || !v.trim()) return 'unanswered: ' + q.question;
  }
  return null;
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
/** How long Claude Code may take to say which model and effort are in effect. */
export const APPLIED_TIMEOUT_MS = 3_000;
/** How long the read of a session whose Claude Code isn't running may take. */
export const IDLE_READ_TIMEOUT_MS = 10_000;
export const USAGE_METHOD = 'usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET';

/** Claude Code's managed MCP config; when present it forbids `strictMcpConfig`. */
export function managedMcpConfigPath(platform = process.platform) {
  if (platform === 'darwin') return '/Library/Application Support/ClaudeCode/managed-mcp.json';
  if (platform === 'linux') return '/etc/claude-code/managed-mcp.json';
  return null;
}

/** Whether this machine has a managed MCP config. */
export function managedMcpInstalled() {
  const path = managedMcpConfigPath();
  return !!path && existsSync(path);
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
    settingsDelivery: SETTINGS_DELIVERY,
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
/** How long a task stop waits for the task's end (crow#1697). Claude Code answers in well under a second. */
export const STOP_TASK_TIMEOUT_MS = 5_000;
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

export { sniffImageType };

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
 * or `{error}` for a malformed list. `agent` names who gets the paths in a
 * note: Claude, or Codex for codex-bridge.mjs.
 */
export function attachmentContent(text, attachments, {
  readFile = readFileSync, fileSize = (p) => statSync(p).size, readHead = readFileHead,
  budget = MESSAGE_IMAGE_BUDGET_BYTES, agent = 'Claude',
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
  const pathOnly = (f, reason, why) => notes.push({ path: f.path, name: f.name, reason, text: `${f.name} ${why}, so ${agent} gets its path only.` });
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
 * The model and effort the query's next message runs on, as Claude Code says
 * (`get_settings`' `applied`): what a session that chose none gets from the
 * settings files, the environment and the model's own default. The catalog's
 * `default` row can't say it, since it ignores a `model` in the settings.
 *
 * `getSettings` isn't in the SDK's types. Null when this SDK or Claude Code
 * lacks it, or it doesn't answer in time. Only these values leave here, with
 * `ultracode` when Claude Code reports it:
 * the rest of the answer is the merged settings, which can hold keys.
 */
export async function appliedOptions(query, timeoutMs = APPLIED_TIMEOUT_MS) {
  if (!query || typeof query.getSettings !== 'function') return null;
  try {
    const settings = await withTimeout(query.getSettings(), timeoutMs, 'settings');
    const applied = settings && settings.applied;
    if (!applied || typeof applied !== 'object') return null;
    const out = { model: str(applied.model), effort: str(applied.effort) };
    if (typeof applied.ultracode === 'boolean') out.ultracode = applied.ultracode;
    return out;
  } catch (_) {
    return null;
  }
}

/**
 * The options of the query that reads a session's models and defaults before
 * its Claude Code runs: the session's folder, environment, settings, model
 * and effort, isolated as the account probe is. No hook, tool or MCP server
 * runs, nothing is resumed or saved, and no prompt is sent.
 */
export function idleReadOptions(queryOptions, { hasManagedMcp, abortController }) {
  const options = {
    ...probeOptions({
      claude: queryOptions.pathToClaudeCodeExecutable, env: queryOptions.env, hasManagedMcp, abortController,
    }),
    cwd: queryOptions.cwd,
    settingSources: queryOptions.settingSources,
    settings: { ...(queryOptions.settings || {}), disableAllHooks: true },
    extraArgs: chromeExtraArgs(false),
  };
  if (queryOptions.model) options.model = queryOptions.model;
  if (queryOptions.effort) options.effort = queryOptions.effort;
  return options;
}

/** Run that query: `{init, applied}`. Rejects when Claude Code doesn't answer in time. */
export async function readIdleOptions({
  query, options, hasManagedMcp = managedMcpInstalled(), deadlineMs = IDLE_READ_TIMEOUT_MS,
}) {
  const abortController = new AbortController();
  let q = null;
  try {
    q = query({
      prompt: silentPrompt(abortController.signal),
      options: idleReadOptions(options, { hasManagedMcp, abortController }),
    });
    const init = await withTimeout(q.initializationResult(), deadlineMs, 'Claude Code');
    return { init, applied: await appliedOptions(q) };
  } finally {
    abortController.abort();
    if (q && typeof q.close === 'function') {
      try { q.close(); } catch (_) { /* already closed */ }
    }
  }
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
 * @param {object}  [deps.components] `{createServer}` (components.mjs `componentServerFactory`): every
 *   query gets a new `crow_session_view` MCP server with the `show_component` tool, pre-approved
 *   by a `PreToolUse` hook while the call is on that server (crow#1638).
 */
export function createCanonicalBridge({
  query, emit, sessionId, options = {}, sdkVersion = null, clock, limits, stallMs,
  interruptTimeoutMs = INTERRUPT_TIMEOUT_MS, files, onPermissionMode = () => {}, components = null,
}) {
  const timers = clock || { now: () => Date.now(), setTimeout: (f, ms) => setTimeout(f, ms), clearTimeout: (h) => clearTimeout(h) };
  let input = null;
  let q = null;
  let running = null;
  let stopping = false;
  let resumeId = options.resume || null;
  // This query has the components server, and its init hasn't shown another
  // server in its place: only then is `show_component` pre-approved (the
  // PreToolUse hook, and canUseTool should a call still reach it).
  let componentsLive = false;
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
  // The query `warm` started while the operator typed, until Claude Code takes
  // the conversation up (its init frame): the messages it was given since.
  let aheadOf = null; // { messages: [] }
  // The live query's `initializationResult()`, read once per query.
  let initInfo = null; // { query, promise }
  // The permission mode Claude Code last reported, for `onPermissionMode`.
  let lastMode = null;
  // Task stops waiting for their task's end (crow#1697): task id → checks.
  const taskStops = new Map();

  /** Every event goes out; a task's change also wakes the stops waiting on it. */
  function emitEvent(event) {
    emit(event);
    const id = event && event.type === 'task.updated' && event.payload ? event.payload.task_id : null;
    const waiting = id && taskStops.get(id);
    if (waiting) for (const check of Array.from(waiting)) check();
  }

  const translator = createRuntimeTranslator({
    sessionId, emit: emitEvent, sdkVersion, clock: timers, limits, stallMs,
    // The session's folder, from the environment its Claude Code gets.
    saveImage: viewedImageSaver(options.env && options.env.CROW_ARTIFACTS_DIR),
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
    // Showing a component changes nothing, so it never waits on the operator.
    // The PreToolUse hook approves it first; this answers a call that still
    // gets here. Only while the tool is ours: a server of the operator's that
    // took the name asks as any other does.
    if (componentsLive && isOwnComponentCall(toolName, opts.mcpServer)) {
      return Promise.resolve({ behavior: 'allow', updatedInput: toolInput, toolUseID: opts.toolUseID });
    }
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
    // show_component's pre-approval (components.mjs): hooks run before allow
    // rules and canUseTool, for every call, so this one approves only a call
    // on our server and passes the rest on to the usual checks.
    if (components) {
      merged.PreToolUse = [...(merged.PreToolUse || []), {
        matcher: COMPONENT_TOOL_NAME,
        hooks: [async (hookInput) => {
          const call = hookInput || {};
          return componentsLive && isOwnComponentCall(call.tool_name, call.mcp_server) ? componentHookAllow() : {};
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

  /**
   * The query's options with the components server, or without it when it
   * can't be added: a session never fails to start over its components.
   */
  function queryOptions() {
    componentsLive = false;
    if (!components) return options;
    try {
      const withServer = withComponentServer(options, components.createServer());
      componentsLive = true;
      return withServer;
    } catch (e) {
      componentsUnavailable(`Components are off for this query: ${(e && e.message) || e}.`);
      return options;
    }
  }

  function componentsUnavailable(text) {
    translator.notice('warning', 'components_unavailable', text, { turnId: null });
  }

  /**
   * The query's init says whether the server Claude got under the name is
   * ours. When it isn't, the query keeps its server and prompt paragraph
   * (options can't change mid-query), so the tool may still answer; the
   * warning says so, and the PreToolUse hook and `canUseTool` stop
   * pre-approving it, so a call asks like any other MCP tool's. The next
   * query adds the server again and checks again.
   */
  function checkComponentServer(msg) {
    if (!componentsLive || !msg || msg.type !== 'system' || msg.subtype !== 'init') return;
    const problem = componentServerProblem(msg);
    if (!problem) return;
    componentsLive = false;
    componentsUnavailable(`Components may not work in this query: ${problem}.`);
  }

  async function run(prompt) {
    // An MCP server connects to one query at a time: each query gets its own.
    const base = queryOptions();
    const opts = {
      ...base, canUseTool, includePartialMessages: true, forwardSubagentText: true, hooks: hooks(),
    };
    if (resumeId) opts.resume = resumeId;
    translator.queryStarted({ resumed: !!opts.resume });
    const liveQuery = query({ prompt, options: opts });
    const done = { finished: false };
    q = liveQuery;
    q.done = done;
    const ahead = aheadOf;
    let error = null;
    let again = [];
    try {
      for await (const msg of liveQuery) {
        if (ahead && aheadOf === ahead) {
          // Claude Code took the conversation up: from here on this is a
          // query like any other.
          if (msg && msg.type === 'system' && msg.subtype === 'init') aheadOf = null;
          // It can't, and says so. With a message in, that is the message's
          // answer; with none, nobody asked.
          else if (msg && msg.type === 'result') {
            if (!ahead.messages.length) continue;
            aheadOf = null;
          }
        }
        translator.frame(msg);
        checkComponentServer(msg);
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
      if (ahead && aheadOf === ahead && !stopping && !holding) {
        // Started while the operator typed, and it ended before it took the
        // conversation up. Nothing ran and nobody waited for it, so nothing
        // is said; a message it was given goes to a new one, which reports
        // its own trouble.
        again = ahead.messages;
      } else {
        translator.queryEnded({ error, stopping });
      }
      if (aheadOf === ahead) aheadOf = null;
      // A call that died mid-question can't be answered any more.
      for (const id of Array.from(pending.keys())) {
        settle(id, { status: 'cancelled' }, { behavior: 'deny', message: 'The session ended.' });
      }
      if (q === liveQuery) q = null;
      clearEscalation();
      if (stallStop && stallStop.query === liveQuery) clearStallStop();
    }
    return again;
  }

  function ensureRunning() {
    if (running) return;
    input = createInputQueue();
    let again = [];
    running = run(input).then((messages) => { again = messages; }).finally(() => {
      running = null;
      input = null;
      if (again.length) {
        if (stopping) translator.queryEnded({ stopping });
        else {
          ensureRunning();
          for (const msg of again) input.push(msg);
        }
      }
      releaseHeld();
    });
  }

  /**
   * Start Claude Code ahead of the message the operator is typing (`warm`),
   * so that its start-up runs meanwhile. Nothing goes to the model. Nothing
   * happens when a query runs, or is still ending.
   */
  function warm() {
    if (stopping || holding || running) return;
    aheadOf = { messages: [] };
    ensureRunning();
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
    if (aheadOf) aheadOf.messages.push(msg);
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
        aheadOf = null; // a stopped message is never sent again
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

  /**
   * Stop one task the harness runs (crow#1697): a background command, a
   * Monitor, a subagent or a workflow, by its task id. The rest of the
   * session goes on: no turn is interrupted, and Claude Code keeps running.
   *
   * Claude Code's `stop_task` answers at once and says nothing about the
   * task, even for an id it doesn't know or a task that already ended, so
   * the translator's view decides those first. A stop it takes ends with a
   * `task_notification` of status `stopped` (after a `task_updated` patch
   * saying `killed`), which the translator turns into the task's end.
   *
   * Resolves `{task_id, stopped: true, status: "stopped"}` once that end
   * arrives, else `{task_id, stopped: false, reason, status?, error?}`, the
   * reason one of: `unknown_task` (never seen), `not_running` (it had ended,
   * or ended another way meanwhile; `status` says how), `timeout` (no end
   * within `timeoutMs`), `unsupported` (Claude Code has no stop for its
   * type) or `failed` (`error` says why). Never rejects.
   */
  function stopTask(taskId, { timeoutMs = STOP_TASK_TIMEOUT_MS } = {}) {
    const answer = (r) => Promise.resolve({ task_id: taskId, ...r });
    const task = typeof taskId === 'string' && taskId ? translator.task(taskId) : null;
    if (!task) return answer({ stopped: false, reason: 'unknown_task' });
    if (task.status !== 'running') return answer({ stopped: false, reason: 'not_running', status: task.status });
    const liveQuery = q;
    // A running task always has a query: its end ends every task it ran.
    if (!liveQuery) return answer({ stopped: false, reason: 'failed', error: "Claude Code isn't running" });
    if (typeof liveQuery.stopTask !== 'function') {
      return answer({ stopped: false, reason: 'unsupported', error: "this Agent SDK can't stop a task" });
    }
    return new Promise((resolve) => {
      let timer = null;
      const finish = (r) => {
        const waiting = taskStops.get(taskId);
        if (!waiting || !waiting.has(check)) return;
        waiting.delete(check);
        if (!waiting.size) taskStops.delete(taskId);
        timers.clearTimeout(timer);
        resolve({ task_id: taskId, ...r });
      };
      // The task's end, however it came: by this stop, or on its own meanwhile.
      function check() {
        const t = translator.task(taskId);
        if (!t || t.status === 'running') return;
        finish(t.status === 'stopped' ? { stopped: true, status: 'stopped' }
          : { stopped: false, reason: 'not_running', status: t.status });
      }
      if (!taskStops.has(taskId)) taskStops.set(taskId, new Set());
      taskStops.get(taskId).add(check);
      timer = timers.setTimeout(() => {
        // Claude Code said it killed the task, but its notification hasn't
        // come: the translator ends it as stopped once its grace runs out.
        if (translator.taskEnding(taskId) === 'stopped') finish({ stopped: true, status: 'stopped' });
        else finish({ stopped: false, reason: 'timeout' });
      }, timeoutMs);
      Promise.resolve()
        .then(() => liveQuery.stopTask(taskId))
        .then(() => check(), (e) => {
          const error = String((e && e.message) || e);
          // Claude Code's stop for a task type it has no stop for.
          finish({ stopped: false, reason: /unsupported task type/i.test(error) ? 'unsupported' : 'failed', error });
        });
    });
  }

  /**
   * Stop every live task that isn't housekeeping (`ambient`), each with its
   * own `stopTask`, all at once. Claude Code keeps running: this never
   * restarts it. Resolves one `stopTask` answer per task, in the order the
   * tasks began; none when nothing runs.
   */
  function stopAllTasks(opts = {}) {
    const live = translator.liveTasks.filter((t) => !t.ambient);
    return Promise.all(live.map((t) => stopTask(t.task_id, opts)));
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
    warm,
    /** The query `warm` started runs, and hasn't taken the conversation up yet. */
    get startingAhead() { return !!aheadOf; },
    initializationResult,
    stopTask,
    stopAllTasks,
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
