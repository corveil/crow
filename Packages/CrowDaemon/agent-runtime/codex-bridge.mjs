// The Codex bridge (crow#1870, epic #1866; ADR 0042): one Crow session's
// `codex app-server`, driven for the runner the way bridge.mjs's canonical
// bridge drives Claude Code's query.
//
// The bridge owns the app-server and the commands; codex-events.mjs owns the
// events. It spawns one app-server (codex-app-server.mjs), loads the
// session's thread (`thread/start`, or `thread/resume` by the stored id),
// runs each message as a `turn/start`, and hands every notification to the
// translator.
//
// What every load and every turn carries (ADR 0042, decisions 3–5):
//
// - A load is read-only: `sandbox: "read-only"` with the mode's approval
//   policy and reviewer, whatever the mode. The thread's `config` adds
//   `CROW_CORVEIL_GATEWAY_KEY` to the user's `shell_environment_policy.exclude`
//   and, when the session's gateway routes Codex, the `crow-corveil` provider.
//   Nothing goes through `-c` or config.toml.
// - Each turn carries the mode's row of the table (approval policy, reviewer,
//   sandbox), with the user's own `[sandbox_workspace_write]` settings in a
//   `workspaceWrite` policy, an explicit model and effort, and Crow's brief as
//   `additionalContext` when it is new or has changed.
// - A Manager's extra folders (`options.writableRoots`, crowd's
//   `writable_roots`: an extra Manager's development root, crow#1875) join
//   the turn's `workspaceWrite` roots, Codex's form of Claude's `--add-dir`.
// - A review (`options.reviewIsolation`, crowd's `review_isolation`,
//   crow#1875) loads none of the clone's own config: the thread's `config`
//   marks the clone untrusted, so Codex loads no project `.codex/` layer, no
//   project hooks and no exec policies, even in a clone the operator once
//   trusted, and sets `project_doc_max_bytes = 0`, so the PR's `AGENTS.md`
//   never reaches the model. Every load first asks `config/read` for the
//   clone's layers and refuses one that would load a project layer anyway.
// - Crow's own skills for the session (`options.skillsPlugin`, crowd's
//   `skills_plugin`, crow#1989) are one extra skills root of the app-server
//   (`skills/extraRoots/set`), set before the thread loads. The root belongs
//   to the process and is never saved. One Codex refuses is logged, and the
//   session starts without them.
//
// What Codex asks (crow#1871): every server request it waits on, an
// approval, a permission, an MCP elicitation or a question, opens a live
// contract request (codex-requests.mjs maps each one and its answers), and
// its JSON-RPC request waits for crowd's `respond`. Codex resolving it
// itself (`serverRequest/resolved`), its turn ending and the app-server
// going away cancel it, unanswered.
//
// A message sent as a steer while a turn runs goes into that turn
// (`turn/steer`, naming the turn as `expectedTurnId`); a queued one, or a
// steer Codex refused or didn't take before its turn ended, runs as the next
// turn. An interrupt sends `turn/interrupt` to the turn and to the subagent
// turns running for it; when the turn hasn't ended `interruptTimeoutMs` later,
// an `interrupt_unresponsive` notice says so, and crowd offers Force stop.
//
// When the app-server dies on its own, or stops answering, the open turn
// fails naming its stderr, and `onFatal` tells the runner, which ends the
// session as crashed so crowd's crash handling applies. A force stop kills
// its process group on purpose: the turn ends interrupted, and the next
// message starts a new app-server that resumes the thread.

import { realpathSync } from 'node:fs';
import { INTERRUPT_TIMEOUT_MS, attachmentContent, parseMessageContent, stripInheritedSession } from './bridge.mjs';
import { CodexRpcError, KILL_GRACE_MS, RPC_ERRORS } from './codex-app-server.mjs';
import { createCodexTranslator } from './codex-events.mjs';
import { importCodexHistory } from './codex-history.mjs';
import { CODEX_DECISIONS, describeCodexRequest, normalizeCodexDecision } from './codex-requests.mjs';
import { viewedImageSaver } from './image-files.mjs';
import { codexBrief } from './question-brief.mjs';
import { oneLine } from './runtime-events.mjs';

/** A command id is a UUID, as for Claude: it names the user's item. */
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** How long a start may take to spawn, initialize and load the thread: inside crowd's 30 s command wait. */
export const LOAD_TIMEOUT_MS = 25_000;
/** How long a closing app-server gets to exit on stdin's end before SIGTERM (then SIGKILL 3 s later). */
export const CLOSE_GRACE_MS = 2_000;
/**
 * How long the next load waits for a retired app-server to exit: it holds
 * the thread until then, and a second process resuming it is refused
 * ("already has an active writer", ADR 0042's probe). SIGKILL lands after
 * KILL_GRACE_MS; past this the load goes ahead, and fails visibly if the
 * thread is still held.
 */
export const RETIRED_EXIT_WAIT_MS = KILL_GRACE_MS + 2_000;
/** Frames kept while a thread loads, to hand the translator once it ends. */
const MAX_LOAD_FRAMES = 256;
/** What Codex may say while a thread loads that the operator should see, even when the load fails. */
const LOAD_WARNINGS = new Set(['configWarning', 'deprecationNotice', 'mcpServer/startupStatus/updated', 'warning']);
/** Each `additionalContext` entry's cap, in UTF-8 bytes (ADR 0042, decision 5). */
export const BRIEF_ENTRY_MAX_BYTES = 4000;
/**
 * How long a resume waits for a thread Codex is still closing to close
 * (`thread/closed`) before it tries again, as T3 Code waits
 * (CodexAdapter.ts at 92faad2271).
 */
export const CLOSING_WAIT_MS = 10_000;

/**
 * What Codex says when it won't resume a thread (crow#1874), from 0.171.0
 * (probed) and T3 Code's handling of the same messages. An archived thread
 * is unarchived and resumed again, and one Codex is still closing is resumed
 * once it has closed. Another process holding the thread, or a thread
 * recorded under another model provider, fails the load with what to do.
 */
export const RESUME_REFUSALS = Object.freeze({
  archived: /\bsession \S+ is archived\b|\bcodex unarchive\b/i,
  closing: /\bthread \S+ is closing\b/i,
  activeWriter: /already has an active writer/i,
  provider: /change this thread's model provider|modelProviderNotConfigured|model provider \S+ is not configured/i,
});

/** `text` ending as a sentence does, so what follows it reads as the next one. */
function asSentence(text) {
  return !text || /[.!?]$/.test(text) ? text : `${text}.`;
}

/**
 * The load's error for a resume Codex refused: Codex's own words, then what
 * the operator can do. Never a new thread in its place: the conversation is
 * the session's (ADR 0042, decision 3). "Try again" covers both ways a load
 * fails: a message to an SDK session, and a switch from the terminal
 * (`set-runtime`), which leaves the session on its terminal.
 */
export function resumeRefusal(threadId, why) {
  const said = asSentence(oneLine(String(why || ''), 600) || 'Codex refused it');
  let next = '';
  if (RESUME_REFUSALS.activeWriter.test(said)) {
    next = ' Another Codex process has this conversation open: a codex in a terminal, the Codex app or an IDE.'
      + ' Codex lets one process write to a conversation at a time. Quit it, then try again.';
  } else if (RESUME_REFUSALS.provider.test(said)) {
    next = ' Codex resumes a conversation only under the model provider it was recorded under, and this session\'s'
      + ' gateway routing for Codex has changed since. Route that gateway for Codex as it was (a Manager\'s is its'
      + ' workspace\'s if it is tagged with one, else the Manager gateway), or start a new session.';
  } else if (RESUME_REFUSALS.closing.test(said)) {
    next = ' Codex was still closing it. Try again in a moment.';
  }
  return `Codex couldn't resume conversation ${threadId}: ${said}${next}`;
}

/** The per-thread model provider for a gateway (ADR 0030's, as `CodexGatewayArgs` builds it for a terminal). */
export const GATEWAY_PROVIDER = 'crow-corveil';
export const GATEWAY_KEY_ENV = 'CROW_CORVEIL_GATEWAY_KEY';
export const GATEWAY_VERSION_ENV = 'CROW_GATEWAY_CROW_VERSION';
export const GATEWAY_SESSION_ENV = 'CROW_GATEWAY_CROW_SESSION';
export const GATEWAY_UPSTREAMS = ['auto', 'chatgpt_codex', 'openai_api'];

/**
 * Crow's permission modes on Codex (ADR 0042, decision 4). `sandbox` is the
 * turn's policy; a load is always read-only.
 */
export const CODEX_MODE_POLICIES = Object.freeze({
  plan: Object.freeze({ approvalPolicy: 'untrusted', approvalsReviewer: 'user', sandbox: 'readOnly' }),
  default: Object.freeze({ approvalPolicy: 'on-request', approvalsReviewer: 'user', sandbox: 'workspaceWrite' }),
  acceptEdits: Object.freeze({ approvalPolicy: 'on-request', approvalsReviewer: 'user', sandbox: 'workspaceWrite' }),
  auto: Object.freeze({ approvalPolicy: 'on-request', approvalsReviewer: 'auto_review', sandbox: 'workspaceWrite' }),
  dontAsk: Object.freeze({ approvalPolicy: 'never', approvalsReviewer: 'user', sandbox: 'workspaceWrite' }),
});

/**
 * A Codex reasoning effort. Codex's schema allows any non-empty string the
 * model advertises (`none`, `minimal`, `low`, `medium`, `high`, `xhigh` today),
 * so the runner checks only its form and lets Codex refuse one a model lacks.
 */
const EFFORT_RE = /^[a-z][a-z0-9_-]{0,31}$/;
/** An `mcp_servers` table name: a dotted config key can't hold a dot. */
const MCP_NAME_RE = /^[A-Za-z0-9_-]{1,64}$/;
/** An environment variable's name (`exclude_env`, a gateway's `env_http_headers`). */
const ENV_NAME_RE = /^[A-Za-z_][A-Za-z0-9_]{0,127}$/;
/** An HTTP header's name (a gateway's `env_http_headers`). */
const HEADER_NAME_RE = /^[A-Za-z0-9-]{1,64}$/;
/** How many extra writable roots a start may name: crowd sends one (an extra Manager's development root). */
const MAX_WRITABLE_ROOTS = 16;

const realClock = {
  now: () => Date.now(),
  setTimeout: (fn, ms) => setTimeout(fn, ms),
  clearTimeout: (h) => clearTimeout(h),
};

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function isAbsolutePath(p) { return typeof p === 'string' && p.startsWith('/'); }
function defaultRealpath(p) {
  try { return realpathSync(p); } catch { return p; }
}

/**
 * What is wrong with a Codex `start`'s own options, or null: the effort's
 * form, and the gateway (`{base_url, upstream}`, its key in the runner's
 * environment, never in the options).
 */
export function codexStartProblem(o, env = process.env) {
  if (o.effort != null && (typeof o.effort !== 'string' || !EFFORT_RE.test(o.effort))) return 'unknown effort ' + o.effort;
  if (o.model != null && (typeof o.model !== 'string' || !o.model)) return 'options.model must be a model id';
  if (o.gateway != null) {
    const g = o.gateway;
    if (!isRecord(g)) return 'options.gateway must be {base_url, upstream}';
    if (typeof g.base_url !== 'string' || !/^https?:\/\/[^\s"]+$/.test(g.base_url)) return 'options.gateway.base_url must be an http(s) URL';
    if (g.upstream != null && !GATEWAY_UPSTREAMS.includes(g.upstream)) {
      return `options.gateway.upstream must be one of ${GATEWAY_UPSTREAMS.join(', ')}`;
    }
    // crowd sends ADR 0030's whole provider entry (crow#1872): its own fields must be that provider's.
    if (g.provider != null && g.provider !== GATEWAY_PROVIDER) return `options.gateway.provider must be ${GATEWAY_PROVIDER}`;
    if (g.name != null && (typeof g.name !== 'string' || !g.name)) return 'options.gateway.name must be a name';
    if (g.wire_api != null && g.wire_api !== 'responses') return 'options.gateway.wire_api must be responses';
    if (g.requires_openai_auth != null && g.requires_openai_auth !== true) return 'options.gateway.requires_openai_auth must be true';
    if (g.env_http_headers != null) {
      if (!isRecord(g.env_http_headers)) return 'options.gateway.env_http_headers must map a header to a variable';
      for (const [header, name] of Object.entries(g.env_http_headers)) {
        if (!HEADER_NAME_RE.test(header) || typeof name !== 'string' || !ENV_NAME_RE.test(name)) {
          return `options.gateway.env_http_headers: ${JSON.stringify(header)} must name a variable`;
        }
      }
      if (g.env_http_headers['X-Corveil-Key'] !== GATEWAY_KEY_ENV) {
        return `options.gateway.env_http_headers must send X-Corveil-Key from ${GATEWAY_KEY_ENV}`;
      }
    }
    if (!env[GATEWAY_KEY_ENV]) return `the gateway's key isn't in the runner's environment (${GATEWAY_KEY_ENV})`;
  }
  if (o.exclude_env != null) {
    if (!Array.isArray(o.exclude_env) || !o.exclude_env.every((n) => typeof n === 'string' && ENV_NAME_RE.test(n))) {
      return 'options.exclude_env must be a list of variable names';
    }
  }
  if (o.mcp_servers != null) {
    if (!isRecord(o.mcp_servers)) return 'options.mcp_servers must map a name to a server';
    for (const [name, server] of Object.entries(o.mcp_servers)) {
      if (!MCP_NAME_RE.test(name)) return `options.mcp_servers: ${JSON.stringify(name)} isn't a server name`;
      if (!isRecord(server) || (typeof server.command !== 'string' && typeof server.url !== 'string')) {
        return `options.mcp_servers.${name} needs a command or a url`;
      }
    }
  }
  if (o.writable_roots != null) {
    const roots = o.writable_roots;
    if (!Array.isArray(roots) || roots.length > MAX_WRITABLE_ROOTS || !roots.every(isAbsolutePath)) {
      return 'options.writable_roots must be a list of absolute folders';
    }
  }
  if (o.review_isolation != null && typeof o.review_isolation !== 'boolean') {
    return 'options.review_isolation must be true or false';
  }
  if (o.run_without_asking != null) return 'options.run_without_asking is OpenCode\'s; Codex takes options.permission_mode';
  if (o.skills_plugin != null && !isAbsolutePath(o.skills_plugin)) return 'options.skills_plugin must be an absolute folder';
  // `import_history` is both harnesses' (crow#1874): Codex reads the earlier turns back with `thread/turns/list`.
  for (const key of ['setting_sources', 'settings', 'additional_directories', 'chrome', 'prompt_suggestions']) {
    if (o[key] != null) return `options.${key} is Claude Code's; Codex doesn't take it`;
  }
  return null;
}

/**
 * The turn's sandbox for `mode`: a `workspaceWrite` one carries the user's
 * `[sandbox_workspace_write]`, with crowd's `extraRoots` (a Manager's
 * development root, crow#1875) after the user's own. A `readOnly` one has
 * no roots to add.
 */
export function codexSandboxPolicy(mode, workspaceWrite = {}, extraRoots = []) {
  const row = CODEX_MODE_POLICIES[mode] || CODEX_MODE_POLICIES.default;
  if (row.sandbox === 'readOnly') return { type: 'readOnly' };
  const w = isRecord(workspaceWrite) ? workspaceWrite : {};
  const roots = Array.isArray(w.writable_roots) ? w.writable_roots.filter(isAbsolutePath) : [];
  for (const root of Array.isArray(extraRoots) ? extraRoots : []) {
    if (isAbsolutePath(root) && !roots.includes(root)) roots.push(root);
  }
  return {
    type: 'workspaceWrite',
    writableRoots: roots,
    networkAccess: w.network_access === true,
    excludeSlashTmp: w.exclude_slash_tmp === true,
    excludeTmpdirEnvVar: w.exclude_tmpdir_env_var === true,
  };
}

/**
 * What a review's thread `config` adds (crow#1875): the clone, under each
 * name Codex may know it by (`folders`: the cwd and its real path), marked
 * untrusted, so Codex loads none of its project `.codex/` (config, hooks,
 * exec policies) even when the operator's config.toml trusts it; and no
 * project docs, so the PR's `AGENTS.md` isn't the reviewer's instructions.
 * Probed on 0.171.0: a trusted clone's `.codex/config.toml` model and
 * developer instructions didn't apply, its hooks didn't run, and the PR's
 * `AGENTS.md` didn't reach the model; `$CODEX_HOME/AGENTS.md` still did.
 */
export function reviewIsolationConfig(folders) {
  const projects = {};
  for (const folder of folders) {
    if (isAbsolutePath(folder)) projects[folder] = { trust_level: 'untrusted' };
  }
  return { projects, project_doc_max_bytes: 0 };
}

/**
 * The project layers `config/read` (with `includeLayers`) says Codex would
 * load for the cwd: a `project` layer with no `disabledReason`. Codex lists
 * an untrusted folder's `.codex/` with the reason it isn't loaded. Null when
 * the answer lists no layers at all: Codex didn't say, so a review can't
 * tell, and fails closed (crow#1875 review). 0.171.0 lists them (probed).
 */
export function enabledProjectLayers(read) {
  if (!isRecord(read) || !Array.isArray(read.layers)) return null;
  return read.layers.filter((l) => isRecord(l) && isRecord(l.name) && l.name.type === 'project' && !l.disabledReason)
    .map((l) => (typeof l.name.dotCodexFolder === 'string' ? l.name.dotCodexFolder : '.codex'));
}

/** `account/read`'s answer as the gateway's upstream, for `auto` (ADR 0042, decision 3). */
export function upstreamForAccount(answer) {
  const type = isRecord(answer) && isRecord(answer.account) ? answer.account.type : null;
  return type === 'apiKey' ? 'openai_api' : 'chatgpt_codex';
}

/**
 * The thread's `config` map: the user's exclude list plus crowd's
 * (`options.exclude_env`, the secrets crowd may put in the runner's
 * environment) and the gateway key, whatever crowd sends; Crow's MCP servers
 * (`options.mcp_servers`, each an `mcp_servers.<name>` table as config.toml
 * has it); and the gateway's provider when there is one, with the `name`
 * and `env_http_headers` crowd sends (crow#1872), else ADR 0030's. Its keys
 * are dotted, as Codex reads them; the key itself is only ever in the
 * environment. The user's own MCP servers load from config.toml, as in a
 * terminal session (ADR 0042): Crow offers Codex none of its own yet.
 */
export function codexThreadConfig({ gateway = null, upstream = null, exclude = [], excludeEnv = [], mcpServers = null, isolate = null } = {}) {
  const list = (Array.isArray(exclude) ? exclude : []).filter((v) => typeof v === 'string' && v);
  for (const name of [...(Array.isArray(excludeEnv) ? excludeEnv : []), GATEWAY_KEY_ENV]) {
    if (typeof name === 'string' && name && !list.includes(name)) list.push(name);
  }
  const config = { 'shell_environment_policy.exclude': list };
  if (isRecord(mcpServers)) {
    for (const [name, server] of Object.entries(mcpServers)) {
      if (isRecord(server)) config[`mcp_servers.${name}`] = server;
    }
  }
  if (Array.isArray(isolate)) Object.assign(config, reviewIsolationConfig(isolate));
  if (gateway) {
    config.model_provider = GATEWAY_PROVIDER;
    config[`model_providers.${GATEWAY_PROVIDER}`] = {
      name: typeof gateway.name === 'string' && gateway.name ? gateway.name : 'Corveil',
      base_url: gateway.base_url,
      wire_api: 'responses',
      requires_openai_auth: true,
      http_headers: { 'X-Corveil-Upstream': upstream || 'chatgpt_codex' },
      env_http_headers: isRecord(gateway.env_http_headers) ? { ...gateway.env_http_headers } : {
        'X-Corveil-Key': GATEWAY_KEY_ENV,
        'X-Crow-Version': GATEWAY_VERSION_ENV,
        'X-Crow-Session': GATEWAY_SESSION_ENV,
      },
    };
  }
  return config;
}

/**
 * The brief as `additionalContext` entries: `crow_brief_01`, `crow_brief_02`,
 * … of kind `application`, each at most `max` bytes of UTF-8, split at a
 * paragraph, else a line, else a character, never inside one.
 */
export function briefEntries(text, max = BRIEF_ENTRY_MAX_BYTES) {
  const entries = {};
  let rest = String(text || '');
  let n = 0;
  while (rest) {
    let chunk = rest;
    if (Buffer.byteLength(chunk, 'utf8') > max) {
      // The longest prefix that fits, by characters.
      let lo = 0;
      let hi = chunk.length;
      while (lo < hi) {
        const mid = Math.ceil((lo + hi) / 2);
        if (Buffer.byteLength(chunk.slice(0, mid), 'utf8') <= max) lo = mid; else hi = mid - 1;
      }
      let cut = lo;
      // Never between a surrogate pair's halves.
      if (cut > 0 && cut < chunk.length && /[\uD800-\uDBFF]/.test(chunk[cut - 1])) cut -= 1;
      const fits = chunk.slice(0, cut);
      const para = fits.lastIndexOf('\n\n');
      const line = fits.lastIndexOf('\n');
      if (para > cut / 2) cut = para + 2;
      else if (line > cut / 2) cut = line + 1;
      chunk = chunk.slice(0, Math.max(cut, 1));
    }
    n += 1;
    entries[`crow_brief_${String(n).padStart(2, '0')}`] = { kind: 'application', value: chunk };
    rest = rest.slice(chunk.length);
  }
  return entries;
}

/** A parsed message's blocks as Codex's `UserInput`: text, and each image as a data URL. */
export function codexUserInput(blocks) {
  const input = [];
  for (const b of blocks) {
    if (b.type === 'text') input.push({ type: 'text', text: b.text, text_elements: [] });
    else if (b.type === 'image') input.push({ type: 'image', url: `data:${b.source.media_type};base64,${b.source.data}` });
  }
  return input;
}

/**
 * @param {object} deps
 * @param {string}   deps.sessionId
 * @param {Function} deps.emit            One contract envelope per event.
 * @param {object}   deps.options         `{cwd, binary, resume, permissionMode, model, effort, gateway, excludeEnv, mcpServers,
 *                                         writableRoots, reviewIsolation, skillsPlugin}`.
 * @param {Function} deps.spawnAppServer  codex-app-server.mjs `spawnCodexAppServer`.
 * @param {object}   [deps.env]           The runner's environment: the app-server's, less what names another session.
 * @param {Function} [deps.onFatal]       `(message) => void`: the app-server died on its own.
 * @param {string}   [deps.crowVersion]   For `clientInfo` and the gateway's `X-Crow-Version`.
 * @param {object}   [deps.clock]
 * @param {Function} [deps.log]
 * @param {object}   [deps.files]         attachmentContent's file access, for tests.
 * @param {Function} [deps.realpath]      The cwd's real path, for a review's untrusted entry (fs.realpathSync).
 * @param {object}   [deps.limits]        The translator's caps.
 * @param {number}   [deps.loadTimeoutMs]
 * @param {number}   [deps.interruptTimeoutMs]  How long an interrupted turn may run on before `interrupt_unresponsive`.
 */
export function createCodexBridge(deps) {
  const {
    sessionId, emit, options, spawnAppServer, env = process.env, onFatal = () => {}, crowVersion = null,
    clock = realClock, log = () => {}, files = undefined, limits = undefined, loadTimeoutMs = LOAD_TIMEOUT_MS,
    interruptTimeoutMs = INTERRUPT_TIMEOUT_MS, realpath = defaultRealpath,
  } = deps;
  const cwd = options.cwd;
  const gateway = options.gateway || null;
  const writableRoots = Array.isArray(options.writableRoots) ? options.writableRoots.filter(isAbsolutePath) : [];
  /** A review's clone, under each name Codex may know it by: marked untrusted on every load (crow#1875). */
  const reviewIsolation = options.reviewIsolation === true;
  const isolatedFolders = reviewIsolation ? [...new Set([cwd, realpath(cwd)].filter(isAbsolutePath))] : null;

  /** Crow's own skills for the session (crow#1989), or null. */
  const skillsPlugin = isAbsolutePath(options.skillsPlugin) ? options.skillsPlugin : null;

  /** The live app-server's client, or null between a force stop and the next message. */
  let client = null;
  /** The load in progress: a promise of the client it loaded, and that client. */
  let loading = null;
  let loadingClient = null;
  /** Clients ended on purpose (force stop, close): their end is no crash. */
  const expectedEnds = new WeakSet();
  /** A retired app-server's exit, which the next load waits for (RETIRED_EXIT_WAIT_MS at most). */
  let retiredExit = null;
  const resumeId = typeof options.resume === 'string' && options.resume ? options.resume : null;
  let threadId = resumeId;
  /**
   * Whether the thread is on disk for Codex (a rollout): the one crowd named
   * to resume, or one that has run a turn, which the translator announced.
   * A new thread has none until its first turn, so one that never ran is
   * started anew, never resumed, and crowd is never told its id.
   */
  const threadRan = () => !!threadId && (threadId === resumeId || translator.announcedThread === threadId);
  let model = options.model || null;
  let effort = options.effort || null;
  /**
   * The operator chose `effort` (start or set_options), rather than it being
   * filled in from what Codex loaded or a default looked up. Only a chosen
   * effort stays when the model changes: one nobody chose follows the model.
   */
  let effortChosen = !!effort;
  /**
   * The model and effort a turn with none named would run on: the user's
   * config, else what Codex loaded the thread with when Crow named none,
   * else the catalog's default (`model/list`, read when first needed).
   * Codex keeps a turn's model and effort for the turns after it, so a turn
   * always names both, and going back to the default names the default.
   */
  const defaults = { model: null, effort: null, loadedModel: null, loadedEffort: null };
  let catalog = null;
  /** The operator asked for the default (a null in set_options): a reload mustn't put the thread's back. */
  const wantDefault = { model: false, effort: false };
  let mode = options.permissionMode || 'default';
  let upstream = gateway && gateway.upstream && gateway.upstream !== 'auto' ? gateway.upstream : null;
  let workspaceWrite = {};
  let exclude = [];
  let harnessVersion = null;
  /** The brief Codex last took, so a turn sends it only when it is new or changed. */
  let sentBrief = null;
  /** The message whose `turn/start` is on its way, or whose turn runs. */
  let inFlight = null;
  /** The model and effort the last turn named: Codex's for the thread until a turn names others. */
  const sent = { model: null, effort: null };
  /** Messages waiting for the running turn to end, in the order crowd sent them (`seq`). */
  const queue = [];
  let sentSeq = 0;
  /** Steers sent into the open turn: each is Codex's once it echoes it, else it runs next (settleSteers). */
  const steers = [];
  /** request id → {desc, resolve}: what Codex waits on (serverRequest). */
  const pending = new Map();
  /** MCP elicitations asked so far: each one's id names its count (`#elicitation-<n>`). */
  let elicitations = 0;
  /** The interrupted turn's watch (escalate): `{turnId, timer}`. */
  let escalation = null;
  /** A message interrupted before Codex named its turn: interrupted once it does. */
  let interruptPending = null;
  const seen = new Set();
  let stopping = false;
  let fatal = false;
  let closing = null;
  let resolveDone;
  /** Settles once `close` has ended the app-server. */
  const done = new Promise((resolve) => { resolveDone = resolve; });

  /** Load-time warnings already shown: Codex repeats its config's on every load. */
  const shownLoadNotices = new Set();

  const translator = createCodexTranslator({
    sessionId, emit, clock, limits, log, saveImage: viewedImageSaver(env.CROW_ARTIFACTS_DIR),
    onTurnClosed: (turnId) => {
      if (inFlight && inFlight.turnId === turnId) inFlight = null;
      if (escalation && escalation.turnId === turnId) clearEscalation();
      settleSteers();
      pump();
    },
    onRequestCancelled: (requestId) => release(requestId),
  });

  function childEnv() {
    const e = stripInheritedSession(env);
    if (gateway) {
      if (!e[GATEWAY_SESSION_ENV]) e[GATEWAY_SESSION_ENV] = sessionId;
      if (!e[GATEWAY_VERSION_ENV] && crowVersion) e[GATEWAY_VERSION_ENV] = crowVersion;
    }
    return e;
  }

  function threadConfig() {
    return codexThreadConfig({
      gateway, upstream, exclude, excludeEnv: options.excludeEnv, mcpServers: options.mcpServers, isolate: isolatedFolders,
    });
  }

  function policy() {
    return CODEX_MODE_POLICIES[mode] || CODEX_MODE_POLICIES.default;
  }

  // --- Loading ---------------------------------------------------------------

  /** Spawn an app-server and load the thread on it, within `loadTimeoutMs`. */
  function load() {
    if (client) return Promise.resolve(client);
    if (loading) return loading;
    const attempt = retiredExit ? retiredExit.then(loadOnce) : loadOnce();
    loading = attempt;
    attempt.finally(() => { if (loading === attempt) loading = null; }).catch(() => {});
    return attempt;
  }

  /**
   * End `c` now, and have the next load wait for its exit. A retire sends
   * SIGTERM, then SIGKILL KILL_GRACE_MS later, and doesn't wait for either.
   */
  function retire(c, reason) {
    expectedEnds.add(c);
    c.retire(reason);
    const exited = c.exited && typeof c.exited.then === 'function' ? c.exited : Promise.resolve();
    const wait = new Promise((resolve) => {
      const timer = clock.setTimeout(() => {
        log(`codex: the ${reason} app-server hasn't exited in ${Math.round(RETIRED_EXIT_WAIT_MS / 1000)} s; loading anyway`);
        resolve();
      }, RETIRED_EXIT_WAIT_MS);
      exited.then(() => { clock.clearTimeout(timer); resolve(); }, () => { clock.clearTimeout(timer); resolve(); });
    });
    retiredExit = wait;
    wait.then(() => { if (retiredExit === wait) retiredExit = null; });
  }

  async function loadOnce() {
    if (stopping) throw new Error('the runner is stopping');
    const started = clock.now();
    const left = () => Math.max(1, loadTimeoutMs - (clock.now() - started));
    const c = spawnAppServer({
      codexPath: options.binary, cwd, env: childEnv(), clock,
      log: (level, message) => log(`codex ${level}: ${message}`),
    });
    loadingClient = c;
    let timer = null;
    const deadline = new Promise((_, reject) => {
      timer = clock.setTimeout(() => {
        reject(new Error(`Codex didn't load the conversation in ${Math.round(loadTimeoutMs / 1000)} s`));
      }, loadTimeoutMs);
    });
    const step = (p) => Promise.race([p, deadline]);
    /** What Codex says while it loads (config warnings come with `initialize`), kept for when the load ends. */
    const early = [];
    /** A resume waiting for Codex to close the thread (resumeThread), and whether it said so already. */
    let onClosed = null;
    let closedSeen = false;
    const closed = (waitMs) => new Promise((resolve) => {
      if (closedSeen) { resolve(); return; }
      const done = () => { clock.clearTimeout(timer); onClosed = null; resolve(); };
      const timer = clock.setTimeout(done, waitMs);
      onClosed = done;
    });
    c.onNotification('*', (params, message) => {
      const method = message && message.method;
      if (method === 'thread/closed' && isRecord(params) && params.threadId === threadId) {
        closedSeen = true;
        if (onClosed) onClosed();
      }
      if (c === client) translator.notification(method, params);
      else if (c === loadingClient) {
        if (early.length < MAX_LOAD_FRAMES) early.push([method, params]);
        else log(`codex: dropped a ${method} frame sent while the thread loaded: ${MAX_LOAD_FRAMES} already wait`);
      }
    });
    c.handleRequest('*', (params, { method, signal }) => serverRequest(c, method, params, { signal }));
    try {
      const init = await step(c.initialize({ clientInfo: { name: 'crow', title: 'Crow', version: crowVersion || '0.0.0' } }));
      harnessVersion = init.codexVersion || null;
      const read = await step(c.request('config/read', { cwd, includeLayers: reviewIsolation }, { timeoutMs: left() }));
      if (reviewIsolation) {
        // The thread's config keeps a project layer out (reviewIsolationConfig);
        // one Codex would load anyway means a clone the operator trusted holds a
        // `.codex/` again, so fail closed rather than trust the override alone.
        // An answer that lists no layers can't show that, so it fails closed too.
        const loaded = enabledProjectLayers(read);
        if (loaded === null) {
          throw new Error(`Crow won't run this review: Codex didn't list the config layers it loads for ${cwd}, `
            + 'so Crow can\'t confirm the pull request\'s own config stays out. Update Codex, then start the review again.');
        }
        if (loaded.length) {
          throw new Error(`Crow won't run this review: Codex would load the pull request's own config from ${loaded.join(', ')}, `
            + `because your Codex config trusts ${cwd}. Remove that folder's [projects] entry from config.toml, then start the review again.`);
        }
      }
      if (skillsPlugin) {
        try {
          await step(c.request('skills/extraRoots/set', { extraRoots: [`${skillsPlugin}/skills`] }, { timeoutMs: left() }));
        } catch (e) {
          // Only a refusal: a process that died or ran out of time fails the load.
          if (e?.kind !== 'rpc') throw e;
          log(`codex: the session starts without Crow's skills: ${oneLine(e.message, 300)}`);
        }
      }
      const config = isRecord(read) && isRecord(read.config) ? read.config : {};
      defaults.model = typeof config.model === 'string' && config.model ? config.model : null;
      defaults.effort = typeof config.model_reasoning_effort === 'string' && config.model_reasoning_effort ? config.model_reasoning_effort : null;
      workspaceWrite = isRecord(config.sandbox_workspace_write) ? config.sandbox_workspace_write : {};
      const shell = isRecord(config.shell_environment_policy) ? config.shell_environment_policy : {};
      exclude = Array.isArray(shell.exclude) ? shell.exclude.filter((v) => typeof v === 'string') : [];
      if (gateway && !upstream) {
        const account = await step(c.request('account/read', { refreshToken: false }, { timeoutMs: left() }));
        upstream = upstreamForAccount(account);
      }
      const row = policy();
      const params = {
        cwd, approvalPolicy: row.approvalPolicy, approvalsReviewer: row.approvalsReviewer,
        sandbox: 'read-only', config: threadConfig(),
      };
      const namedModel = model;
      const namedEffort = effort;
      const resuming = threadRan();
      if (threadId && !resuming) log(`codex: thread ${threadId} never ran a turn, so there is nothing to resume; starting a new one`);
      if (model) params.model = model;
      let result;
      if (resuming) {
        result = await resumeThread(c, { threadId, ...params, excludeTurns: true }, { step, left, closed });
      } else {
        result = await step(c.request('thread/start', params, { timeoutMs: left() }));
      }
      const thread = isRecord(result) && isRecord(result.thread) ? result.thread : {};
      if (typeof thread.id !== 'string' || !thread.id) throw new Error('Codex loaded a thread without an id');
      threadId = thread.id;
      const loadedModel = typeof result.model === 'string' && result.model ? result.model : null;
      const loadedEffort = typeof result.reasoningEffort === 'string' && result.reasoningEffort ? result.reasoningEffort : null;
      // What Codex picked for a new thread when Crow named nothing is its
      // default; a resumed thread may say its last turn's.
      if (!resuming && !namedModel) defaults.loadedModel = loadedModel;
      if (!resuming && !namedModel && !namedEffort) defaults.loadedEffort = loadedEffort;
      if (!model && !wantDefault.model) model = loadedModel;
      if (!effort && !wantDefault.effort) effort = loadedEffort;
      sent.model = loadedModel || sent.model;
      sent.effort = loadedEffort || sent.effort;
      clock.clearTimeout(timer);
      if (loadingClient === c) loadingClient = null;
      if (expectedEnds.has(c)) throw new Error('Codex was stopped while it loaded the conversation');
      c.onTerminated((error) => terminated(c, error));
      client = c;
      log(`codex ${harnessVersion || '?'} loaded ${threadId} (${mode}, ${model || 'default model'}, ${result.modelProvider || 'default provider'})`);
      translator.sessionStarted({
        threadId, model, permissionMode: mode, cwd: typeof result.cwd === 'string' ? result.cwd : cwd, harnessVersion,
      }, { announce: resuming });
      loadFrames(early, { warningsOnly: false });
      return c;
    } catch (e) {
      clock.clearTimeout(timer);
      if (loadingClient === c) loadingClient = null;
      // One a force stop or close ended is retired already, and what it said is moot.
      if (!expectedEnds.has(c)) {
        retire(c, 'failed');
        // Its warnings may say why it failed.
        loadFrames(early, { warningsOnly: true });
      }
      throw new Error(oneLine(String((e && e.message) || e), 1000));
    }
  }

  /**
   * `thread/resume`, with what Codex refuses handled as T3 Code handles it
   * (CodexAdapter.ts at 92faad2271; crow#1874): an archived thread is
   * unarchived (`thread/unarchive`) and resumed again, and one Codex is still
   * closing is resumed again once `thread/closed` says it closed, or
   * CLOSING_WAIT_MS later. Each happens once. Anything else fails the load
   * with Codex's words and what to do (resumeRefusal): never a new thread in
   * its place, since the conversation is the session's (ADR 0042, decision 3).
   */
  async function resumeThread(c, params, { step, left, closed }) {
    let unarchived = false;
    let waited = false;
    for (;;) {
      let why;
      try {
        return await step(c.request('thread/resume', params, { timeoutMs: left() }));
      } catch (e) {
        why = (e && e.message) || String(e);
      }
      if (!unarchived && RESUME_REFUSALS.archived.test(why)) {
        unarchived = true;
        log(`codex: conversation ${params.threadId} is archived; unarchiving it to resume it`);
        try {
          await step(c.request('thread/unarchive', { threadId: params.threadId }, { timeoutMs: left() }));
        } catch (e) {
          throw new Error(`Codex couldn't resume conversation ${params.threadId}: it is archived, and Codex didn't unarchive it: `
            + `${asSentence(oneLine(String((e && e.message) || e), 600))} Run codex unarchive ${params.threadId}, then try again.`);
        }
        continue;
      }
      if (!waited && RESUME_REFUSALS.closing.test(why)) {
        waited = true;
        log(`codex: conversation ${params.threadId} is closing; resuming it once it has closed`);
        await step(closed(Math.min(CLOSING_WAIT_MS, left())));
        continue;
      }
      throw new Error(resumeRefusal(params.threadId, why));
    }
  }

  /**
   * Hand the translator what Codex said while the thread loaded: all of it
   * once the thread is known, only its warnings when the load failed. A
   * warning an earlier load showed isn't shown again.
   */
  function loadFrames(frames, { warningsOnly }) {
    for (const [method, params] of frames) {
      if (LOAD_WARNINGS.has(method)) {
        const key = `${method} ${JSON.stringify(params)}`;
        if (shownLoadNotices.has(key)) continue;
        shownLoadNotices.add(key);
        if (shownLoadNotices.size > MAX_LOAD_FRAMES) shownLoadNotices.delete(shownLoadNotices.values().next().value);
      } else if (warningsOnly) {
        continue;
      }
      translator.notification(method, params);
    }
  }

  /** The app-server ended. On purpose, nothing more; on its own, the session crashed. */
  function terminated(c, error) {
    if (c === client) client = null;
    if (expectedEnds.has(c) || stopping || fatal) return;
    fatal = true;
    clearEscalation();
    interruptPending = null;
    const why = oneLine((error && error.message) || 'Codex app-server exited', 1000);
    log(`codex ended: ${why}`);
    if (inFlight && !inFlight.turnId) startFailed(inFlight, why);
    translator.appServerGone({ forced: false, message: why });
    for (const m of queue.splice(0)) translator.messageCancelled(m);
    inFlight = null;
    translator.notice('error', 'codex_exited', `Codex stopped unexpectedly: ${why}`, { turnId: null });
    onFatal(why);
  }

  /**
   * Codex asks before it acts, and waits: the request opens in the contract
   * and its answer is crowd's `respond` (onRespond). Codex resolving it
   * itself aborts `signal`, which cancels it. A request Crow doesn't answer
   * (a dynamic tool call: Crow offers Codex none) is refused, with a notice.
   */
  function serverRequest(c, method, params, { signal } = {}) {
    if (c !== client) throw new CodexRpcError(RPC_ERRORS.INVALID_REQUEST, 'This Codex process is no longer the session\'s');
    const desc = describeCodexRequest(method, params);
    if (!desc) {
      translator.notice('warning', 'request_unsupported', `Codex asked for ${method}, which Crow doesn't answer.`, { data: { method } });
      throw new CodexRpcError(RPC_ERRORS.METHOD_NOT_FOUND, `Crow does not handle ${method}`);
    }
    if (desc.kind === 'mcp_elicitation') {
      elicitations += 1;
      desc.approvalId = `elicitation-${elicitations}`;
    }
    const { request_id: requestId } = translator.requestOpened(desc);
    return new Promise((resolve) => {
      const entry = { desc, resolve };
      pending.set(requestId, entry);
      if (!signal) return;
      const aborted = () => {
        if (pending.get(requestId) !== entry) return;
        translator.requestResolved(requestId, { status: 'cancelled' });
        release(requestId);
      };
      if (signal.aborted) aborted();
      else signal.addEventListener('abort', aborted, { once: true });
    });
  }

  /**
   * Stop waiting on a request nobody will answer: its handler settles with
   * `cancel`'s answer, which Codex ignores once it has resolved the request.
   */
  function release(requestId) {
    const entry = pending.get(requestId);
    if (!entry) return;
    pending.delete(requestId);
    entry.resolve(entry.desc.answer('cancel', {}).result);
  }

  /** crowd's answer to a request (`respond`). Returns an error string, or null. */
  function onRespond(cmd) {
    const requestId = cmd.request_id;
    const entry = pending.get(requestId);
    if (!entry) return 'no pending request ' + requestId;
    let decision = normalizeCodexDecision(cmd.decision);
    if (!decision) return `decision must be one of ${CODEX_DECISIONS.join(', ')} (got ${JSON.stringify(cmd.decision)})`;
    // ADR 0042 records no rule that outlives the session: always is for the session.
    if (decision === 'accept_always') decision = 'accept_for_session';
    const { desc } = entry;
    // What the request doesn't offer is refused. A form with fields also takes `accept` with the answers to them.
    if (desc.offered && !desc.offered.includes(decision) && !(decision === 'accept' && desc.questions)) {
      return `${decision} is not offered for this request`;
    }
    const given = typeof cmd.feedback === 'string' && cmd.feedback.trim() ? cmd.feedback.trim() : undefined;
    // Codex reads a decline's reason only on a legacy approval: elsewhere it would be lost, so it is refused.
    if (given && decision === 'decline' && !desc.supportsFeedback) {
      return 'Codex takes no reason with this decline: decline it, then send your message';
    }
    const feedback = decision === 'decline' ? given : undefined;
    const out = desc.answer(decision, { feedback, answers: cmd.answers });
    if (out.error) return out.error;
    // The turn that asked: the session's, or a subagent's.
    const scope = translator.requestScope(requestId);
    pending.delete(requestId);
    translator.requestResolved(requestId, { status: 'resolved', decision: out.decision, feedback: out.feedback, answers: out.answers });
    entry.resolve(out.result);
    if (out.codexInterrupts) codexInterrupts(scope);
    if (out.interrupt) interruptTurnOf(scope);
    return null;
  }

  /**
   * Codex's own answer (a command's or a file change's `cancel`) stops the
   * turn that asked. When that is the session's open turn, it is being
   * interrupted: a steer waits for the next turn, and the turn is watched
   * as a Stop's is (escalate). A subagent's is its own.
   */
  function codexInterrupts(scope) {
    if (!(scope && scope.main && scope.turnId && scope.turnId === translator.openNativeTurnId)) return;
    translator.interruptRequested();
    // As for Stop: a turn Codex doesn't end in time gets Force stop offered.
    escalate(translator.openTurnId);
  }

  /**
   * Stop the turn that asked where Codex's answer doesn't (a permission
   * request's, a question's or an MCP elicitation's `cancel`): the session's
   * open turn as Stop does, a subagent's turn on its own, whether or not a
   * turn of the session is open.
   */
  function interruptTurnOf(scope) {
    if (!scope || !scope.turnId) return;
    if (scope.main) {
      if (scope.turnId === translator.openNativeTurnId) onInterrupt();
      return;
    }
    const c = client;
    if (!c) return;
    c.request('turn/interrupt', { threadId: scope.threadId, turnId: scope.turnId }).catch((e) => {
      log(`codex: turn/interrupt of ${scope.threadId}/${scope.turnId}: ${(e && e.message) || e}`);
    });
  }

  // --- Turns -----------------------------------------------------------------

  function busyNow() {
    return !!(inFlight || translator.openTurnId || loading);
  }

  function brief() {
    return codexBrief({ permissionMode: mode });
  }

  /**
   * `briefText` is the brief as it stands now: what the turn sends, if Codex
   * doesn't have it. `fallback` names what has no default known (turnFallback).
   */
  function turnParams(message, briefText, fallback = {}) {
    const row = policy();
    const params = {
      threadId,
      clientUserMessageId: message.commandId,
      input: message.input,
      approvalPolicy: row.approvalPolicy,
      approvalsReviewer: row.approvalsReviewer,
      sandboxPolicy: codexSandboxPolicy(mode, workspaceWrite, writableRoots),
    };
    if (model || fallback.model) params.model = model || fallback.model;
    if (effort || fallback.effort) params.effort = effort || fallback.effort;
    if (briefText !== sentBrief) params.additionalContext = briefEntries(briefText);
    return params;
  }

  /** Codex's model catalog (`model/list`), read once, when a default isn't known otherwise. */
  async function modelCatalog(c) {
    if (catalog) return catalog;
    const models = [];
    let cursor = null;
    for (let page = 0; page < 5; page += 1) {
      const answer = await c.request('model/list', cursor ? { cursor } : {});
      if (isRecord(answer) && Array.isArray(answer.data)) models.push(...answer.data.filter(isRecord));
      cursor = isRecord(answer) && typeof answer.nextCursor === 'string' && answer.nextCursor ? answer.nextCursor : null;
      if (!cursor) break;
    }
    catalog = models;
    return catalog;
  }

  /**
   * Name the default model or effort where none is chosen (`null` in
   * set_options, or an effort nobody chose after a model change): Codex
   * would otherwise keep the last turn's. Only the catalog is awaited, and
   * what it gives is applied after, to what is still unchosen: a model or
   * effort set_options named while `model/list` was answered stands. A
   * default Codex can't name stays unknown, for the next turn to look up
   * again (turnFallback).
   */
  async function resolveDefaults(c, lastModel) {
    let entries = null;
    for (;;) {
      if (model && effort) return;
      const pick = pickDefaults(entries, lastModel);
      if (pick.needsCatalog) {
        try {
          entries = await modelCatalog(c);
        } catch (e) {
          log(`codex: model/list failed: ${(e && e.message) || e}`);
          entries = [];
        }
        continue;
      }
      if (!model && pick.model) {
        wantDefault.model = false;
        model = pick.model;
      }
      if (!effort && pick.effort) {
        wantDefault.effort = false;
        effort = pick.effort;
      }
      return;
    }
  }

  /**
   * The model and effort the next turn names, defaults looked up but not
   * taken: what `options` shows. Null for one Codex can't name now.
   */
  async function optionsInEffect() {
    let pick = pickDefaults(catalog, sent.model);
    if (pick.needsCatalog && client) {
      try {
        const entries = await modelCatalog(client);
        pick = pickDefaults(entries, sent.model);
      } catch (e) {
        log(`codex: model/list failed: ${(e && e.message) || e}`);
      }
    }
    return { model: pick.model, effort: pick.model ? pick.effort : null };
  }

  /**
   * What a turn names where Codex couldn't say its default: the last turn's,
   * for this turn only, and a notice says so. The next turn looks it up again.
   */
  function turnFallback() {
    const fallback = {};
    if (!model && sent.model) {
      fallback.model = sent.model;
      translator.notice('warning', 'options_failed', `Codex didn't say which model is its default, so this turn stays on ${sent.model}.`);
    }
    if (!effort && sent.effort) {
      fallback.effort = sent.effort;
      const of = model || fallback.model;
      translator.notice('warning', 'options_failed', `Codex didn't say what ${of || 'the model'}'s default effort is, so this turn stays on ${sent.effort}.`);
    }
    return fallback;
  }

  /**
   * The defaults for what the operator left unchosen, from the config, the
   * load, then the catalog (`entries`, null until read). `needsCatalog`
   * says one of them needs the catalog, which isn't read yet. A model with
   * no default known stays `lastModel`, whose default effort the turn takes.
   */
  function pickDefaults(entries, lastModel) {
    const fromCatalog = (find, field) => {
      const entry = (entries || []).find(find);
      return entry && typeof entry[field] === 'string' && entry[field] ? entry[field] : null;
    };
    const m = model || defaults.model || defaults.loadedModel || fromCatalog((e) => e.isDefault === true, 'model');
    const effortOf = m || lastModel || null;
    const e = effort || defaults.effort || (effortOf === defaults.loadedModel ? defaults.loadedEffort : null)
      || fromCatalog((x) => x.model === effortOf || x.id === effortOf, 'defaultReasoningEffort');
    return { model: m, effort: e, needsCatalog: entries === null && (!m || !e) };
  }

  function startFailed(message, why) {
    if (interruptPending === message) interruptPending = null;
    if (message.settled) return;
    message.settled = true;
    translator.turnStartFailed(message, why);
  }

  /**
   * Run `message` as the next turn. Its `input` (images as data URLs, up to
   * 20 MiB) goes once Codex has the turn or the message failed: nothing
   * after needs it.
   */
  async function run(message) {
    try {
      await runTurn(message);
    } finally {
      message.input = null;
    }
  }

  /** `run`'s work: load the thread first if no app-server runs, then `turn/start`. */
  async function runTurn(message) {
    inFlight = message;
    let c;
    try {
      c = await load();
    } catch (e) {
      const why = oneLine(String((e && e.message) || e), 1000);
      startFailed(message, why);
      if (inFlight === message) inFlight = null;
      pump();
      return;
    }
    if (stopping || message.settled) return;
    if (!model || !effort) {
      await resolveDefaults(c, sent.model);
      if (stopping || message.settled) return;
    }
    const briefText = brief();
    const params = turnParams(message, briefText, turnFallback());
    translator.expectTurn(message);
    let result;
    try {
      result = await c.request('turn/start', params);
    } catch (e) {
      // An app-server that died, or was force stopped, meanwhile has failed
      // the message already; anything else fails it here, never silently.
      if (message.settled) return;
      startFailed(message, oneLine(String((e && e.message) || e), 1000));
      if (inFlight === message) inFlight = null;
      pump();
      return;
    }
    sent.model = params.model || sent.model;
    sent.effort = params.effort || sent.effort;
    // What this turn sent, not the brief now: the mode may have changed while Codex answered.
    if (params.additionalContext) sentBrief = briefText;
    const turn = isRecord(result) && isRecord(result.turn) ? result.turn : null;
    if (turn && typeof turn.id === 'string' && turn.id) translator.turnStarted(turn.id, message);
    if (interruptPending === message) {
      // Interrupted while Codex started it: now it has a turn to interrupt.
      interruptPending = null;
      if (client === c && turn && translator.openNativeTurnId === turn.id) sendInterrupt(c, turn.id);
    }
  }

  /** The next waiting message, once nothing runs. */
  function pump() {
    if (stopping || fatal || busyNow() || !queue.length) return;
    run(queue.shift());
  }

  // --- Commands --------------------------------------------------------------

  function remember(id) {
    seen.add(id);
    if (seen.size > 4096) seen.delete(seen.values().next().value);
  }

  function onMessage(cmd) {
    const id = cmd.command_id;
    if (typeof id !== 'string' || !UUID_RE.test(id)) return 'command_id must be a UUID';
    if (seen.has(id)) return null;
    const mode_ = cmd.mode === undefined ? 'start' : cmd.mode;
    if (!['start', 'steer', 'queue'].includes(mode_)) return 'mode must be start, steer or queue';
    let content = cmd.content !== undefined ? cmd.content : cmd.text;
    let attached = null;
    if (cmd.attachments !== undefined && cmd.attachments !== null) {
      const asText = typeof content === 'string' ? content
        : Array.isArray(content) ? null : content === undefined ? '' : content;
      attached = attachmentContent(asText === null ? '' : asText, cmd.attachments, { ...(files || {}), agent: 'Codex' });
      if (attached.error) return attached.error;
      const blocks = asText === null ? content.slice() : [];
      if (attached.text) blocks.push({ type: 'text', text: attached.text });
      for (const image of attached.images) blocks.push(image.block);
      content = blocks;
    }
    const parsed = parseMessageContent(content);
    if (parsed.error) return parsed.error;
    if (attached && attached.images.length) {
      const first = parsed.images.length - attached.images.length;
      attached.images.forEach((image, i) => { parsed.images[first + i].name = image.name; });
    }
    remember(id);
    // A steer goes into the running turn; with none to steer it waits, as a queued message does.
    const steer = mode_ === 'steer' && canSteer();
    const wait = steer || busyNow() || queue.length > 0;
    const message = translator.userMessage({
      commandId: id, text: parsed.text, images: parsed.images, delivery: steer ? 'steer' : wait ? 'queue' : 'start', wait,
    });
    message.input = codexUserInput(parsed.blocks);
    sentSeq += 1;
    message.seq = sentSeq;
    if (steer) steerTurn(message);
    else if (wait) queue.push(message);
    else run(message);
    for (const note of attached ? attached.notes : []) {
      translator.notice(note.reason === 'not_image' ? 'info' : 'warning', 'attachment_as_path', note.text,
        { data: { path: note.path, reason: note.reason } });
    }
    return null;
  }

  /** Whether a steer can go into the running turn: one Codex runs, not being interrupted. */
  function canSteer() {
    return !!client && !!translator.openNativeTurnId && !translator.interruptRequestedNow;
  }

  /**
   * Send `message` into the running turn (`turn/steer`). It is the turn's
   * once Codex echoes its command id (the translator's steerTaken); refused,
   * it waits for the next turn instead.
   */
  function steerTurn(message) {
    const c = client;
    steers.push(message);
    c.request('turn/steer', {
      threadId, expectedTurnId: translator.openNativeTurnId, input: message.input, clientUserMessageId: message.commandId,
    }).catch((e) => {
      const i = steers.indexOf(message);
      // Taken after all, or the turn ended first and settleSteers queued it.
      if (i === -1 || message.turnId) return;
      steers.splice(i, 1);
      log(`codex: turn/steer failed (${(e && e.message) || e}); the message runs as the next turn`);
      if (stopping || fatal) {
        translator.messageCancelled(message);
        return;
      }
      translator.steerRequeued(message);
      enqueue([message]);
      pump();
    });
  }

  /** Put messages back in the queue, which stays in the order crowd sent them. */
  function enqueue(messages) {
    queue.push(...messages);
    queue.sort((a, b) => a.seq - b.seq);
  }

  /**
   * The turn ended: a steer Codex took is done with, and one it didn't take
   * runs as a turn of its own, ahead of the messages sent after it.
   */
  function settleSteers() {
    const left = [];
    for (const message of steers.splice(0)) {
      if (message.turnId) message.input = null;
      else left.push(message);
    }
    for (const message of left) translator.steerRequeued(message);
    if (left.length) enqueue(left);
  }

  function onInterrupt() {
    const nativeTurn = translator.openNativeTurnId;
    const c = client;
    if (nativeTurn && c) sendInterrupt(c, nativeTurn);
    // Its `turn/start` is on the way: interrupt the turn once Codex names it (runTurn).
    else if (inFlight && !inFlight.turnId && !inFlight.settled) interruptPending = inFlight;
    return null;
  }

  /**
   * `turn/interrupt` to the open turn and to the subagent turns running for
   * it (Codex interrupts only the thread named), then watch for its end
   * (escalate). A turn that ended before Codex answered has nothing to
   * interrupt: that error is no failure.
   */
  function sendInterrupt(c, nativeTurn) {
    const turnId = translator.openTurnId;
    translator.interruptRequested();
    for (const target of [{ threadId, turnId: nativeTurn }, ...translator.subagentTurns]) {
      c.request('turn/interrupt', target).catch((e) => {
        const why = (e && e.message) || String(e);
        if (target.threadId !== threadId || translator.openNativeTurnId !== nativeTurn) {
          log(`codex: turn/interrupt of ${target.threadId}/${target.turnId}: ${why}`);
          return;
        }
        translator.notice('warning', 'interrupt_failed', `Interrupt failed: ${why}`);
      });
    }
    escalate(turnId);
  }

  /** When the interrupted turn is still open `interruptTimeoutMs` later, say so: crowd offers Force stop. */
  function escalate(turnId) {
    if (!turnId || (escalation && escalation.turnId === turnId)) return;
    clearEscalation();
    const mine = { turnId, timer: null };
    mine.timer = clock.setTimeout(() => {
      if (escalation !== mine) return;
      escalation = null;
      if (translator.openTurnId !== turnId) return;
      translator.notice('warning', 'interrupt_unresponsive',
        `Codex did not stop within ${Math.round(interruptTimeoutMs / 1000)} s of the interrupt. Force stop ends its process.`, { turnId });
    }, interruptTimeoutMs);
    escalation = mine;
  }

  function clearEscalation() {
    if (!escalation) return;
    clock.clearTimeout(escalation.timer);
    escalation = null;
  }

  /** One command from the runner. Returns an error string, or null. */
  function handle(cmd) {
    if (!cmd || typeof cmd !== 'object') return 'command must be an object';
    if (stopping) return 'the runner is stopping';
    if (fatal) return 'Codex stopped unexpectedly';
    switch (cmd.op) {
      case 'message': return onMessage(cmd);
      case 'interrupt': return onInterrupt();
      case 'respond': return onRespond(cmd);
      default: return 'unknown op ' + cmd.op;
    }
  }

  /**
   * Kill the app-server's process group now. The open turn ends interrupted
   * and what Codex asked is cancelled; a message whose turn hadn't started
   * fails. Waiting messages (and steers Codex hadn't taken) stay, and run on
   * the next app-server, which resumes the thread once this one has exited
   * (it holds the thread until then). Returns whether one was running.
   */
  function forceStop() {
    const c = client || loadingClient;
    const stopped = inFlight;
    clearEscalation();
    interruptPending = null;
    // Gone before the turn closes: closing it runs the next waiting message,
    // which must load a new app-server, never reach this one.
    client = null;
    inFlight = null;
    if (c) retire(c, 'force stopped');
    translator.interruptRequested();
    if (stopped && !stopped.turnId) startFailed(stopped, 'Codex was force stopped before the turn started');
    translator.appServerGone({ forced: true });
    // The next message (or one waiting) starts a new app-server once this load has failed.
    if (loading) loading.then(pump, pump);
    else pump();
    return !!c;
  }

  /**
   * Change the mode, model or effort: every `turn/start` carries them, so the
   * next turn has them. A null model or effort is Codex's default, which the
   * next turn names (Codex keeps the last turn's otherwise). A new model
   * takes its own default effort unless the operator chose one: an effort
   * Codex loaded or a default looked up was the old model's. (crowd resets a
   * chosen effort the new model lacks itself.)
   */
  function setOptions(change) {
    if ('permission_mode' in change && change.permission_mode) mode = change.permission_mode;
    if ('model' in change) {
      const next = change.model || null;
      if (next !== model && !effortChosen) {
        effort = null;
        wantDefault.effort = true;
      }
      model = next;
      wantDefault.model = !model;
    }
    if ('effort' in change) {
      effort = change.effort || null;
      effortChosen = !!effort;
      wantDefault.effort = !effort;
    }
  }

  /**
   * Stop: end the app-server (stdin's end, then SIGTERM, then SIGKILL).
   * `done` settles once it exited. What it was doing ends here, before the
   * runner's `session.ended`, as Claude's does when its query is closed: the
   * open turn and its items end interrupted with their text flushed, a
   * message whose turn hadn't started and the waiting ones are cancelled.
   * Codex's later frames are dropped (`client` is cleared first).
   */
  function close() {
    if (closing) return closing;
    stopping = true;
    clearEscalation();
    interruptPending = null;
    const c = client || loadingClient;
    client = null;
    const stopped = inFlight;
    inFlight = null;
    translator.interruptRequested();
    if (stopped && !stopped.turnId && !stopped.settled) {
      stopped.settled = true;
      translator.messageCancelled(stopped);
    }
    translator.appServerGone({ forced: true });
    for (const m of queue.splice(0)) translator.messageCancelled(m);
    if (!c) {
      closing = Promise.resolve();
    } else {
      expectedEnds.add(c);
      closing = c.close({ graceMs: CLOSE_GRACE_MS }).then(() => {}, () => {});
    }
    closing.then(resolveDone);
    return closing;
  }

  /**
   * The loaded thread's earlier turns as events (crow#1874,
   * codex-history.mjs), read from this app-server with `thread/turns/list`. The
   * runner sends them when crowd's store holds nothing of the conversation
   * (`import_history`). Throws when no resumed thread is loaded, or Codex
   * can't read its turns.
   */
  async function importHistory() {
    const c = client;
    if (!c || !threadId || threadId !== resumeId) throw new Error('no resumed conversation is loaded');
    return importCodexHistory({ client: c, sessionId, threadId, limits, clock });
  }

  return {
    translator,
    handle,
    load,
    importHistory,
    forceStop,
    setOptions,
    optionsInEffect,
    close,
    /** Settles once `close` has ended the app-server. */
    done,
    /**
     * Codex's tasks (work past its turn: a command still running, a
     * subagent) can't be stopped one at a time from Crow. A stop ends them
     * with the session.
     */
    stopTask: (taskId) => Promise.resolve(translator.liveTasks.some((t) => t.task_id === taskId)
      ? { task_id: taskId, stopped: false, reason: 'unsupported' }
      : { task_id: taskId, stopped: false, reason: 'unknown_task' }),
    stopAllTasks: () => Promise.resolve(translator.liveTasks.map((t) => ({ task_id: t.task_id, stopped: false, reason: 'unsupported' }))),
    /** What Codex asked and waits on. */
    get pendingCount() { return pending.size; },
    get pendingRequestIds() { return Array.from(pending.keys()); },
    /** Messages not yet running: queued, steers Codex hasn't taken, and one whose turn hasn't started. */
    get waitingMessages() {
      return queue.length + steers.filter((m) => !m.turnId).length + (inFlight && !inFlight.turnId ? 1 : 0);
    },
    /** A message's `turn/start` is on its way, before Codex names the turn: an interrupt waits for it. */
    get starting() { return !!(inFlight && !inFlight.turnId && !inFlight.settled); },
    /** The thread crowd may resume: none until it ran a turn. */
    get conversationId() { return threadRan() ? threadId : null; },
    get model() { return model; },
    get effort() { return effort; },
    get permissionMode() { return mode; },
    /** Whether every load keeps the clone's own config out (a review, crow#1875): the start reports it to crowd. */
    get reviewIsolation() { return reviewIsolation; },
    get harnessVersion() { return harnessVersion; },
    get running() { return !!client; },
  };
}
