// The ACP bridge (crow#2041, ADR 0050 decision 2): one Crow session's own
// agent process, driven for the runner over the Agent Client Protocol the way
// codex-bridge.mjs drives `codex app-server`. It names no agent: what one does
// its own way is in its profile (acp-profile.mjs).
//
// The bridge owns the process (acp-client.mjs) and the commands;
// acp-events.mjs owns the events, acp-requests.mjs what the agent asks, and
// acp-history.mjs the earlier turns.
//
// - **A turn is one `session/prompt`.** Its answer ends the turn, so it has no
//   deadline. An interrupt is `session/cancel`: the agent then answers the
//   prompt, and one that doesn't is left to Force stop.
// - **The queue is the runner's.** ACP has none, and says nothing of a second
//   prompt while one runs. A steer goes in only through a profile's `steer`,
//   or as a prompt of its own for an agent that takes one into its turn
//   (`promptsJoin`); else it waits its turn. An agent that doesn't know the
//   `steer` request keeps the session: steering is off for it from then on,
//   and `session.started` says so.
// - **An agent can start a turn by itself** (`startsTurns`): acp-events.mjs
//   opens and ends it. Until then the session is at work: messages wait, or
//   go into it.
// - **A resumed session is opened without its replay** (`session/resume`), or
//   the replay is dropped (`session/load`). A conversation that can't be
//   opened fails the load; a new one never takes its place.
// - **The brief** goes by the first way there is, each time a session is
//   created, loaded or resumed: the profile's own (`brief`), for an agent that
//   reads that and nothing else; ACP's `systemPrompt`, when the agent
//   advertises it; a text block of its own in the next message, which goes
//   again after a compaction. The view shows only the operator's words.
// - **Mode, model and effort** are sent when they change, and are in place
//   before each turn: a turn never starts in a mode that allows more than the
//   operator chose, as far as the agent has said which it is in. A message that
//   takes over a turn the agent started by itself is one of these.
// - **Signing in is the operator's.** The bridge never calls `authenticate`.

import { setImmediate as tick } from 'node:timers/promises';
import { ACP_CLOSE_GRACE_MS, AUTH_REQUIRED, RequestError, spawnAcpAgent } from './acp-client.mjs';
import { createAcpTranslator } from './acp-events.mjs';
import { briefBlock, createReplay, translateReplay } from './acp-history.mjs';
import { acpMode, acpStartProblem, acpVersionProblem, mcpServersFor } from './acp-profile.mjs';
import { answerFor, describeAcpRequest } from './acp-requests.mjs';
import { INTERRUPT_TIMEOUT_MS, attachmentContent, parseMessageContent, stripInheritedSession } from './bridge.mjs';
import { GATEWAY_KEY_ENV, GATEWAY_SESSION_ENV, GATEWAY_VERSION_ENV, LOAD_TIMEOUT_MS, RETIRED_EXIT_WAIT_MS } from './codex-bridge.mjs';
import { viewedImageSaver } from './image-files.mjs';
import { ACP_BRIEF } from './question-brief.mjs';
import { oneLine } from './runtime-events.mjs';

export { acpStartProblem };

/** How long a steer the turn ended with may still be answered, before it runs as the next turn. */
export const STEER_ANSWER_GRACE_MS = 2_000;

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
/** Names the runner's environment holds a gateway's key and session under. The agent, and so its commands, get none. */
const RUNNER_ONLY = [GATEWAY_KEY_ENV, GATEWAY_SESSION_ENV, GATEWAY_VERSION_ENV, 'ANTHROPIC_CUSTOM_HEADERS'];
/** JSON-RPC's own code. */
const METHOD_NOT_FOUND = -32601;
const OPTION_CATEGORY = { model: 'model', effort: 'thought_level' };
const OPTION_WORD = { model: 'model', effort: 'effort level' };
/** What Crow's client can do. It reads no files and runs no commands for the agent. */
const CLIENT_CAPABILITIES = Object.freeze({
  fs: { readTextFile: false, writeTextFile: false }, terminal: false, elicitation: { form: {} }, session: { compaction: {}, notices: {} },
});

const realClock = { now: () => Date.now(), setTimeout: (fn, ms) => setTimeout(fn, ms), clearTimeout: (h) => clearTimeout(h) };

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }
function why(e) { return oneLine(String((e && e.message) || e), 1000); }

/** The runner's environment for the agent, less what names another session, the gateway's key, and `hide`. */
export function acpChildEnv(env, hide = []) {
  const out = stripInheritedSession(env);
  for (const name of [...RUNNER_ONLY, ...hide]) delete out[name];
  return out;
}

/** What `launch` returned, checked again: a value the runner hides never comes back under its name. A value of the profile's own may. */
function launchedEnv(given, args, env, hide) {
  const out = { ...given };
  const key = env[GATEWAY_KEY_ENV];
  if (key && [...args, ...Object.entries(out).filter(([n]) => !RUNNER_ONLY.includes(n)).map(([, v]) => v)].some((v) => str(v).includes(key))) {
    throw new Error('the gateway\'s key would reach the agent\'s process');
  }
  for (const name of RUNNER_ONLY) delete out[name];
  for (const name of hide) if (out[name] === env[name]) delete out[name];
  return out;
}

/** Params with a profile's own added: `_meta` is shared, anything else of the profile's is new. */
function withParams(params, own) {
  if (!own) return params;
  const out = { ...own, ...params };
  if (own._meta || params._meta) out._meta = { ...params._meta, ...own._meta };
  return out;
}

/** The choices of a select option, whose list may be in groups. */
function choicesOf(option) {
  return (Array.isArray(option.options) ? option.options : []).flatMap((o) => (isRecord(o) && Array.isArray(o.options) ? o.options : [o]))
    .filter((o) => isRecord(o) && str(o.value)).map((o) => o.value);
}

/**
 * @param {object} deps
 * @param {object}   deps.profile     acp-profile.mjs `defineAcpProfile`.
 * @param {string}   deps.sessionId
 * @param {Function} deps.emit
 * @param {object}   deps.options     `{cwd, binary, resume, permissionMode, model, effort, gateway, excludeEnv, mcpServers, writableRoots,
 *                                    skillsPlugin, reviewIsolation, runWithoutAsking, importHistory}`.
 * @param {object}  [deps.env]        The runner's environment.
 * @param {Function} [deps.onFatal]   `(message) => void`: the agent died on its own.
 * @param {Function} [deps.onPermissionMode]  `(mode) => void`: the agent left the mode itself, for plan or for default.
 * @param {string}  [deps.crowVersion]
 * @param {object}  [deps.clock]
 * @param {Function} [deps.log]
 * @param {object}  [deps.owner]      agent-owner.mjs, for a profile with `oneProcess`: the process an earlier runner may have left behind.
 * @param {Function} [deps.spawnAgent]  acp-client.mjs `spawnAcpAgent`, for tests to replace.
 */
export function createAcpBridge(deps) {
  const {
    profile, sessionId, emit, options, env = process.env, onFatal = () => {}, onPermissionMode = () => {}, crowVersion = null, clock = realClock,
    log = () => {}, files = undefined, limits = undefined, loadTimeoutMs = profile.loadTimeoutMs || LOAD_TIMEOUT_MS,
    interruptTimeoutMs = INTERRUPT_TIMEOUT_MS, spawnAgent = spawnAcpAgent, owner = null,
  } = deps;
  const { name } = profile;
  const { cwd } = options;
  const hide = options.excludeEnv || [];
  const reviewIsolation = options.reviewIsolation === true;
  let runWithoutAsking = options.runWithoutAsking === true && !reviewIsolation;

  let client = null;
  let loading = null;
  let loadingClient = null;
  /** The session it opened, until it is loaded. */
  let loadingSession = null;
  const expectedEnds = new WeakSet();
  let retiredExit = null;

  let conversation = str(options.resume) || null;
  let mode = acpMode(profile, options.permissionMode, runWithoutAsking);
  /** What the operator chose. Null: the agent's own default. */
  const chosen = { model: options.model || null, effort: options.effort || null };
  /** The model a session with nothing chosen runs on, as the agent said when it made it. */
  let defaultModel = null;
  /** model → the effort it runs at when the operator chose none. One is known once the agent has said it. */
  const defaultEfforts = new Map();
  /** What the agent has now. Null: not known. */
  const applied = { mode: null, model: null, effort: null };
  let configOptions = [];
  /** The agent named its modes. One that didn't may have them as a config option instead. */
  let listsModes = false;
  /** The agent's id for the operator's model, when `launch` gives one (behind a gateway). Null: they are the same. */
  let modelFor = null;
  let promptCaps = {};
  let harnessVersion = null;
  let syncing = Promise.resolve();
  /** No turn has begun since Crow opened the session or changed a setting. A mode the agent names now comes from that, not from a turn. */
  let ownChange = true;
  /** A model or effort was changed, and the mode not sent since. */
  let modeUnsure = false;

  /** The brief waits for the next message: this agent gets it as a text block. */
  let briefDue = false;
  let briefIsText = false;
  /** The replay of an import, until it is read. */
  let replay = null;
  let importing = options.importHistory === true && !!conversation;

  /** The message being sent, or whose turn runs. */
  let inFlight = null;
  const queue = [];
  const steers = [];
  /** Messages whose prompt the agent hasn't answered. More than one, for an agent that takes prompts into its turn: the last answer ends it. */
  const asked = new Set();
  /** Processes Crow ended that may still be running. */
  const leaving = new Set();
  let settling = 0;
  let sentSeq = 0;
  /** request id → {desc, answer(result)} */
  const pending = new Map();
  let escalation = null;
  /** The message that was interrupted before the agent had it. */
  let interruptPending = null;
  const seen = new Set();
  /** The agent answered a steer with "Method not found". */
  let steerless = false;
  /** Methods it asked for that Crow doesn't do, each said once. */
  const unsupported = new Set();
  let stopping = false;
  let fatal = false;
  let closing = null;
  let resolveDone;
  const done = new Promise((resolve) => { resolveDone = resolve; });

  const translator = createAcpTranslator({
    profile, sessionId, emit, clock, limits, log, saveImage: viewedImageSaver(env.CROW_ARTIFACTS_DIR),
    onCompacted: () => { briefDue = briefIsText; },
    onMode: (id) => agentMode(id),
    onConfigOptions: (list) => readConfig(list),
    onSelfTurnEnded: () => turnOver(null),
    onRequestCancelled: (requestId) => {
      const entry = pending.get(requestId);
      if (!entry) return;
      pending.delete(requestId);
      entry.answer(entry.desc.answer('cancel', {}).result);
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

  /** End `c` now, and have the next load wait for its exit: two processes never run one session. */
  function retire(c, reason) {
    expectedEnds.add(c);
    leaving.add(c);
    c.exited.then(() => leaving.delete(c));
    c.retire(reason);
    const wait = new Promise((resolve) => {
      const timer = clock.setTimeout(() => { log(`acp: the ${reason} ${name} hasn't exited${profile.oneProcess ? '' : '; loading anyway'}`); resolve(); }, RETIRED_EXIT_WAIT_MS);
      c.exited.then(() => { clock.clearTimeout(timer); resolve(); });
    });
    retiredExit = wait;
    wait.then(() => { if (retiredExit === wait) retiredExit = null; });
  }

  async function launch(timeoutMs) {
    const launched = await profile.launch({
      binary: options.binary, cwd, env: acpChildEnv(env, hide), runnerEnv: env, options: { ...options, permissionMode: mode, runWithoutAsking },
      sessionId, crowVersion, log, timeoutMs,
    });
    let disposed = false;
    return {
      ...launched,
      dispose() {
        if (disposed || !launched.dispose) return;
        disposed = true;
        try { launched.dispose(); } catch (e) { log(`acp: ending what ${name}'s start began: ${why(e)}`); }
      },
    };
  }

  async function loadOnce() {
    if (stopping) throw new Error('the runner is stopping');
    if (mode === null) throw new Error(`${name} has no plan mode`);
    // Each would keep a history of its own, and one side's would be lost.
    if (profile.oneProcess && (leaving.size || (owner && !(await owner.gone())))) {
      throw new Error(`an earlier ${name} process of this session is still running, and two of them must not run one conversation. Send your message again once it is gone.`);
    }
    if (stopping) throw new Error('the runner is stopping');
    const started = clock.now();
    const left = () => Math.max(1, loadTimeoutMs - (clock.now() - started));
    let timer = null;
    let failed = false;
    const deadline = new Promise((_, reject) => {
      timer = clock.setTimeout(() => reject(new Error(`${name} didn't load the conversation in ${Math.round(loadTimeoutMs / 1000)} s`)), loadTimeoutMs);
    });
    deadline.catch(() => {});
    const step = (p) => Promise.race([p, deadline]);
    let c = null;
    let launched = null;
    try {
      const launching = launch(left());
      // One that comes up after the deadline is ended at once.
      launching.then((l) => { if (failed) l.dispose(); }, () => {});
      launched = await step(launching);
      if (stopping) throw new Error('the runner is stopping');
      modelFor = launched.modelFor || null;
      wantedModel();
      replay = null;
      c = spawnAgent({
        name, command: launched.command || options.binary, args: launched.args || [], cwd, env: launchedEnv(launched.env || acpChildEnv(env, hide), launched.args || [], env, hide),
        clock, log,
        onNotification: (method, params) => {
          if (c === client) translator.event(method, params);
          else if (c === loadingClient) {
            if (replay) replay.add(method, params);
            if (method === 'session/update') whileLoading(params);
          }
        },
        onRequest: (method, params, context) => onRequest(c, method, params, context),
      });
      c.exited.then(launched.dispose);
      loadingClient = c;
      loadingSession = null;
      ownChange = true;
      if (owner && c.child && c.child.pid) {
        const { pid } = c.child;
        c.exited.then(() => owner.release(pid));
        await step(owner.claim(pid));
      }
      const answer = await step(c.initialize({
        clientInfo: { name: 'crow', title: 'Crow', version: crowVersion || '0' }, clientCapabilities: CLIENT_CAPABILITIES, timeoutMs: left(),
      }));
      harnessVersion = profile.versionOf ? profile.versionOf(answer) : (isRecord(answer.agentInfo) && str(answer.agentInfo.version)) || null;
      if (!harnessVersion) log(`acp: ${name} doesn't say its version`);
      const problem = acpVersionProblem(profile, harnessVersion) || (profile.signInProblem && profile.signInProblem(answer));
      if (problem) throw new Error(problem);
      const { id, fresh } = await step(openSession(c, isRecord(answer.agentCapabilities) ? answer.agentCapabilities : {}, left));
      await step(apply(c, id));
      clock.clearTimeout(timer);
      if (loadingClient === c) loadingClient = null;
      if (expectedEnds.has(c)) throw new Error(`${name} was stopped while it loaded the conversation`);
      if (c.terminationError) throw c.terminationError;
      client = c;
      conversation = id;
      log(`${name} ${harnessVersion || ''} loaded ${id} (${mode}, ${current('model') || 'default model'}${options.gateway ? ', through the gateway' : ''})`);
      translator.sessionStarted({ conversationId: id, model: current('model'), permissionMode: mode, cwd, harnessVersion, fresh, steerable: !steerless });
      c.onTerminated((error) => terminated(c, error));
      return c;
    } catch (e) {
      failed = true;
      clock.clearTimeout(timer);
      if (loadingClient === c) loadingClient = null;
      if (c && !expectedEnds.has(c)) retire(c, 'failed');
      if (launched && !c) launched.dispose();
      throw new Error(signInOr(e));
    }
  }

  /** ACP's own "sign in first", in words the operator can use. */
  function signInOr(e) {
    if (!e || e.code !== AUTH_REQUIRED) return why(e);
    return oneLine(`${name} isn't signed in. ${profile.signInHelp || str(e.rpcText)}`, 1000);
  }

  /** Create the session, or open the one named, with the brief, the MCP servers and the extra folders. */
  async function openSession(c, caps, left) {
    const session = isRecord(caps.sessionCapabilities) ? caps.sessionCapabilities : {};
    promptCaps = isRecord(caps.promptCapabilities) ? caps.promptCapabilities : {};
    const how = !conversation ? 'new' : importing && caps.loadSession === true ? 'load' : isRecord(session.resume) ? 'resume' : caps.loadSession === true ? 'load' : null;
    if (!how) throw new Error(`${name} couldn't resume conversation ${conversation}: this version can't open an earlier one`);
    let params = { cwd, mcpServers: mcpServersFor(profile, options.mcpServers, caps.mcpCapabilities) };
    if (conversation) params.sessionId = conversation;
    const roots = Array.isArray(options.writableRoots) ? options.writableRoots : [];
    if (roots.length && isRecord(session.additionalDirectories)) params.additionalDirectories = roots;
    else if (roots.length) log(`acp: ${name} takes no extra folders, so it isn't told of ${roots.length}`);
    const own = profile.brief ? profile.brief(ACP_BRIEF, how) : null;
    briefIsText = !own && !isRecord(session.systemPrompt);
    if (own) params = withParams(params, own);
    else if (!briefIsText) params.systemPrompt = { mode: 'append', content: [{ type: 'text', text: ACP_BRIEF }] };
    briefDue = briefIsText;
    if (importing && how === 'load') replay = createReplay();
    let answer;
    try {
      answer = await c.request(`session/${how}`, params, { timeoutMs: left() });
    } catch (e) {
      if (!conversation || e.kind !== 'rpc' || e.code === AUTH_REQUIRED) throw e;
      // Never a new one in its place: the conversation is the session's.
      throw new Error(`${name} couldn't resume conversation ${conversation}: ${str(e.rpcText) || why(e)}`);
    }
    const id = conversation || (isRecord(answer) && str(answer.sessionId));
    if (!id) throw new Error(`${name} made a session without an id`);
    const said = isRecord(answer) ? answer : {};
    Object.assign(applied, { mode: null, model: null, effort: null });
    configOptions = [];
    readConfig(said.configOptions);
    loadingSession = id;
    listsModes = isRecord(said.modes);
    if (listsModes && str(said.modes.currentModeId)) applied.mode = said.modes.currentModeId;
    const runs = (profile.currentOptions && profile.currentOptions(said)) || {};
    for (const kind of ['model', 'effort']) {
      if (!applied[kind] && str(runs[kind])) applied[kind] = runs[kind];
    }
    // A resumed session may have an earlier choice, which isn't the default.
    if (how === 'new') { defaultModel = applied.model; if (applied.effort) defaultEfforts.set(applied.model, applied.effort); }
    return { id, fresh: how === 'new' };
  }

  function terminated(c, error) {
    if (c === client) client = null;
    if (expectedEnds.has(c) || stopping || fatal) return;
    fatal = true;
    clearEscalation();
    interruptPending = null;
    const reason = why(error || `${name} exited`);
    log(`${name} ended: ${reason}`);
    const sending = inFlight;
    inFlight = null;
    if (sending && !sending.turnId) startFailed(sending, reason);
    translator.agentGone();
    for (const m of [...takeUnjoined(), ...steers.splice(0), ...queue.splice(0)]) translator.messageCancelled(m);
    translator.notice('error', 'agent_exited', `${name} stopped unexpectedly: ${reason}`, { turnId: null });
    onFatal(reason);
  }

  // --- What the session runs with ----------------------------------------------

  function configOption(category) { return configOptions.find((o) => o.category === category && o.type !== 'boolean') || null; }

  /** The agent's own list of settings, each time it sends it. */
  function readConfig(list) {
    if (!Array.isArray(list)) return;
    configOptions = list.filter((o) => isRecord(o) && str(o.id));
    for (const kind of ['model', 'effort']) { const o = configOption(OPTION_CATEGORY[kind]); if (o && str(o.currentValue)) applied[kind] = o.currentValue; }
    const m = configOption('mode');
    if (m && str(m.currentValue)) agentMode(m.currentValue);
  }

  /** What the agent says of its settings before the session is loaded: Crow may be changing them, and the first turn depends on them. */
  function whileLoading(params) {
    const update = isRecord(params) && params.sessionId === loadingSession && isRecord(params.update) ? params.update : {};
    if (update.sessionUpdate === 'current_mode_update') agentMode(str(update.currentModeId));
    else if (update.sessionUpdate === 'config_option_update') readConfig(update.configOptions);
  }

  function modeId(m) { return profile.modes ? profile.modes[m] || profile.modes.default : null; }

  /** The model the session is to run on, as the agent names it. Null: the agent's own default. Throws when `launch` has none to give. */
  function wantedModel() { return modelFor ? modelFor(chosen.model) : chosen.model; }

  function current(kind) {
    if (kind !== 'model' || !modelFor) return chosen[kind] || applied[kind] || null;
    try { return wantedModel(); } catch (_) { return applied.model; }
  }

  /**
   * The agent says which mode it is in. If a turn left the mode for plan or
   * for default (it finished a plan, say), that becomes the session's. Any
   * other change is undone before the next turn: a mode that allows more than
   * the operator chose, or one that came with a setting Crow changed. ACP
   * doesn't say if that one is named before Crow's request is answered or after.
   */
  function agentMode(id) {
    const before = applied.mode;
    if (!id || id === before) return;
    applied.mode = id;
    if (!client || !profile.modes || id === modeId(mode) || before !== modeId(mode)) return;
    const now = ownChange ? null : ['plan', 'default'].find((m) => profile.modes[m] === id);
    if (!now) { log(`acp: ${name} went into its mode ${oneLine(id, 100)} by itself; the next turn starts in ${mode}`); return; }
    mode = now;
    onPermissionMode(mode);
  }

  async function setMode(c, session) {
    const wanted = modeId(mode);
    if (!wanted || applied.mode === wanted) return;
    applied.mode = null;
    ownChange = true;
    const option = listsModes ? null : configOption('mode');
    if (!option || !choicesOf(option).includes(wanted)) {
      await c.request('session/set_mode', { sessionId: session, modeId: wanted });
      applied.mode = wanted;
      return;
    }
    const answer = await c.request('session/set_config_option', { sessionId: session, configId: option.id, value: wanted });
    applied.mode = wanted;
    // The answer lists every setting, and one can change another.
    if (isRecord(answer)) readConfig(answer.configOptions);
    if (applied.mode !== wanted) throw new Error(`${name} stayed in its mode ${oneLine(applied.mode, 100)}`);
  }

  /** Give the agent a model or an effort level, through the profile's own request or ACP's config option. */
  async function setOption(c, session, kind, value) {
    if (!value || applied[kind] === value) return;
    const own = profile.optionRequests ? profile.optionRequests({ sessionId: session, kind, value }) : null;
    const option = own ? null : configOption(OPTION_CATEGORY[kind]);
    if (!own && !option) throw new Error(`${name} doesn't let Crow choose its ${OPTION_WORD[kind]}`);
    if (option && !choicesOf(option).includes(value)) throw new Error(`${name} has no ${OPTION_WORD[kind]} ${oneLine(value, 100)}. It has: ${oneLine(choicesOf(option).join(', '), 500)}`);
    const before = { ...applied };
    ownChange = true;
    modeUnsure = true;
    applied[kind] = null;
    // Each model has its own effort levels, and its own default among them.
    if (kind === 'model') applied.effort = null;
    let answer;
    try {
      answer = await c.request(...(own || ['session/set_config_option', { sessionId: session, configId: option.id, value }]));
    } catch (e) {
      // Refused: the agent has what it had.
      if (e.kind === 'rpc') for (const k of ['model', 'effort']) applied[k] = applied[k] || before[k];
      throw e;
    }
    applied[kind] = value;
    if (option && isRecord(answer)) readConfig(answer.configOptions);
    if (kind !== 'model') return;
    // Behind a gateway the wrong model can be one that isn't the gateway's.
    if (modelFor && applied.model !== value) throw new Error(`${name} stayed on the model ${oneLine(applied.model, 100)}`);
    const runs = (own && profile.currentOptions && isRecord(answer) && profile.currentOptions(answer)) || {};
    if (str(runs.effort)) applied.effort = runs.effort;
    if (!applied.effort || defaultEfforts.has(applied.model)) return;
    // An effort the operator had chosen can come along to the new model. It isn't that one's default.
    if (applied.effort !== before.effort || defaultEfforts.get(before.model) === before.effort) defaultEfforts.set(applied.model, applied.effort);
  }

  /** Put back a default the operator didn't pick. One the agent no longer takes is forgotten, and never fails a turn. */
  async function setDefault(c, session, kind, value, forget) {
    try {
      await setOption(c, session, kind, value);
    } catch (e) {
      if (e.kind && e.kind !== 'rpc') throw e;
      forget();
      translator.notice('warning', 'options_failed', `${name} didn't go back to its default ${OPTION_WORD[kind]} ${oneLine(value, 100)}: ${why(e)}. The session runs on ${current(kind) || 'what it has'}.`);
    }
  }

  async function defaultEffort(c, session) {
    const { model } = applied;
    await setDefault(c, session, 'effort', defaultEfforts.get(model), () => defaultEfforts.delete(model));
  }

  /**
   * Give the agent what changed. The mode first: it decides what may run.
   * After another setting the mode is sent again, also when it looks right:
   * an agent may change it with its model, and name it only after its answer.
   * The agent takes requests in order, so the last one stands.
   */
  async function apply(c, session) {
    await setMode(c, session);
    const wanted = wantedModel();
    const model = wanted || defaultModel;
    if (model && model !== applied.model) {
      // The model changes from its own default effort, so what the agent says after it is the new one's.
      await defaultEffort(c, session);
      if (wanted) await setOption(c, session, 'model', model);
      else await setDefault(c, session, 'model', model, () => { defaultModel = null; });
    }
    if (chosen.effort) await setOption(c, session, 'effort', chosen.effort); else await defaultEffort(c, session);
    if (modeUnsure) applied.mode = null;
    await setMode(c, session);
    modeUnsure = false;
  }

  /** One change at a time, each from what the one before it left. */
  function sync(c) {
    const next = syncing.catch(() => {}).then(() => (c === client ? apply(c, conversation) : undefined));
    syncing = next;
    next.catch(() => {});
    return next;
  }

  function syncIdle() { if (client && !busyNow()) sync(client).catch((e) => optionsFailed(e)); }

  function optionsFailed(e) {
    if (stopping || fatal || !client || (e && ['retired', 'closed', 'exited', 'timeout'].includes(e.kind))) return;
    translator.notice('warning', 'options_failed', `${name} didn't take the session's new settings: ${why(e)}. Crow tries again before the next turn.`);
  }

  // --- Requests ----------------------------------------------------------------------

  async function onRequest(c, method, params, { id, signal }) {
    let desc = null;
    try {
      desc = describeAcpRequest(profile, method, params, { callOf: translator.callOf });
    } catch (e) {
      log(`acp: ${name}'s ${method} can't be read: ${why(e)}`);
      throw RequestError.invalidParams();
    }
    if (!desc) {
      // An error, never silence: the agent waits for an answer.
      log(`acp: ${name} asked for ${oneLine(method, 100)}, which Crow doesn't do`);
      if (c === client && !unsupported.has(method)) {
        unsupported.add(method);
        translator.notice('warning', 'request_unsupported', `${name} asked for ${oneLine(method, 100)}, which Crow doesn't answer. The session goes on without it.`, { data: { method: oneLine(method, 100) } });
      }
      throw RequestError.methodNotFound(method);
    }
    const cancelled = () => desc.answer('cancel', {}).result;
    // Nobody can answer while a session loads, and a turn being stopped asks nothing more.
    if (c !== client || stopping || translator.interruptRequestedNow) return cancelled();
    return new Promise((resolve) => {
      const { request_id: requestId } = translator.requestOpened({ ...desc, nativeId: id });
      pending.set(requestId, { desc, answer: resolve });
      const gone = () => translator.cancelRequest(requestId);
      if (signal.aborted) gone(); else signal.addEventListener('abort', gone, { once: true });
    });
  }

  function onRespond(cmd) {
    const requestId = cmd.request_id;
    const entry = pending.get(requestId);
    if (!entry) return `no pending request ${requestId}`;
    const out = answerFor(entry.desc, cmd);
    if (out.error) return out.error;
    pending.delete(requestId);
    entry.answer(out.result);
    translator.requestResolved(requestId, { status: 'resolved', decision: out.decision, feedback: out.feedback, answers: out.answers });
    if (out.interrupt) onInterrupt();
    return null;
  }

  // --- Messages -----------------------------------------------------------------

  function busyNow() { return !!(inFlight || translator.openTurnId || loading || settling); }

  function startFailed(message, reason) {
    if (interruptPending === message) interruptPending = null;
    if (message.settled || message.turnId) return;
    message.settled = true;
    translator.turnStartFailed(message, reason);
  }

  async function run(message) {
    inFlight = message;
    try {
      const c = await load();
      // What the agent said with the last turn's end is read before its mode is.
      await tick();
      // The mode, model and effort the operator chose come first.
      if (!message.settled && !stopping) await sync(c);
      if (message.settled || stopping) return;
      if (interruptPending === message) {
        // Interrupted before the agent had it: it never runs.
        interruptPending = null;
        message.settled = true;
        translator.messageCancelled(message);
        // A turn the agent started, which the interrupt was for too, ends in its own time.
        if (translator.selfTurnOpen) inFlight = null; else turnOver(message);
        return;
      }
      if (c !== client) throw new Error(`${name} was stopped before the turn started`);
      if (message.prompt.some((b) => b.type === 'image') && promptCaps.image !== true) throw new Error(`${name} takes no images`);
      prompt(c, message);
    } catch (e) {
      if (fatal) return;
      startFailed(message, signInOr(e));
      turnOver(message);
    }
  }

  /** Send the message as a turn. The answer ends it. */
  function prompt(c, message) {
    const blocks = briefDue ? [briefBlock(ACP_BRIEF), ...message.prompt] : message.prompt;
    const withBrief = briefDue;
    briefDue = false;
    message.prompt = null;
    ownChange = false;
    // The agent began a turn by itself while this message was on its way: it goes into that one.
    if (translator.selfTurnOpen) translator.adoptTurn(message); else translator.openTurn(message, message.commandId);
    ask(c, message, blocks).then(({ answer, error }) => {
      // A refused prompt, and what came with it, is left out of the conversation.
      if (withBrief && (error || (isRecord(answer) && answer.stopReason === 'refusal'))) briefDue = true;
    });
  }

  /** Send one prompt, and read its answer. The promise resolves only while the turn is still this process's. */
  function ask(c, message, blocks) {
    asked.add(message);
    return new Promise((resolve) => {
      const answered = (said) => {
        // The process ended: `terminated`, a force stop or a close has dealt with the turn.
        if (c !== client || !asked.delete(message)) return;
        resolve(said);
        if (asked.size) goesOnUnder(message, said); else endTurn(message, said);
      };
      c.request('session/prompt', { sessionId: conversation, prompt: blocks }, { timeoutMs: null })
        .then((answer) => answered({ answer }), (error) => answered({ error }));
    });
  }

  /** The turn's last prompt was answered. */
  function endTurn(message, { answer, error }) {
    translator.joined(message);
    if (error) translator.promptFailed(error); else translator.promptAnswered(answer);
    turnOver(inFlight);
  }

  /** A prompt was answered while another is open: the agent took that one into the turn, and the work goes on under it. */
  function goesOnUnder(message, { answer, error }) {
    if (error) {
      log(`acp: ${name} refused a prompt of a turn that goes on: ${why(error)}`);
      // A steer the agent didn't take. It isn't lost.
      if (!message.turnId) { waitAgain(message); return; }
      translator.notice('warning', 'prompt_failed', `${name} gave an error for an earlier message of this turn, and goes on with the later one: ${why(error)}`);
    } else {
      translator.partAnswered(answer);
      translator.joined(message);
    }
    translator.joined(asked.values().next().value);
  }

  /** Messages sent into a turn that is gone, which the agent never took. */
  function takeUnjoined() {
    const left = [...asked].filter((m) => !m.turnId);
    asked.clear();
    return left;
  }

  function turnOver(message) {
    if (inFlight === message) inFlight = null;
    clearEscalation();
    settleSteers();
    if (!queue.length) syncIdle();
    pump();
  }

  function pump() {
    if (stopping || fatal || busyNow() || !queue.length) return;
    run(queue.shift());
  }

  function enqueue(message) {
    queue.push(message);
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
      attached = attachmentContent(asText === null ? '' : asText, cmd.attachments, { ...(files || {}), agent: name });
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
    const blocks = parsed.blocks.map((b) => (b.type === 'image' ? { type: 'image', mimeType: b.source.media_type, data: b.source.data } : { type: 'text', text: b.text }));
    // A steer goes into the running turn. With none to steer, or no way to, it waits, as a queued message does.
    const running = delivery === 'steer' && client && translator.openTurnId && !translator.interruptRequestedNow;
    const joins = running && profile.promptsJoin && (inFlight ? !!inFlight.turnId : translator.selfTurnOpen) && (promptCaps.image === true || !parsed.images.length);
    const steering = running && profile.steer && !steerless ? profile.steer({ sessionId: conversation, commandId: id, prompt: blocks }) : null;
    const wait = !!steering || busyNow() || queue.length > 0;
    const message = translator.userMessage({ commandId: id, text: parsed.text, images: parsed.images, delivery: steering || joins ? 'steer' : wait ? 'queue' : 'start', wait });
    message.prompt = blocks;
    sentSeq += 1;
    message.seq = sentSeq;
    if (steering) steerTurn(message, steering);
    else if (joins) joinTurn(message);
    else if (wait) queue.push(message);
    else run(message);
    for (const note of attached ? attached.notes : []) {
      translator.notice(note.reason === 'not_image' ? 'info' : 'warning', 'attachment_as_path', note.text, { data: { path: note.path, reason: note.reason } });
    }
    return null;
  }

  // --- Steers ---

  /** Send the message into the running turn as a prompt of its own. It takes over one the agent started by itself, so what the operator chose comes first. */
  function joinTurn(message) {
    if (inFlight) ask(client, message, message.prompt); else run(message);
  }

  function steerTurn(message, [method, params]) {
    const c = client;
    steers.push(message);
    // No deadline: a missed one would end the process, and the turn with it.
    message.sending = c.request(method, params, { timeoutMs: null }).then(() => true, (e) => {
      if (c === client) log(`acp: a steer failed (${why(e)}); the message runs as the next turn`);
      if (c === client && e.kind === 'rpc' && e.code === METHOD_NOT_FOUND) steeringOff();
      return false;
    });
    message.sending.then((taken) => {
      const i = steers.indexOf(message);
      // The turn ended first: settleSteers has it.
      if (i === -1) return;
      steers.splice(i, 1);
      if (taken) translator.joined(message); else waitAgain(message);
      pump();
    });
  }

  /** This version of the agent has no such request, or calls it something else: messages wait their turn, and the session goes on. */
  function steeringOff() {
    if (steerless) return;
    steerless = true;
    translator.steeringOff({ model: current('model'), permissionMode: mode });
    translator.notice('warning', 'steering_unavailable', `${name} ${harnessVersion || ''} doesn't take a message into a running turn, so messages wait for the turn to end.`.replace('  ', ' '));
  }

  function waitAgain(message) {
    if (stopping || fatal) { translator.messageCancelled(message); return; }
    translator.requeued(message);
    enqueue(message);
  }

  /**
   * The turn ended with steers the agent never answered. The answer to one it
   * took was sent before the turn's, or is right behind it. Without one the
   * message didn't reach the agent, and runs as the next turn.
   */
  function settleSteers() {
    for (const message of steers.splice(0)) {
      settling += 1;
      let timer = null;
      const late = new Promise((resolve) => { timer = clock.setTimeout(() => resolve(false), STEER_ANSWER_GRACE_MS); });
      Promise.race([message.sending, late]).then((taken) => {
        clock.clearTimeout(timer);
        settling -= 1;
        if (taken) translator.joined(message); else waitAgain(message);
        pump();
      });
    }
  }

  // --- Interrupt -------------------------------------------------------------------

  function onInterrupt() {
    // A message on its way: it never runs.
    if (inFlight && !inFlight.turnId && !inFlight.settled) interruptPending = inFlight;
    if (translator.openTurnId && client) {
      translator.interruptRequested();
      client.notify('session/cancel', { sessionId: conversation });
      // ACP wants each open request answered `cancelled`.
      for (const requestId of Array.from(pending.keys())) translator.cancelRequest(requestId);
      escalate(translator.openTurnId);
    }
    return null;
  }

  function escalate(turnId) {
    if (escalation && escalation.turnId === turnId) return;
    clearEscalation();
    const mine = { turnId, timer: null };
    mine.timer = clock.setTimeout(() => {
      if (escalation !== mine) return;
      escalation = null;
      if (translator.openTurnId !== turnId) return;
      translator.notice('warning', 'interrupt_unresponsive',
        `${name} did not stop within ${Math.round(interruptTimeoutMs / 1000)} s of the interrupt. Force stop ends its process.`, { turnId });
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
    if (fatal) return `${name} stopped unexpectedly`;
    switch (cmd.op) {
      case 'message': return onMessage(cmd);
      case 'interrupt': return onInterrupt();
      case 'respond': return onRespond(cmd);
      default: return `unknown op ${cmd.op}`;
    }
  }

  /** Let go of the process, which is being ended on purpose. Returns the message that had no turn yet. */
  function dropClient() {
    const sending = inFlight;
    clearEscalation();
    interruptPending = null;
    client = null;
    inFlight = null;
    return sending && !sending.turnId && !sending.settled ? sending : null;
  }

  /**
   * Kill the agent's process group now. The open turn ends interrupted and
   * what the agent asked is cancelled; waiting messages stay, and run in the
   * next process, which resumes the session.
   */
  function forceStop() {
    const c = client || loadingClient;
    const sending = dropClient();
    if (c) retire(c, 'force stopped');
    // The turns are drawn already.
    if (translator.hasStarted) importing = false;
    translator.interruptRequested();
    if (sending) startFailed(sending, `${name} was force stopped before the turn started`);
    const unjoined = takeUnjoined();
    translator.agentGone();
    pending.clear();
    for (const m of unjoined) if (m !== sending) waitAgain(m);
    settleSteers();
    if (loading) loading.then(pump, pump); else pump();
    return !!c;
  }

  /** Change the mode, model or effort: now when no turn runs, else once it ends. Null puts a model or effort back to the agent's default. */
  function setOptions(change) {
    if (typeof change.run_without_asking === 'boolean') runWithoutAsking = change.run_without_asking && !reviewIsolation;
    const wanted = acpMode(profile, change.permission_mode || mode, runWithoutAsking);
    // Never a mode that allows more than the one asked for.
    if (wanted === null) translator.notice('warning', 'options_failed', `${name} has no plan mode, so the session stays in the mode it has.`);
    else mode = wanted;
    const stays = (kind) => translator.notice('warning', 'options_failed',
      `${name} doesn't name its default ${OPTION_WORD[kind]}, so the session stays on ${chosen[kind]}. Choose one instead.`);
    if ('model' in change) { if (!change.model && chosen.model && !defaultModel && !modelFor) stays('model'); else chosen.model = change.model || null; }
    if ('effort' in change) {
      // With another model on its way, the effort is that one's own.
      const model = current('model') === chosen.model ? chosen.model || defaultModel || applied.model : current('model');
      if (!change.effort && chosen.effort && model === applied.model && !defaultEfforts.has(model)) stays('effort'); else chosen.effort = change.effort || null;
    }
    syncIdle();
  }

  function close() {
    if (closing) return closing;
    stopping = true;
    const c = client || loadingClient;
    const sending = dropClient();
    translator.interruptRequested();
    if (sending) { sending.settled = true; translator.messageCancelled(sending); }
    translator.agentGone();
    pending.clear();
    for (const m of [...takeUnjoined(), ...steers.splice(0), ...queue.splice(0)]) translator.messageCancelled(m);
    if (c) expectedEnds.add(c);
    const ended = c ? c.close({ graceMs: ACP_CLOSE_GRACE_MS }).then(() => {}, () => {}) : Promise.resolve();
    closing = Promise.all([ended, retiredExit]).then(() => {});
    closing.then(resolveDone);
    return closing;
  }

  /** The earlier turns, from the replay `load` recorded (acp-history.mjs). Once. */
  async function importHistory() {
    if (!replay) throw new Error(`${name} doesn't send a conversation's earlier turns`);
    const mine = replay;
    replay = null;
    importing = false;
    return translateReplay({ profile, sessionId, conversationId: conversation, cwd, replay: mine, now: clock.now(), limits, log });
  }

  return {
    translator, handle, load, forceStop, setOptions, close, done, importHistory,
    // ACP's version 1 has no way to stop work that outlived its turn. It ends with the process.
    stopTask: async (taskId) => ({ task_id: taskId, stopped: false, reason: translator.liveTasks.some((t) => t.task_id === taskId) ? 'unsupported' : 'unknown_task' }),
    stopAllTasks: async () => translator.liveTasks.map((t) => ({ task_id: t.task_id, stopped: false, reason: 'unsupported' })),
    optionsInEffect: async () => ({ model: current('model'), effort: current('effort') }),
    get pendingCount() { return pending.size; },
    get pendingRequestIds() { return Array.from(pending.keys()); },
    get waitingMessages() { return queue.length + steers.length + settling + [...asked].filter((m) => m !== inFlight && !m.turnId).length + (inFlight && !inFlight.turnId ? 1 : 0); },
    get starting() { return !!(inFlight && !inFlight.turnId && !inFlight.settled); },
    get conversationId() { return conversation; },
    get model() { return current('model'); },
    get effort() { return current('effort'); },
    get permissionMode() { return mode; },
    /** The agent can run in Crow's mode `m` once the operator allows it. False: it has none. */
    hasMode: (m) => m === 'default' || !!(profile.modes && profile.modes[m]),
    get reviewIsolation() { return reviewIsolation; },
    get harnessVersion() { return harnessVersion; },
    get running() { return !!client; },
  };
}
