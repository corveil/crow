// The OpenCode bridge (crow#2036, ADR 0050): one Crow session's own
// `opencode serve`, driven for the runner the way codex-bridge.mjs drives
// `codex app-server`.
//
// The bridge owns the server (opencode-server.mjs) and the commands;
// opencode-events.mjs owns the events, opencode-requests.mjs what OpenCode asks.
//
// - **Permissions are the session's rules** (`opencodeRules`), which OpenCode
//   reads after its agent's. A change of mode replaces them before the next
//   turn, on the session and on its subagents. "For the session" adds a rule to
//   them, never to OpenCode's saved ones. What is never offered stays denied
//   whatever was accepted: those rules come last.
// - **The queue is the runner's**, not OpenCode's inbox. OpenCode would run its
//   own queue inside one execution, and after a restart with the next prompt,
//   whatever happened between. So only what is to be read now goes to the
//   inbox: a turn's message, or a steer. A steer the turn ended without is
//   taken back out and runs as the next turn.
// - **A resumed session runs nothing by itself.** `--stdio` servers never pick
//   up cut work (only OpenCode's own background service does), and what was
//   left in the inbox is deleted before anything is sent.
// - **The brief is an instruction entry** of the session, set at each load, and
//   checked after each compaction: sent again if it was lost.
// - **A review loads nothing from the pull request's clone** (crow#2039):
//   OpenCode's project config is off, and each load asks the server what it
//   has, before a message is sent. Anything from the clone, or no answer that
//   shows it, fails the load (`cloneKeptOut`).
// - **Nothing is sent to a model OpenCode hosts unless somebody chose it**
//   (`hostedRefusal`). The conversation loads; each message is refused, with
//   the ways out, until a model is chosen or a sign-in changes the default.
// - **A gateway session** gets one provider, Crow's, whose address is the
//   runner's relay (opencode-relay.mjs): the key never enters OpenCode's
//   process. The plugin refuses every other provider's models.

import { randomBytes } from 'node:crypto';
import { realpathSync } from 'node:fs';
import { INTERRUPT_TIMEOUT_MS, attachmentContent, parseMessageContent } from './bridge.mjs';
import { GATEWAY_KEY_ENV, GATEWAY_SESSION_ENV, GATEWAY_VERSION_ENV, LOAD_TIMEOUT_MS } from './codex-bridge.mjs';
import { viewedImageSaver } from './image-files.mjs';
import { signInCommand, usableConnections } from './opencode-account.mjs';
import { createOpencodeTranslator } from './opencode-events.mjs';
import { CROW_PLUGIN_ID } from './opencode-plugin.mjs';
import { readGatewayModels, relayOptions, relayProxyExemption, startGatewayRelay } from './opencode-relay.mjs';
import { OPENCODE_DECISIONS, describeForm, describePermission, normalizeOpencodeDecision, requestShown } from './opencode-requests.mjs';
import {
  CLOSE_GRACE_MS, KILL_GRACE_MS, ensureOpencodeFiles, opencodePaths, opencodeServerEnv, readOpencodeVersion, spawnOpencodeServer,
  versionProblem,
} from './opencode-server.mjs';
import { OPENCODE_BRIEF } from './question-brief.mjs';
import { oneLine } from './runtime-events.mjs';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const ENV_NAME_RE = /^[A-Za-z_][A-Za-z0-9_]{0,127}$/;
const SESSION_ID_RE = /^ses_[A-Za-z0-9_-]{1,128}$/;
const MCP_NAME_RE = /^[A-Za-z0-9_-]{1,64}$/;
/** An effort is one of the model's variants, which each model names itself. */
const EFFORT_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
const MAX_WRITABLE_ROOTS = 16;

/** The one provider of a session behind a gateway. */
export const GATEWAY_PROVIDER = 'crow-corveil';
export const BRIEF_ENTRY = 'crow.brief';
/** How long the next load waits for an ended server to exit. */
export const RETIRED_EXIT_WAIT_MS = KILL_GRACE_MS + 2_000;
/** How often the load asks whether the plugin is active. */
export const PLUGIN_POLL_MS = 50;
/** A prompt OpenCode took but hasn't delivered in this long is looked for in its inbox. */
export const DELIVERY_CHECK_MS = 10_000;
export const STOP_TASK_TIMEOUT_MS = 10_000;
/** After an answer that never came: how long a delivery that crossed it on the event stream may take. */
export const DELIVERY_GRACE_MS = 500;
/** How long OpenCode gets to say whether somebody chose the model it hosts. No answer refuses the message. */
export const HOSTED_CHECK_TIMEOUT_MS = 10_000;
/** A form's decline carries its message in the URL, and OpenCode refuses a request line and headers over 16 KB. */
export const MAX_FORM_FEEDBACK_URL_CHARS = 12_000;
/** What `mcpConfig` hands on. A server that needs more is refused, not started without it. */
const MCP_FIELDS = new Set(['command', 'args', 'env', 'cwd', 'url', 'http_headers', 'enabled']);

/**
 * Tools no rule can name on their own, since they ask under `edit`: the plugin
 * removes them (opencode-plugin.mjs). `opencode_worktree_create` does since
 * 2.7.0 (crow#2085); its rule in DENIED_ACTIONS is for what came before.
 */
export const REMOVED_TOOLS = Object.freeze(['opencode_worktree_create', 'opencode_worktree_remove']);
/**
 * Tools a Crow session doesn't have: OpenCode's own sessions, worktrees and
 * automations (Crow keeps those), the code runner (`execute`, below), a browser
 * (one action for all its tools), and what would run on a model Crow doesn't
 * see.
 *
 * `execute` also has OpenCode's only page fetch since 2.7.0, which dropped
 * `webfetch`, and stays denied all the same (crow#2086, tried on 2.7.0):
 * running a script asks nothing. With OpenCode's release flags its calls ask as
 * the tools themselves do, but the user's own config can turn on experimental
 * ones whose calls don't (`llm()`, a local artifact). And with `execute` offered,
 * MCP tools are only listed inside scripts, so they lose their own rows and names.
 * `opencode_api` is what a script needs to call OpenCode's own server: a second
 * guard, since `auto` would allow it.
 *
 * Each by its own name, never a pattern: an MCP tool's action is
 * `<server>_<tool>`, so `browser_*` would deny a user's server called `browser`.
 * One a newer OpenCode adds asks until it is named here; the live test looks for those.
 */
export const DENIED_ACTIONS = Object.freeze(['execute', 'opencode_api', 'browser', 'generate_video', 'classify', 'opencode_list_mcp_events',
  ...['create', 'update', 'list', 'pause', 'resume', 'delete'].map((t) => `automation_${t}`),
  ...['rename', 'move', 'search', 'read', 'create', 'prompt', 'interrupt'].map((t) => `opencode_session_${t}`),
  ...['create', 'list'].map((t) => `opencode_worktree_${t}`)]);
/**
 * A review's config, over the user's own. A compaction keeps no recent message
 * word for word: those can hold a nested AGENTS.md of the clone, which the
 * plugin takes out of requests but not out of that text. And no formatter runs
 * after an edit: they run the project's own.
 */
export const REVIEW_CONFIG = Object.freeze({ compaction: { keep: { tokens: 0 }, background: false }, formatter: false });
/** OpenCode's own provider, whose free models need no account. */
const HOSTED_PROVIDER = 'opencode';
/** Reading and asking, which every mode allows. */
const ALLOWED_ACTIONS = ['read', 'glob', 'grep', 'skill', 'subagent', 'question', 'todowrite', 'opencode_models', 'opencode_list_mcp_resources'];
/** Names a rule decides for OpenCode's own tool, which an MCP server's tool could have too. */
const OWN_TOOLS = [...new Set([...DENIED_ACTIONS, ...REMOVED_TOOLS, ...ALLOWED_ACTIONS])];

const realClock = { now: () => Date.now(), setTimeout: (fn, ms) => setTimeout(fn, ms), clearTimeout: (h) => clearTimeout(h) };

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }
function isAbsolutePath(p) { return typeof p === 'string' && p.startsWith('/'); }
function realOr(p) { try { return realpathSync(p); } catch (_) { return p; } }
function why(e) { return oneLine(String((e && e.message) || e), 1000); }

/** A message Crow doesn't send, since it would go to a model OpenCode hosts that nobody chose. */
class HostedModelRefusal extends Error {}
const HOSTED_FAILURE = Object.freeze({ class: 'permission_error', code: 'hosted_model' });

/**
 * Whether the user's config chose OpenCode's hosted provider: `model` names
 * this very model, or the provider has a key there (their own account, which
 * OpenCode doesn't list as a connection). What a later entry says wins.
 * OpenCode answers with the model taken apart, `{providerID, model, variant?}`,
 * not as the file has it (`provider/model#variant`), and with `model` where its
 * other calls say `id` (2.6.7). Any variant of the model chooses it.
 * `entries` can hold a user's API key: it is never logged.
 */
function configChoseHosted(entries, on) {
  const documents = entries.map((e) => e.info).filter(isRecord);
  const named = documents.map((d) => d.model).filter((m) => m !== undefined).at(-1);
  if (on && isRecord(named) && named.providerID === on.providerID && named.model === on.id) return true;
  const at = (v, ...keys) => keys.reduce((o, k) => (isRecord(o) ? o[k] : undefined), v);
  return documents.some((d) => str(at(d, 'providers', HOSTED_PROVIDER, 'settings', 'apiKey')) || str(at(d, 'provider', HOSTED_PROVIDER, 'options', 'apiKey')));
}

/**
 * The mode a session runs in. `auto` runs everything unasked, and OpenCode has
 * no sandbox, so a session gets it only when the operator chose that for its
 * kind (`run_without_asking`, crow#2039). Any other that asks for it asks the operator.
 */
export function opencodeMode(mode, runWithoutAsking = false) { return !mode || (mode === 'auto' && !runWithoutAsking) ? 'default' : mode; }

/**
 * A session's rules (ADR 0050's table). The last rule that matches decides.
 *
 *   plan         edits are denied; commands, and reads outside the project, ask
 *   default      edits, commands and what reaches outside the project ask
 *   acceptEdits  edits in the project are allowed; the rest asks
 *   dontAsk      what would ask is denied
 *   auto         nothing asks: commands, edits and paths anywhere are allowed
 */
export function opencodeRules({ mode = 'default', accepted = [], writableRoots = [], gateway = false } = {}) {
  const rule = (action, effect, resource = '*') => ({ action, resource, effect });
  const ask = mode === 'dontAsk' ? 'deny' : mode === 'auto' ? 'allow' : 'ask';
  return [
    rule('*', ask),
    ...ALLOWED_ACTIONS.map((a) => rule(a, 'allow')),
    // Secrets, as OpenCode's own agents ask for them.
    rule('read', ask, '*.env'), rule('read', ask, '*.env.*'), rule('read', 'allow', '*.env.example'),
    rule('external_directory', ask),
    ...writableRoots.map((root) => rule('external_directory', 'allow', `${root.replace(/\/+$/, '')}/*`)),
    rule('edit', mode === 'acceptEdits' ? 'allow' : ask),
    rule('shell', ask),
    ...accepted,
    ...(mode === 'plan' ? [rule('edit', 'deny')] : []),
    ...DENIED_ACTIONS.map((a) => rule(a, 'deny')),
    // It would go to a provider that isn't the gateway.
    ...(gateway ? [rule('generate_image', 'deny')] : []),
  ];
}

/** `provider/model` as OpenCode's reference. Behind a gateway every id is the gateway's, with or without the provider. */
export function modelRef(model, { gateway = false, effort = null } = {}) {
  if (!model) return null;
  const own = `${GATEWAY_PROVIDER}/`;
  const slash = model.indexOf('/');
  const ref = gateway ? { providerID: GATEWAY_PROVIDER, id: model.startsWith(own) ? model.slice(own.length) : model }
    : { providerID: model.slice(0, slash), id: model.slice(slash + 1) };
  return effort ? { ...ref, variant: effort } : ref;
}

/** What is wrong with an OpenCode `start`'s own options, or null. */
export function opencodeStartProblem(o, env = process.env) {
  if (o.resume != null && o.resume !== '' && (typeof o.resume !== 'string' || !SESSION_ID_RE.test(o.resume))) return 'options.resume must be an OpenCode session id (ses_…)';
  if (o.effort != null && (typeof o.effort !== 'string' || !EFFORT_RE.test(o.effort))) return `unknown effort ${o.effort}`;
  if (o.model != null && (typeof o.model !== 'string' || !o.model)) return 'options.model must be a model id';
  // Behind a gateway every id is the gateway's.
  if (o.model != null && o.gateway == null && !/^[^/\s]+\/\S+$/.test(o.model)) return `OpenCode names a model provider/model; ${oneLine(o.model, 100)} has no provider`;
  if (o.gateway != null) {
    const g = o.gateway;
    if (!isRecord(g)) return 'options.gateway must be {base_url}';
    if (typeof g.base_url !== 'string' || !/^https?:\/\/[^\s"@?#]+$/.test(g.base_url)) return 'options.gateway.base_url must be an http(s) URL';
    if (g.provider != null && g.provider !== GATEWAY_PROVIDER) return `options.gateway.provider must be ${GATEWAY_PROVIDER}`;
    if (g.name != null && (typeof g.name !== 'string' || !g.name)) return 'options.gateway.name must be a name';
    if (!env[GATEWAY_KEY_ENV]) return `the gateway's key isn't in the runner's environment (${GATEWAY_KEY_ENV})`;
  }
  if (o.exclude_env != null && (!Array.isArray(o.exclude_env) || !o.exclude_env.every((n) => typeof n === 'string' && ENV_NAME_RE.test(n)))) {
    return 'options.exclude_env must be a list of variable names';
  }
  if (o.mcp_servers != null) {
    if (!isRecord(o.mcp_servers)) return 'options.mcp_servers must map a name to a server';
    for (const [name, server] of Object.entries(o.mcp_servers)) {
      if (!MCP_NAME_RE.test(name)) return `options.mcp_servers: ${JSON.stringify(name)} isn't a server name`;
      if (!isRecord(server) || (typeof server.command !== 'string' && typeof server.url !== 'string')) return `options.mcp_servers.${name} needs a command or a url`;
      const unknown = Object.keys(server).find((k) => !MCP_FIELDS.has(k));
      if (unknown) return `options.mcp_servers.${name}.${unknown} isn't something Crow can give OpenCode`;
    }
  }
  if (o.writable_roots != null) {
    const roots = o.writable_roots;
    if (!Array.isArray(roots) || roots.length > MAX_WRITABLE_ROOTS || !roots.every((r) => isAbsolutePath(r) && r !== '/' && !/[*?]/.test(r))) {
      return 'options.writable_roots must be a list of absolute folders';
    }
  }
  for (const key of ['review_isolation', 'run_without_asking']) if (o[key] != null && typeof o[key] !== 'boolean') return `options.${key} must be true or false`;
  if (o.review_isolation === true && o.run_without_asking === true) return 'a review never runs without asking: OpenCode has no sandbox';
  if (o.skills_plugin != null && !isAbsolutePath(o.skills_plugin)) return 'options.skills_plugin must be an absolute folder';
  for (const key of ['setting_sources', 'settings', 'additional_directories', 'chrome', 'prompt_suggestions']) {
    if (o[key] != null) return `options.${key} is Claude Code's; OpenCode doesn't take it`;
  }
  return null;
}

/** Crow's MCP servers (as config.toml has them for Codex) in OpenCode's config. */
function mcpConfig(servers) {
  const out = {};
  for (const [name, s] of Object.entries(servers)) {
    const off = s.enabled === false ? { disabled: true } : {};
    out[name] = typeof s.url === 'string' ? { type: 'remote', url: s.url, ...(isRecord(s.http_headers) ? { headers: s.http_headers } : {}), ...off }
      : {
        type: 'local', command: [s.command, ...(Array.isArray(s.args) ? s.args : [])],
        ...(isRecord(s.env) ? { environment: s.env } : {}), ...(str(s.cwd) ? { cwd: s.cwd } : {}), ...off,
      };
  }
  return out;
}

/** The gateway's models as OpenCode's one provider: Claude over the Messages API, the rest over Chat Completions. */
export function gatewayProvider({ url, token, name, models }) {
  const out = {};
  for (const m of models) {
    const claude = /(^|\/)claude-/.test(m.id);
    out[m.id] = {
      name: str(m.display_name) || str(m.name) || m.id, capabilities: { tools: true },
      ...(claude ? { package: '@opencode/ai/providers/anthropic' } : {}),
      ...(Number.isInteger(m.context_length) && m.context_length > 0
        ? { limit: { context: m.context_length, output: Number.isInteger(m.max_output_tokens) && m.max_output_tokens > 0 ? m.max_output_tokens : 32_000 } } : {}),
    };
  }
  return { name: name || 'Corveil', package: '@opencode/ai/providers/openai-compatible', settings: { baseURL: url, apiKey: token }, models: out };
}

/**
 * @param {object} deps
 * @param {string}   deps.sessionId
 * @param {Function} deps.emit
 * @param {object}   deps.options     `{cwd, binary, resume, permissionMode, model, effort, gateway, excludeEnv, mcpServers, writableRoots, skillsPlugin, reviewIsolation, runWithoutAsking}`.
 * @param {object}  [deps.env]        The runner's environment.
 * @param {Function} [deps.onFatal]   `(message) => void`: the server died on its own.
 * @param {string}  [deps.crowVersion]
 * @param {object}  [deps.clock]
 * @param {Function} [deps.log]
 * @param {Function} [deps.spawnServer]  opencode-server.mjs `spawnOpencodeServer`, and the rest of what a test replaces:
 * @param {Function} [deps.readVersion]
 * @param {Function} [deps.startRelay]
 * @param {Function} [deps.readModels]
 * @param {Function} [deps.ensureFiles]
 */
export function createOpencodeBridge(deps) {
  const {
    sessionId, emit, options, env = process.env, onFatal = () => {}, crowVersion = null, clock = realClock, log = () => {},
    files = undefined, limits = undefined, loadTimeoutMs = LOAD_TIMEOUT_MS, interruptTimeoutMs = INTERRUPT_TIMEOUT_MS,
    spawnServer = spawnOpencodeServer, readVersion = readOpencodeVersion, startRelay = startGatewayRelay, readModels = readGatewayModels,
    ensureFiles = ensureOpencodeFiles,
  } = deps;
  const { cwd } = options;
  const gateway = options.gateway || null;
  const writableRoots = (Array.isArray(options.writableRoots) ? options.writableRoots : []).filter(isAbsolutePath);
  const reviewIsolation = options.reviewIsolation === true;
  let runWithoutAsking = options.runWithoutAsking === true && !reviewIsolation;

  let client = null;
  let loading = null;
  let loadingClient = null;
  const expectedEnds = new WeakSet();
  let retiredExit = null;
  /** The gateway's relay and models: one for the bridge's life, whatever happens to the server. */
  let routing = null;

  let conversation = typeof options.resume === 'string' && options.resume ? options.resume : null;
  let mode = opencodeMode(options.permissionMode, runWithoutAsking);
  let model = options.model || null;
  let effort = options.effort || null;
  /** What a session with no model chosen runs on, as OpenCode says. */
  let defaultModel = null;
  let defaultAgent = null;
  let hasPlanAgent = false;
  let harnessVersion = null;
  /** The rules "for the session" added. */
  const accepted = [];
  /** What OpenCode has now: compared with what is wanted before each turn. Null while a change is out, and after one that failed: it may have either. */
  let applied = { mode: null, rules: null, agent: null, model: null };
  let syncing = Promise.resolve();
  /** `provider/model` → its context window. */
  const windows = new Map();

  /** The message being sent, or whose turn runs. */
  let inFlight = null;
  const queue = [];
  const steers = [];
  let settling = 0;
  let sentSeq = 0;
  /** request id → {desc, answering, sent}: the answer Crow has for it, and whether that went to OpenCode. */
  const pending = new Map();
  let escalation = null;
  let interruptPending = null;
  const seen = new Set();
  const saidShared = new Set();
  /** The server that showed somebody chose the hosted model: not asked again. */
  let hostedChosenOn = null;
  let saidHosted = false;
  let stopping = false;
  let fatal = false;
  let closing = null;
  let resolveDone;
  const done = new Promise((resolve) => { resolveDone = resolve; });

  const translator = createOpencodeTranslator({
    sessionId, emit, clock, limits, log, saveImage: viewedImageSaver(env.CROW_ARTIFACTS_DIR),
    contextWindow: (m) => windows.get(`${m.providerID}/${m.id}`),
    onDelivered: (message) => {
      unwatch(message);
      const i = steers.indexOf(message);
      if (i !== -1) steers.splice(i, 1);
      if (interruptPending !== message) return;
      interruptPending = null;
      if (client) sendInterrupt(client);
    },
    onTurnClosed: (turnId) => {
      if (inFlight && inFlight.turnId) inFlight = null;
      if (escalation && escalation.turnId === turnId) clearEscalation();
      settleSteers();
      if (client) sync(client).catch((e) => optionsFailed(e));
      pump();
    },
    onRequestCancelled: (requestId) => pending.delete(requestId),
    onCompacted: () => { if (client) checkBrief(client); },
    // It copied the session's rules when it was made; a change since then has to reach it too.
    onChild: (session) => {
      const c = client;
      if (c) inTurn(() => (c === client ? childRules(c, session) : undefined)).catch((e) => optionsFailed(e));
    },
  });

  // --- Loading ---------------------------------------------------------------

  function load() {
    if (client) return Promise.resolve(client);
    if (loading) return loading;
    const attempt = retiredExit ? retiredExit.then(loadOnce) : loadOnce();
    loading = attempt;
    attempt.finally(() => { if (loading === attempt) loading = null; }).catch(() => {});
    return attempt;
  }

  /** End `c` now, and have the next load wait for its exit: two servers never run one session. */
  function retire(c, reason) {
    expectedEnds.add(c);
    c.retire(reason);
    const wait = new Promise((resolve) => {
      const timer = clock.setTimeout(() => { log(`opencode: the ${reason} server hasn't exited; loading anyway`); resolve(); }, RETIRED_EXIT_WAIT_MS);
      c.exited.then(() => { clock.clearTimeout(timer); resolve(); });
    });
    retiredExit = wait;
    wait.then(() => { if (retiredExit === wait) retiredExit = null; });
  }

  const at = { 'location[directory]': cwd };

  async function route(left) {
    if (!gateway || routing) return;
    const relay = await startRelay(relayOptions({ gateway, env, sessionId, crowVersion, log }));
    try {
      routing = { relay, models: await readModels({ url: relay.url, token: relay.token, timeoutMs: left() }) };
    } catch (e) {
      relay.close();
      throw e;
    }
    if (stopping) { closeRelay(); throw new Error('the runner is stopping'); }
  }

  function closeRelay() {
    if (routing) routing.relay.close();
    routing = null;
  }

  function config(plugin) {
    const out = { autoupdate: false, share: 'disabled', plugins: [plugin], ...(reviewIsolation ? REVIEW_CONFIG : {}) };
    if (isAbsolutePath(options.skillsPlugin)) out.skills = [`${options.skillsPlugin}/skills`];
    if (isRecord(options.mcpServers) && Object.keys(options.mcpServers).length) out.mcp = { servers: mcpConfig(options.mcpServers) };
    if (routing) {
      out.providers = { [GATEWAY_PROVIDER]: gatewayProvider({ url: routing.relay.url, token: routing.relay.token, name: gateway.name, models: routing.models }) };
      out.policies = [{ action: 'provider.use', resource: '*', effect: 'deny' }, { action: 'provider.use', resource: GATEWAY_PROVIDER, effect: 'allow' }];
    }
    return out;
  }

  async function loadOnce() {
    if (stopping) throw new Error('the runner is stopping');
    const started = clock.now();
    const left = () => Math.max(1, loadTimeoutMs - (clock.now() - started));
    let timer = null;
    const deadline = new Promise((_, reject) => {
      timer = clock.setTimeout(() => reject(new Error(`OpenCode didn't load the conversation in ${Math.round(loadTimeoutMs / 1000)} s`)), loadTimeoutMs);
    });
    deadline.catch(() => {});
    const step = (p) => Promise.race([p, deadline]);
    let c = null;
    try {
      const paths = opencodePaths(env);
      const plugin = ensureFiles(paths);
      const routed = route(left);
      // A relay that comes up after the deadline is closed with the bridge.
      routed.catch(() => {});
      await step(routed);
      const password = randomBytes(32).toString('base64url');
      const serverEnv = opencodeServerEnv({
        env: routing ? { ...env, ...relayProxyExemption(env) } : env, paths, password, config: config(plugin), review: reviewIsolation,
        // The runner's relay holds the key. OpenCode, and so its commands, get none of the names it comes under.
        drop: [GATEWAY_KEY_ENV, GATEWAY_SESSION_ENV, GATEWAY_VERSION_ENV, 'ANTHROPIC_CUSTOM_HEADERS'],
        hide: options.excludeEnv || [],
        plugin: { tools: [...REMOVED_TOOLS], ...(routing ? { provider: GATEWAY_PROVIDER, base_url: routing.relay.url } : {}) },
      });
      const version = await step(readVersion({ binary: options.binary, env: serverEnv, cwd }));
      const problem = versionProblem(version);
      if (problem) throw new Error(problem);
      if (stopping) throw new Error('the runner is stopping');
      c = spawnServer({
        binary: options.binary, cwd, env: serverEnv, password, clock, log,
        onEvent: (event) => { if (c && c === client) onEvent(event); },
      });
      loadingClient = c;
      await step(c.ready);
      harnessVersion = c.version || version;
      await step(pluginActive(c, plugin));
      if (reviewIsolation) await step(cloneKeptOut(c, left));
      const id = await step(loadSession(c, left));
      if (reviewIsolation) await step(instructionsKeptOut(c, id, left));
      clock.clearTimeout(timer);
      if (loadingClient === c) loadingClient = null;
      if (expectedEnds.has(c)) throw new Error('OpenCode was stopped while it loaded the conversation');
      if (c.terminationError) throw c.terminationError;
      client = c;
      conversation = id;
      log(`opencode ${harnessVersion} loaded ${id} (${mode}, ${currentModel() || 'default model'}${gateway ? ', through the gateway' : ''})`);
      translator.sessionStarted({ conversationId: id, model: currentModel(), permissionMode: mode, cwd, harnessVersion });
      c.onTerminated((error) => terminated(c, error));
      readServers(c);
      sayHosted(c);
      return c;
    } catch (e) {
      clock.clearTimeout(timer);
      if (loadingClient === c) loadingClient = null;
      if (c && !expectedEnds.has(c)) retire(c, 'failed');
      throw new Error(why(e));
    }
  }

  /**
   * Wait for the plugin. OpenCode loads a folder in the background, and runs
   * without a plugin it couldn't load; Crow doesn't: without it a command
   * could read the server's own settings.
   */
  async function pluginActive(c, folder) {
    for (;;) {
      const answer = await c.request('GET', '/api/plugin', { query: at });
      const mine = (isRecord(answer) && Array.isArray(answer.data) ? answer.data : []).find((p) => isRecord(p)
        // One that failed may have no id.
        && (p.id === CROW_PLUGIN_ID || (isRecord(p.source) && realOr(str(p.source.path)) === realOr(folder))));
      const state = mine && isRecord(mine.state) ? mine.state : {};
      if (state.status === 'active') return;
      if (state.status === 'failed') throw new Error(`OpenCode couldn't load Crow's plugin: ${oneLine(str(state.error) || JSON.stringify(state), 300)}`);
      await new Promise((resolve) => { clock.setTimeout(resolve, PLUGIN_POLL_MS); });
      if (c.terminationError) throw c.terminationError;
    }
  }

  function reviewRefused(what) { return new Error(`Crow won't run this review: ${what}`); }

  /** The path, when it is in the clone: as it is written, or where its links lead. */
  function inClone(path) {
    const roots = [cwd, realOr(cwd)];
    return [path, realOr(path)].some((p) => roots.some((root) => p === root || p.startsWith(`${root.replace(/\/+$/, '')}/`)));
  }

  /**
   * A review's check, at every load: nothing OpenCode loaded is from the
   * clone. Config entries stand for the agents, commands and MCP servers in
   * them, which name no file of their own; plugins and skills name theirs. An
   * answer that can't show it fails too. Of the config only paths and three
   * settings are read, and none is logged: it can hold a user's API key.
   */
  async function cloneKeptOut(c, left) {
    const list = async (path, what) => {
      const answer = await c.request('GET', path, { query: at, timeoutMs: left() })
        .catch((e) => { throw reviewRefused(`OpenCode didn't say which ${what} it loaded (${why(e)}), so Crow can't tell that the pull request's own stay out.`); });
      const all = Array.isArray(answer) ? answer : isRecord(answer) ? answer.data : null;
      if (!Array.isArray(all) || !all.every(isRecord)) throw reviewRefused(`Crow can't read which ${what} OpenCode loaded, so it can't tell that the pull request's own stay out.`);
      return all;
    };
    const [entries, plugins, skills] = await Promise.all([list('/api/config', 'config'), list('/api/plugin', 'plugins'), list('/api/skill', 'skills')]);
    const found = [
      ...entries.map((e) => ['config', str(e.path)]),
      ...plugins.map((p) => ['plugin', isRecord(p.source) ? str(p.source.path) : '']),
      ...skills.map((s) => ['skill', str(s.path)]),
    ].filter(([, path]) => isAbsolutePath(path) && inClone(path));
    if (found.length) {
      throw reviewRefused(`OpenCode loaded ${found.slice(0, 5).map(([kind, path]) => `a ${kind} (${path})`).join(', ')} from the pull request's own files. `
        + 'If your own OpenCode config names a relative path, make it absolute: OpenCode looks for it in the folder it runs in.');
    }
    // What a later entry says wins. Only a company's managed settings come after Crow's.
    const documents = entries.map((e) => e.info).filter(isRecord);
    const last = (read) => documents.map(read).filter((v) => v !== undefined).at(-1);
    const compaction = (d) => (isRecord(d.compaction) ? d.compaction : {});
    if (last((d) => (isRecord(compaction(d).keep) ? compaction(d).keep.tokens : undefined)) !== 0
      || last((d) => compaction(d).background) !== false || last((d) => d.formatter) !== false) {
      throw reviewRefused('OpenCode doesn\'t run with the settings Crow gives a review (compaction and formatter): managed settings on this computer may replace them.');
    }
  }

  /** The other half, which OpenCode tells of a session only: the instruction files its prompt has. */
  async function instructionsKeptOut(c, session, left) {
    const answer = await c.request('GET', `/api/experimental/session/${session}/context/raw`, { timeoutMs: left() })
      .catch((e) => { throw reviewRefused(`OpenCode didn't say which instruction files it loaded (${why(e)}), so Crow can't tell that the pull request's own stay out.`); });
    const parts = isRecord(answer) && isRecord(answer.data) && Array.isArray(answer.data.parts) ? answer.data.parts.filter((p) => isRecord(p) && isRecord(p.ref)) : [];
    // The brief is one, so an answer without it isn't the whole prompt.
    const named = parts.filter((p) => p.ref.kind === 'instruction').map((p) => str(p.ref.name));
    if (!named.includes(BRIEF_ENTRY)) throw reviewRefused('Crow can\'t read which instruction files OpenCode loaded, so it can\'t tell that the pull request\'s own stay out.');
    const found = named.filter((path) => isAbsolutePath(path) && inClone(path));
    if (found.length) throw reviewRefused(`OpenCode loaded instructions from the pull request's own files: ${found.slice(0, 5).join(', ')}.`);
  }

  /** Make the session, or take up the one named: its rules, agent and model, an empty inbox, and the brief. */
  async function loadSession(c, left) {
    const get = async (path) => {
      const answer = await c.request('GET', path, { query: at, timeoutMs: left() });
      return isRecord(answer) ? answer.data : null;
    };
    const [agents, models, chosen] = await Promise.all([get('/api/agent'), get('/api/model'), get('/api/model/default')]);
    const primary = (Array.isArray(agents) ? agents : []).filter((a) => isRecord(a) && a.hidden !== true && a.mode !== 'subagent');
    hasPlanAgent = primary.some((a) => a.id === 'plan');
    defaultAgent = primary.length ? primary[0].id : null;
    readWindows(models);
    defaultModel = isRecord(chosen) && str(chosen.id) ? { providerID: chosen.providerID, id: chosen.id } : null;
    if (gateway && defaultModel && defaultModel.providerID !== GATEWAY_PROVIDER) defaultModel = null;
    if (gateway && !model && !defaultModel) throw new Error('OpenCode found no model of the gateway\'s to run on');

    let session;
    if (conversation) {
      try {
        session = (await c.request('GET', `/api/session/${conversation}`, { timeoutMs: left() })).data;
      } catch (e) {
        if (e.status !== 404 && e.status !== 400) throw e;
        // Never a new one in its place: the conversation is the session's.
        throw new Error(`OpenCode couldn't resume conversation ${conversation}: it isn't in Crow's OpenCode database`);
      }
      const dir = isRecord(session) && isRecord(session.location) ? str(session.location.directory) : '';
      if (!dir || realOr(dir) !== realOr(cwd)) throw new Error(`OpenCode couldn't resume conversation ${conversation}: it belongs to ${dir || 'another folder'}, not ${cwd}`);
      // What a cut turn left waiting never runs unasked.
      const inbox = (await c.request('GET', `/api/session/${session.id}/inbox`, { timeoutMs: left() })).data;
      for (const item of Array.isArray(inbox) ? inbox : []) await takeBack(c, session.id, item.id);
      applied = { mode: null, rules: null, agent: str(session.agent) || defaultAgent, model: refKey(session.model) };
      await apply(c, session.id);
    } else {
      const wanted = target();
      // Not a hosted one nobody chose: `apply` gives it before the first message, once Crow knows that somebody did.
      if (!wanted.chosen && wanted.model && wanted.model.providerID === HOSTED_PROVIDER) wanted.model = null;
      session = (await c.request('POST', '/api/session', {
        timeoutMs: left(),
        body: { location: { directory: cwd }, permissions: wanted.rules, ...(wanted.agent ? { agent: wanted.agent } : {}), ...(wanted.model ? { model: wanted.model } : {}) },
      })).data;
      if (!isRecord(session) || !str(session.id)) throw new Error('OpenCode made a session without an id');
      applied = { mode: wanted.mode, rules: JSON.stringify(wanted.rules), agent: wanted.agent || defaultAgent, model: refKey(wanted.model) };
    }
    await putBrief(c, session.id);
    return session.id;
  }

  function readWindows(models) {
    for (const m of Array.isArray(models) ? models : []) {
      if (isRecord(m) && isRecord(m.limit) && Number.isInteger(m.limit.context)) windows.set(`${m.providerID}/${m.id}`, m.limit.context);
    }
  }

  function readServers(c) {
    c.request('GET', '/api/mcp', { query: at }).then((answer) => {
      if (c === client && isRecord(answer) && Array.isArray(answer.data)) { translator.mcpServers(answer.data); sharedNames(answer.data); }
    }, (e) => log(`opencode: GET /api/mcp: ${why(e)}`));
  }

  /**
   * Why nothing is sent on the model the session has, or null when it may be.
   *
   * With no sign-in, OpenCode runs on a free model it hosts itself, also when
   * the user's config names another provider's, and says nothing. The prompts
   * and the code would then go to a provider nobody here chose. It may be one
   * somebody did choose: in Crow, in their OpenCode config, or by signing in
   * to OpenCode's own provider. An answer that can't show it refuses too.
   *
   * Being signed out isn't the reason: another provider's default runs, also
   * one whose key is in the user's config.
   */
  async function hostedRefusal(c, chosen = !!model) {
    if (gateway || chosen) return null;
    // With no default named, a resumed session stays on what it had.
    const on = defaultModel || (applied.model ? { providerID: JSON.parse(applied.model)[0], id: JSON.parse(applied.model)[1] } : null);
    if ((on && on.providerID !== HOSTED_PROVIDER) || hostedChosenOn === c) return null;
    const ask = async (path) => {
      const answer = await c.request('GET', path, { query: at, timeoutMs: HOSTED_CHECK_TIMEOUT_MS });
      const all = Array.isArray(answer) ? answer : isRecord(answer) ? answer.data : null;
      if (!Array.isArray(all)) throw new Error(`OpenCode answered ${path} in a shape Crow doesn't know`);
      return all.filter(isRecord);
    };
    const [integrations, entries] = await Promise.allSettled([ask('/api/integration'), ask('/api/config')]);
    const account = integrations.status === 'fulfilled' ? integrations.value.filter((i) => i.id === HOSTED_PROVIDER) : [];
    if (account.some((i) => usableConnections(i).length)
      || (entries.status === 'fulfilled' && configChoseHosted(entries.value, on))) {
      hostedChosenOn = c;
      saidHosted = false;
      return null;
    }
    const failed = [integrations, entries].find((r) => r.status === 'rejected');
    const name = on ? `${on.providerID}/${on.id}` : null;
    // None of these is usable, or it would have counted: each must be renewed.
    const stale = account.flatMap((i) => (Array.isArray(i.connections) ? i.connections : [])).filter(isRecord);
    const variable = stale.filter((s) => s.type === 'env').map((s) => oneLine(str(s.name), 80)).find(Boolean);
    const lead = !on ? 'OpenCode named no model this session would run on, so Crow can\'t tell where your prompts and code would go, and sends nothing.'
      : failed ? `OpenCode would run this session on ${name}, a model it hosts, and Crow couldn't tell whether anybody chose that (${why(failed.reason)}). `
        + 'Your prompts and code would go there, so Crow sends nothing. Sending your message again asks OpenCode again.'
        : `No model was chosen for this session, so OpenCode would run it on ${name}, a model it hosts. Your prompts and code would go there, so Crow sends nothing.${
          stale.length ? ` OpenCode has ${variable ? `a key for its own provider (${variable})` : 'a sign-in to its own provider'}, but says it must be renewed, so it doesn't count as your choice.` : ''}`;
    return new HostedModelRefusal(`${lead} To go on, sign in to a provider in Crow's OpenCode: run \`${signInCommand({ binary: options.binary, paths: opencodePaths(env), env })}\` `
      + 'in a terminal on the machine running crowd (Settings → Integrations → OpenCode shows it too). '
      + `Or choose a model: \`crow set-agent-options --session ${sessionId} --model provider/model\`. Then send your message again: the agent didn't get it.`);
  }

  /** Say so as soon as the conversation is loaded, before anything is typed. Once: each refused message says it again. */
  function sayHosted(c) {
    hostedRefusal(c).then((refusal) => {
      if (!refusal || c !== client || saidHosted) return;
      saidHosted = true;
      translator.notice('error', HOSTED_FAILURE.code, refusal.message, currentModel() ? { data: { model: currentModel() } } : {});
    }, (e) => log(`opencode: the hosted model: ${why(e)}`));
  }

  /** A server's tool with the name of one of OpenCode's own gets that one's rule: say so once, for each server that could have one. */
  function sharedNames(servers) {
    for (const name of servers.map((m) => str(isRecord(m) && m.name)).filter(Boolean)) {
      const prefix = `${name.replace(/[^a-zA-Z0-9_-]/g, '_')}_`;
      const tools = OWN_TOOLS.filter((t) => t.startsWith(prefix)).map((t) => t.slice(prefix.length));
      if (!tools.length || saidShared.has(name)) continue;
      saidShared.add(name);
      translator.notice('warning', 'mcp_server_name', `The MCP server ${name} has a name OpenCode uses for tools of its own. If it has a tool called ${tools.join(', ')}, `
        + 'Crow can\'t tell the two apart and treats it as OpenCode\'s, most of which are off here. Rename the server to use it; its other tools work as usual.', { data: { server: name } });
    }
  }

  function terminated(c, error) {
    if (c === client) client = null;
    if (expectedEnds.has(c) || stopping || fatal) return;
    fatal = true;
    clearEscalation();
    interruptPending = null;
    const reason = why(error || 'OpenCode exited');
    log(`opencode ended: ${reason}`);
    const sending = inFlight;
    inFlight = null;
    if (sending && !sending.turnId) startFailed(sending, reason);
    translator.serverGone();
    for (const m of [...steers.splice(0), ...queue.splice(0)]) { unwatch(m); translator.messageCancelled(m); }
    translator.notice('error', 'opencode_exited', `OpenCode stopped unexpectedly: ${reason}`, { turnId: null });
    closeRelay();
    onFatal(reason);
  }

  // --- What the session runs with ----------------------------------------------

  function refKey(ref) { return isRecord(ref) && str(ref.id) ? JSON.stringify([ref.providerID, ref.id, ref.variant && ref.variant !== 'default' ? ref.variant : null]) : null; }

  /** The rules, agent and model the operator's choices come to. */
  function target() {
    const agent = mode === 'plan' && hasPlanAgent ? 'plan' : defaultAgent;
    const ref = model ? modelRef(model, { gateway: !!gateway, effort }) : defaultModel ? { ...defaultModel, ...(effort ? { variant: effort } : {}) } : null;
    return { mode, rules: opencodeRules({ mode, accepted, writableRoots, gateway: !!gateway }), agent, model: ref, chosen: !!model };
  }

  async function patchRules(c, session, rules) {
    await c.request('PATCH', `/api/session/${session}`, { body: { permissions: rules } });
  }

  /** A subagent's rules. One that is gone needs none. */
  async function patchChild(c, child, rules) {
    await patchRules(c, child, rules).catch((e) => { if (e.status !== 404) throw e; });
  }

  /** The session's rules, and then those of the subagents there are by then: each of them, also when one fails. */
  async function patchAll(c, session, rules) {
    applied.rules = null;
    await patchRules(c, session, rules);
    let failed = null;
    for (const child of translator.childSessions) await patchChild(c, child, rules).catch((e) => { failed = failed || e; });
    if (failed) throw failed;
    applied.rules = JSON.stringify(rules);
  }

  /** The rules for a subagent now known. Without them, or after a change that failed, the next `apply` sends everyone's. */
  async function childRules(c, child) {
    const { rules } = applied;
    if (!rules) return;
    applied.rules = null;
    await patchChild(c, child, JSON.parse(rules));
    applied.rules = rules;
  }

  /** Give OpenCode what changed. The rules first: a failure leaves the older, not the newer, model and agent. */
  async function apply(c, session) {
    const wanted = target();
    // First: a grant after a change that failed goes with the mode the operator chose, not the one before it.
    applied.mode = wanted.mode;
    if (applied.rules !== JSON.stringify(wanted.rules)) await patchAll(c, session, wanted.rules);
    if (wanted.agent && applied.agent !== wanted.agent) {
      applied.agent = null;
      await c.request('POST', `/api/session/${session}/agent`, { body: { agent: wanted.agent } });
      applied.agent = wanted.agent;
    }
    const key = refKey(wanted.model);
    // A hosted model nobody chose isn't given to OpenCode at all: a turn it starts itself would run there.
    if (key && applied.model !== key && !(await hostedRefusal(c, wanted.chosen))) {
      applied.model = null;
      await c.request('POST', `/api/session/${session}/model`, { body: { model: wanted.model } });
      applied.model = key;
    }
  }

  /**
   * One change to the session's rules, agent and model at a time. OpenCode
   * replaces a session's rules whole, so each change starts from what the one
   * before it left; two at once would each drop what the other added.
   */
  function inTurn(change) {
    const next = syncing.catch(() => {}).then(change);
    syncing = next;
    next.catch(() => {});
    return next;
  }

  function sync(c) { return inTurn(() => (c === client ? apply(c, conversation) : undefined)); }

  /** `sync`, and again while something was queued behind it: a subagent that became known meanwhile may have missed its rules. */
  async function syncAll(c) {
    let mine;
    do { mine = sync(c); await mine; } while (mine !== syncing && c === client);
  }

  /**
   * The mode, model and agent the operator chose are OpenCode's, and the model
   * is one Crow sends to; else a HostedModelRefusal. Nothing may be awaited
   * between this and the send: a choice made since could change either.
   */
  async function readyToSend(c) {
    for (;;) {
      const refusal = await hostedRefusal(c);
      // Stopped while it was asked: that is no answer, and what waits runs on the next server.
      if (c !== client) throw new Error('OpenCode was stopped before the turn started');
      if (refusal) throw refusal;
      await syncAll(c);
      // Another model was chosen, or taken back, meanwhile: ask again.
      const key = refKey(target().model);
      if (c !== client || !key || applied.model === key) return;
    }
  }

  function optionsFailed(e) {
    if (stopping || fatal || (e && (e.kind === 'retired' || e.kind === 'closed' || e.kind === 'exited'))) return;
    translator.notice('warning', 'options_failed', `OpenCode didn't take the session's new settings: ${why(e)}. Crow tries again before the next turn.`);
  }

  function currentModel() {
    if (model) { const ref = modelRef(model, { gateway: !!gateway }); return `${ref.providerID}/${ref.id}`; }
    return defaultModel ? `${defaultModel.providerID}/${defaultModel.id}` : null;
  }

  // --- The brief -----------------------------------------------------------------

  function putBrief(c, session) {
    return c.request('PUT', `/api/experimental/session/${session}/instructions/entries/${BRIEF_ENTRY}`, { body: { value: OPENCODE_BRIEF } });
  }

  /** After a compaction: the brief is still the session's, or it is sent again. */
  async function checkBrief(c) {
    try {
      const answer = await c.request('GET', `/api/experimental/session/${conversation}/instructions/entries`);
      const entries = isRecord(answer) && Array.isArray(answer.data) ? answer.data : [];
      if (entries.some((e) => isRecord(e) && e.key === BRIEF_ENTRY && e.value === OPENCODE_BRIEF)) return;
      log('opencode: the brief was lost in a compaction; sending it again');
      await putBrief(c, conversation);
    } catch (e) {
      if (c !== client) return;
      translator.notice('warning', 'brief_failed', `Crow couldn't check that OpenCode still has its instructions after the compaction: ${why(e)}`);
    }
  }

  // --- Events and requests ----------------------------------------------------------

  function onEvent(event) {
    const d = isRecord(event.data) ? event.data : {};
    switch (event.type) {
      case 'permission.asked':
        opened(describePermission(d, isRecord(d.source) ? translator.callOf(str(d.sessionID), str(d.source.messageID), str(d.source.id)) : null));
        return;
      case 'form.created': if (isRecord(d.form)) opened(describeForm(d.form)); return;
      case 'permission.replied': settled('permission', str(d.requestID), d.reply === 'reject'); return;
      case 'form.replied': case 'form.cancelled': settled('form', str(d.id)); return;
      case 'mcp.status.changed': if (client) readServers(client); return;
      default: translator.event(event);
    }
  }

  function opened(desc) {
    const { request_id: requestId } = translator.requestOpened(desc);
    pending.set(requestId, { desc, answering: null, sent: false });
  }

  /** OpenCode settled one: with the answer Crow is sending it, or on its own (another was declined, its turn ended). */
  function settled(type, nativeId, rejected = null) {
    for (const [requestId, entry] of pending) {
      if (entry.desc.native.type !== type || entry.desc.native.id !== nativeId) continue;
      const { answering } = entry;
      // Crow's own answer, only if it went out and is the one OpenCode took.
      if (answering && entry.sent && (rejected === null || rejected === (answering.reply.decision === 'reject'))) resolved(requestId, answering);
      else translator.cancelRequest(requestId);
      return;
    }
  }

  /** What the operator accepted for the session, once OpenCode has the answer: one it didn't take may be declined next. */
  function grant(out) {
    for (const rule of out.rules || []) if (!accepted.some((r) => r.action === rule.action && r.resource === rule.resource)) accepted.push(rule);
  }

  function resolved(requestId, out) {
    if (!pending.delete(requestId)) return;
    grant(out);
    const main = translator.requestIsMain(requestId);
    translator.requestResolved(requestId, { status: 'resolved', decision: out.decision, feedback: out.feedback, answers: out.answers });
    if (!main || !out.ends) return;
    if (out.interrupt) { onInterrupt(); return; }
    // OpenCode's own answer to it ends the turn, as a Stop does.
    translator.interruptRequested();
    escalate(translator.openTurnId);
  }

  function onRespond(cmd) {
    const requestId = cmd.request_id;
    const entry = pending.get(requestId);
    if (!entry) return `no pending request ${requestId}`;
    if (entry.answering) return 'this request is already being answered';
    const { desc } = entry;
    let decision = normalizeOpencodeDecision(cmd.decision);
    if (!decision) return `decision must be one of ${OPENCODE_DECISIONS.join(', ')} (got ${JSON.stringify(cmd.decision)})`;
    // No rule outlives the session: always is for the session.
    if (decision === 'accept_always') decision = 'accept_for_session';
    if (desc.offered && !desc.offered.includes(decision) && !(decision === 'accept' && desc.questions)) return `${decision} is not offered for this request`;
    const given = typeof cmd.feedback === 'string' && cmd.feedback.trim() ? cmd.feedback.trim() : undefined;
    if (given && decision === 'decline' && !desc.supportsFeedback) return 'the MCP server takes no reason with this decline: decline it, then send your message';
    const out = desc.answer(decision, { feedback: decision === 'decline' ? given : undefined, answers: cmd.answers });
    if (out.error) return out.error;
    if (out.cancel && encodeURIComponent(str(out.cancel.message)).length > MAX_FORM_FEEDBACK_URL_CHARS) {
      return 'this message is too long to send with a decline of a question: decline it, then send your message';
    }
    entry.answering = out;
    const c = client;
    sendAnswer(c, requestId, entry, out).then(() => resolved(requestId, out), (e) => {
      if (pending.get(requestId) !== entry) return;
      if (e.status === 404 || e.status === 409) { translator.cancelRequest(requestId); return; }
      // Still waiting in OpenCode: the operator can answer again.
      entry.answering = null;
      entry.sent = false;
      if (c !== client) return;
      translator.notice('error', 'respond_failed', `OpenCode didn't take the answer to ${requestShown(desc)}: ${why(e)}. Answer it again.`);
    });
    return null;
  }

  async function sendAnswer(c, requestId, entry, out) {
    const { type, id, session } = entry.desc.native;
    if (!out.rules) entry.sent = true;
    if (type === 'form') {
      if (out.cancel) await c.request('DELETE', `/api/session/${session}/form/${id}`, { query: out.cancel });
      else await c.request('POST', `/api/session/${session}/form/${id}/reply`, { body: { answer: out.answer } });
      return;
    }
    const reply = () => c.request('POST', `/api/session/${session}/permission/${id}/reply`, { body: out.reply });
    if (!out.rules) { await reply(); return; }
    await inTurn(async () => {
      // It ended while this waited its turn.
      if (pending.get(requestId) !== entry) return;
      try {
        await runningRules(c, [...accepted, ...out.rules]);
        entry.sent = true;
        await reply();
        // Before the next change, which starts from what is accepted.
        grant(out);
      } catch (e) {
        // It may have the new rules and not the answer. Take them back now, or before the next turn.
        if (c === client) await runningRules(c, accepted).catch((e2) => log(`opencode: taking a rule back: ${why(e2)}`));
        throw e;
      }
    });
  }

  /** Give the session and its subagents rules with these grants, in the mode the running turn has: one chosen since waits for its end. */
  async function runningRules(c, grants) {
    const rules = opencodeRules({ mode: applied.mode || mode, accepted: grants, writableRoots, gateway: !!gateway });
    await patchAll(c, conversation, rules);
  }

  // --- Messages -----------------------------------------------------------------

  function busyNow() { return !!(inFlight || translator.openTurnId || loading || settling); }

  function startFailed(message, reason, failure = {}) {
    unwatch(message);
    if (interruptPending === message) interruptPending = null;
    if (message.settled || message.turnId) return;
    message.settled = true;
    translator.turnStartFailed(message, reason, failure);
  }

  /** Send `message` to OpenCode's inbox. Its delivery (the translator) opens the turn, or joins the open one. */
  async function send(c, message) {
    message.attempts = (message.attempts || 0) + 1;
    // Named by its command, so OpenCode runs a message sent twice once; a taken-back one needs a new name.
    message.nativeId = `msg_crow${message.commandId.replace(/-/g, '').toLowerCase()}${message.attempts > 1 ? `r${message.attempts}` : ''}`;
    translator.expectDelivery(message.nativeId, message);
    try {
      await c.request('POST', `/api/session/${conversation}/prompt`, {
        body: { id: message.nativeId, text: message.prompt.text, ...(message.prompt.files.length ? { files: message.prompt.files } : {}), delivery: 'steer' },
      });
    } catch (e) {
      if (message.turnId || await mayHave(c, message, e)) { watch(c, message); return; }
      translator.dropDelivery(message.nativeId);
      throw e;
    }
    watch(c, message);
  }

  /**
   * Whether OpenCode may have a message whose answer never came. One it still
   * holds is taken back, so it doesn't; one it read is on its way. If it can't
   * be asked, it may: sending it again could run it twice, so it waits, and
   * `watch` finds out what became of it.
   */
  async function mayHave(c, message, e) {
    if (c !== client || !['timeout', 'connection'].includes(e.kind)) return false;
    try {
      if (await takeBack(c, conversation, message.nativeId)) return false;
    } catch (e2) {
      log(`opencode: a message whose sending failed (${why(e)}) can't be taken back: ${why(e2)}`);
      return c === client;
    }
    await new Promise((resolve) => { clock.setTimeout(resolve, DELIVERY_GRACE_MS); });
    return !!message.turnId;
  }

  function unwatch(message) {
    if (message.watch) clock.clearTimeout(message.watch);
    message.watch = null;
  }

  /** A message OpenCode took and neither delivers nor holds never runs: say so, rather than wait for good. */
  function watch(c, message) {
    unwatch(message);
    if (message.turnId || message.settled) return;
    message.watch = clock.setTimeout(async () => {
      message.watch = null;
      if (c !== client || message.turnId || message.settled || steers.includes(message)) return;
      try {
        const inbox = (await c.request('GET', `/api/session/${conversation}/inbox`)).data;
        if (c !== client || message.turnId || message.settled) return;
        if (Array.isArray(inbox) && !inbox.some((i) => i.id === message.nativeId)) {
          translator.dropDelivery(message.nativeId);
          startFailed(message, 'OpenCode took the message but didn\'t run it. Send it again.');
          if (inFlight === message) inFlight = null;
          pump();
          return;
        }
      } catch (e) { log(`opencode: the inbox: ${why(e)}`); }
      watch(c, message);
    }, DELIVERY_CHECK_MS);
  }

  /** Take an inbox item back before OpenCode reads it. False when it is no longer there. */
  async function takeBack(c, session, nativeId) {
    try {
      await c.request('DELETE', `/api/session/${session}/inbox/${nativeId}`);
      return true;
    } catch (e) {
      if (e.status === 404 || e.status === 409) return false;
      throw e;
    }
  }

  async function run(message) {
    inFlight = message;
    let c;
    try {
      c = await load();
      // The mode, model and agent the operator chose come first: a turn never starts with older rules, a subagent's included.
      if (!message.settled && !stopping) await readyToSend(c);
      if (message.settled || stopping) return;
      if (interruptPending === message) {
        // Interrupted before OpenCode had it: it never runs.
        interruptPending = null;
        message.settled = true;
        translator.messageCancelled(message);
        if (inFlight === message) inFlight = null;
        pump();
        return;
      }
      if (c !== client) throw new Error('OpenCode was stopped before the turn started');
      await send(c, message);
    } catch (e) {
      if (e instanceof HostedModelRefusal) { refuse(c, message, e); return; }
      startFailed(message, why(e));
      if (inFlight === message && !message.turnId) inFlight = null;
      pump();
    }
  }

  /**
   * Refuse `message`, and those waiting behind it: each is a failed turn that
   * keeps its text and says why. The server ends, so the next message asks a
   * new one, which has a sign-in made since. One with work in the background
   * stays, because that work would end with it, and is asked again.
   */
  function refuse(c, message, refusal) {
    const refused = [message, ...queue.splice(0)];
    if (inFlight === message) inFlight = null;
    if (c === client && !translator.openTurnId && !translator.liveTasks.length) {
      client = null;
      retire(c, 'refused');
      translator.serverGone();
      pending.clear();
    }
    log(`opencode: ${refused.length} message(s) not sent: ${currentModel() || 'the default model'} is one OpenCode hosts, and nobody chose it`);
    saidHosted = true;
    for (const m of refused) startFailed(m, refusal.message, HOSTED_FAILURE);
    pump();
  }

  function pump() {
    if (stopping || fatal || busyNow() || !queue.length) return;
    run(queue.shift());
  }

  function enqueue(messages) {
    queue.push(...messages);
    queue.sort((a, b) => a.seq - b.seq);
  }

  function onMessage(cmd) {
    const id = cmd.command_id;
    if (typeof id !== 'string' || !UUID_RE.test(id)) return 'command_id must be a UUID';
    if (seen.has(id)) return null;
    const delivery = cmd.mode === undefined ? 'start' : cmd.mode;
    if (!['start', 'steer', 'queue'].includes(delivery)) return 'mode must be start, steer or queue';
    let content = cmd.content !== undefined ? cmd.content : cmd.text;
    let attached = null;
    if (cmd.attachments !== undefined && cmd.attachments !== null) {
      const asText = typeof content === 'string' ? content : Array.isArray(content) ? null : content === undefined ? '' : content;
      attached = attachmentContent(asText === null ? '' : asText, cmd.attachments, { ...(files || {}), agent: 'OpenCode' });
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
    seen.add(id);
    if (seen.size > 4096) seen.delete(seen.values().next().value);
    // A steer goes into the running turn; with none to steer it waits, as a queued message does.
    const steer = delivery === 'steer' && !!client && !!translator.openTurnId && !translator.interruptRequestedNow;
    const wait = steer || busyNow() || queue.length > 0;
    const message = translator.userMessage({ commandId: id, text: parsed.text, images: parsed.images, delivery: steer ? 'steer' : wait ? 'queue' : 'start', wait });
    let n = 0;
    message.prompt = {
      text: parsed.text,
      files: parsed.blocks.filter((b) => b.type === 'image').map((b) => {
        const image = parsed.images[n];
        n += 1;
        return { uri: `data:${b.source.media_type};base64,${b.source.data}`, name: (image && image.name) || `image-${n}.${b.source.media_type.split('/')[1]}` };
      }),
    };
    sentSeq += 1;
    message.seq = sentSeq;
    if (steer) steerTurn(message);
    else if (wait) queue.push(message);
    else run(message);
    for (const note of attached ? attached.notes : []) {
      translator.notice(note.reason === 'not_image' ? 'info' : 'warning', 'attachment_as_path', note.text, { data: { path: note.path, reason: note.reason } });
    }
    return null;
  }

  function steerTurn(message) {
    const c = client;
    steers.push(message);
    message.sending = send(c, message).then(() => true, (e) => {
      const i = steers.indexOf(message);
      // Taken after all, or the turn ended first and settleSteers has it.
      if (i === -1 || message.turnId) return false;
      steers.splice(i, 1);
      log(`opencode: a steer failed (${why(e)}); the message runs as the next turn`);
      if (stopping || fatal) { translator.messageCancelled(message); return false; }
      translator.requeued(message);
      enqueue([message]);
      pump();
      return false;
    });
  }

  /**
   * The turn ended with steers it never read. Each is taken back out of
   * OpenCode's inbox and runs as the next turn. One OpenCode already took runs
   * there: its delivery opens its turn.
   */
  function settleSteers() {
    const c = client;
    for (const message of steers.splice(0)) {
      if (message.turnId) continue;
      translator.requeued(message);
      if (!c) { enqueue([message]); continue; }
      settling += 1;
      Promise.resolve(message.sending)
        // One that never got there is taken back already.
        .then((sent) => (message.turnId ? false : takeBack(c, conversation, message.nativeId).then((back) => back || !sent)))
        .catch((e) => { log(`opencode: taking a steer back: ${why(e)}`); return c !== client; })
        .then((back) => {
          settling -= 1;
          if (message.turnId) return;
          unwatch(message);
          if (back) {
            translator.dropDelivery(message.nativeId);
            if (stopping || fatal) translator.messageCancelled(message);
            else enqueue([message]);
          } else if (stopping || fatal) translator.messageCancelled(message);
          else { inFlight = inFlight || message; watch(c, message); }
        })
        .finally(() => pump());
    }
  }

  // --- Interrupt -------------------------------------------------------------------

  function onInterrupt() {
    if (translator.openTurnId && client) sendInterrupt(client);
    // On its way: interrupted once it has a turn, or never sent.
    else if (inFlight && !inFlight.turnId && !inFlight.settled) interruptPending = inFlight;
    return null;
  }

  /** Stop the open turn. What runs in the background goes on: `stop_task` stops that. */
  function sendInterrupt(c) {
    const turnId = translator.openTurnId;
    translator.interruptRequested();
    c.request('POST', `/api/session/${conversation}/interrupt`).catch((e) => {
      if (c !== client || translator.openTurnId !== turnId) return;
      translator.notice('warning', 'interrupt_failed', `Interrupt failed: ${why(e)}`);
    });
    escalate(turnId);
  }

  function escalate(turnId) {
    if (!turnId || (escalation && escalation.turnId === turnId)) return;
    clearEscalation();
    const mine = { turnId, timer: null };
    mine.timer = clock.setTimeout(() => {
      if (escalation !== mine) return;
      escalation = null;
      if (translator.openTurnId !== turnId) return;
      translator.notice('warning', 'interrupt_unresponsive',
        `OpenCode did not stop within ${Math.round(interruptTimeoutMs / 1000)} s of the interrupt. Force stop ends its process.`, { turnId });
    }, interruptTimeoutMs);
    escalation = mine;
  }

  function clearEscalation() {
    if (!escalation) return;
    clock.clearTimeout(escalation.timer);
    escalation = null;
  }

  // --- Commands ----------------------------------------------------------------------

  function handle(cmd) {
    if (!cmd || typeof cmd !== 'object') return 'command must be an object';
    if (stopping) return 'the runner is stopping';
    if (fatal) return 'OpenCode stopped unexpectedly';
    switch (cmd.op) {
      case 'message': return onMessage(cmd);
      case 'interrupt': return onInterrupt();
      case 'respond': return onRespond(cmd);
      default: return `unknown op ${cmd.op}`;
    }
  }

  /** What was being sent when the server was ended on purpose, and the steers it hadn't read, which wait again. */
  function dropClient() {
    const sending = inFlight;
    clearEscalation();
    interruptPending = null;
    client = null;
    inFlight = null;
    for (const m of [sending, ...steers]) if (m) unwatch(m);
    return sending && !sending.turnId && !sending.settled ? sending : null;
  }

  /**
   * Kill the server's process group now. The open turn ends interrupted and
   * what OpenCode asked is cancelled; waiting messages stay, and run on the
   * next server, which resumes the session.
   */
  function forceStop() {
    const c = client || loadingClient;
    const sending = dropClient();
    if (c) retire(c, 'force stopped');
    translator.interruptRequested();
    if (sending) startFailed(sending, 'OpenCode was force stopped before the turn started');
    translator.serverGone();
    pending.clear();
    if (steers.length) settleSteers();
    if (loading) loading.then(pump, pump);
    else pump();
    return !!c;
  }

  /** Change the mode, model or effort: now when no turn runs, else once it ends. Null puts a model or effort back to OpenCode's default. */
  function setOptions(change) {
    if (typeof change.run_without_asking === 'boolean') runWithoutAsking = change.run_without_asking && !reviewIsolation;
    mode = opencodeMode(change.permission_mode || mode, runWithoutAsking);
    if ('model' in change) {
      // With no default to name, OpenCode would stay on the old model and Crow would say it hadn't.
      if (!change.model && model && !defaultModel) {
        translator.notice('warning', 'options_failed', `OpenCode names no default model${gateway ? ' of the gateway\'s' : ''}, so the session stays on ${currentModel()}. Choose a model instead.`);
      } else model = change.model || null;
    }
    if ('effort' in change) effort = change.effort || null;
    if (client && !busyNow()) sync(client).catch((e) => optionsFailed(e));
  }

  function close() {
    if (closing) return closing;
    stopping = true;
    const c = client || loadingClient;
    const sending = dropClient();
    translator.interruptRequested();
    if (sending) { sending.settled = true; translator.messageCancelled(sending); }
    translator.serverGone();
    pending.clear();
    for (const m of [...steers.splice(0), ...queue.splice(0)]) translator.messageCancelled(m);
    if (c) expectedEnds.add(c);
    const ended = c ? c.close({ graceMs: CLOSE_GRACE_MS }).then(() => {}, () => {}) : Promise.resolve();
    closing = Promise.all([ended, retiredExit]).then(() => { closeRelay(); });
    closing.then(resolveDone);
    return closing;
  }

  // --- Background work -----------------------------------------------------------------

  /**
   * Stop one task by cancelling its job. OpenCode tells the agent, which may
   * say so in a turn of its own. (Its `quiet` isn't: 2.6.7 still tells the
   * agent about a subagent.)
   */
  async function stopTask(taskId, { timeoutMs = STOP_TASK_TIMEOUT_MS } = {}) {
    const live = () => translator.liveTasks.some((t) => t.task_id === taskId);
    if (!live()) return { task_id: taskId, stopped: false, reason: 'unknown_task' };
    const c = client;
    const job = translator.jobOfTask(taskId);
    if (!c || !job) return { task_id: taskId, stopped: false, reason: 'failed', error: 'OpenCode doesn\'t say which job this is' };
    try {
      await c.request('POST', `/api/experimental/job/${job}/cancel`, { timeoutMs });
    } catch (e) {
      return { task_id: taskId, stopped: false, reason: 'failed', error: why(e) };
    }
    const until = clock.now() + timeoutMs;
    while (live() && clock.now() < until) await new Promise((resolve) => { clock.setTimeout(resolve, 50); });
    return live() ? { task_id: taskId, stopped: false, reason: 'timeout' } : { task_id: taskId, stopped: true, status: 'stopped' };
  }

  return {
    translator, handle, load, forceStop, setOptions, close, done, stopTask,
    stopAllTasks: (opts = {}) => Promise.all(translator.liveTasks.map((t) => stopTask(t.task_id, opts))),
    optionsInEffect: async () => ({ model: currentModel(), effort }),
    get pendingCount() { return pending.size; },
    get pendingRequestIds() { return Array.from(pending.keys()); },
    get waitingMessages() { return queue.length + steers.length + settling + (inFlight && !inFlight.turnId ? 1 : 0); },
    get starting() { return !!(inFlight && !inFlight.turnId && !inFlight.settled); },
    get conversationId() { return conversation; },
    get model() { return currentModel(); },
    get effort() { return effort; },
    get permissionMode() { return mode; },
    get reviewIsolation() { return reviewIsolation; },
    get harnessVersion() { return harnessVersion; },
    get running() { return !!client; },
  };
}
