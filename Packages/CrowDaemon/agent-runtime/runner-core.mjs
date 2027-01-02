// The detached runner's core (crow#1618): one Crow session's Agent SDK
// conversation, served to crowd over a Unix socket. `runner.mjs` wires it to
// the real socket, files and process; the tests drive it directly.
//
// The runner outlives crowd. While no crowd is connected, turns keep running,
// approvals keep waiting and events pile up in the journal; when crowd comes
// back it says `hello` with the last event it stored, and the runner resends
// everything after it.
//
// Wire protocol: one JSON object per line, `type` names it.
//
//   crowd → runner
//     hello      {protocol, crowd_version, ack_through}   first, on every connection
//     start      {command_id, options:{cwd, harness?, binary?, claude?, resume?, permission_mode?,
//                 model?, effort?, setting_sources?, settings?, additional_directories?, chrome?,
//                 import_history?, prompt_suggestions?, gateway?, exclude_env?, mcp_servers?,
//                 writable_roots?, review_isolation?, run_without_asking?, skills_plugin?}}
//                → result {harness, setting_sources} (Claude), {harness, review_isolation?} (the others)
//                (harness: one the welcome lists, `claude` when absent; binary: the
//                harness's executable. `claude` is the older name for a Claude start's
//                binary and is still read; crow#1868. Only the harness started is loaded:
//                the Agent SDK is Claude's.)
//                (codex, crow#1870: resume is the Codex thread id; effort is a Codex
//                effort (`low`, `xhigh`, …); gateway {base_url, upstream: auto |
//                chatgpt_codex | openai_api, and crowd's provider entry: provider, name,
//                wire_api, requires_openai_auth, env_http_headers; crow#1872} routes it
//                through Corveil, with the key in the runner's environment as
//                CROW_CORVEIL_GATEWAY_KEY, never here. exclude_env [names] joins the
//                thread's shell_environment_policy.exclude, as the key always does. The
//                Claude-only options are refused. mcp_servers {name: {command, args?, env?}
//                | {url, …}} go in as the thread's `mcp_servers.<name>`, beside the user's
//                own from config.toml; Claude refuses those three. writable_roots [absolute
//                folders] join each workspace-write turn's roots (an extra Manager's
//                development root, crow#1875). review_isolation: true loads none of the
//                clone's own config (its `.codex/`, hooks, AGENTS.md) on every load, and
//                the result says review_isolation: true, so crowd can tell a runner that
//                applies it from an older one. The start answers once Codex has loaded
//                the thread, so one that can't start or resume fails it.)
//                (opencode, crow#2036: resume is the OpenCode session id; model is
//                provider/model, or the gateway's own id behind one; effort is one of the
//                model's variants; gateway {base_url} routes the session through Corveil
//                and to nothing else, the key as Codex's. exclude_env and writable_roots
//                as Codex's; mcp_servers too, with command, args, env, cwd, url,
//                http_headers and enabled, and any other field refused. The Claude-only
//                options are refused. review_isolation as Codex's: true loads nothing
//                from the clone, checked at every load, and the result says so. `auto`
//                needs run_without_asking: true, the operator's own choice for jobs or
//                Managers, since OpenCode has no sandbox: without it a session that asks
//                for `auto` runs in `default`, and a `permission_mode` notice says so. A
//                review can't have it; crow#2039. import_history gets a
//                `history_unavailable` notice: a switch from a terminal, the only start
//                that asks for one, is refused for OpenCode.)
//                (grok, crow#2042, over ACP: resume is the Grok session id; model is one
//                Grok lists, or behind a gateway one of the gateway's own; gateway
//                {base_url}, the key, exclude_env and mcp_servers as OpenCode's. It runs in
//                `default` or `plan`: another mode asked for runs as `default`, and a
//                `permission_mode` notice says so. review_isolation is refused. The start
//                can take minutes: Grok Build 2.x is slow to come up on a busy machine)
//                (antigravity, crow#2044, over ACP: resume is Antigravity's conversation
//                id; model is one `agy` lists; exclude_env and mcp_servers as Grok's. It
//                runs in `default`, `plan` or `acceptEdits`: another mode asked for runs
//                as `default`, with the same notice. gateway and review_isolation are
//                refused. A start waits up to 7 s for an earlier `agy` process of this
//                session to end, then fails and says so)
//                (skills_plugin: the absolute folder of the plugin that holds Crow's
//                skills for a work, review or job session; crow#1989. Claude loads it
//                as a local plugin, Codex as an extra skills root, OpenCode as a skills
//                folder)
//                (prompt_suggestions: false turns off the suggested next message,
//                on when absent; crow#1734)
//                (import_history with resume: the conversation's earlier turns, read
//                from its transcript, go out as events before the result; crow#1686.
//                Codex reads them back with `thread/turns/list`, crow#1874)
//     message    {command_id (a UUID), content:[blocks] | text, mode: start|steer|queue,
//                 attachments?: [{path, name}]}
//     warm       {command_id}   the operator is typing: start Claude Code now, with no
//                message. The others started their process at `start`. An older runner
//                refuses it, and crowd doesn't wait for the answer
//     respond    {command_id, request_id, decision: accept|accept_for_session|decline|cancel,
//                 feedback?, answers?}
//     interrupt  {command_id}
//     force_stop {command_id}
//     stop_task  {command_id, task_id} | {command_id, all: true}
//                → result {task_id, stopped, status?, reason?, error?}, or with
//                `all` {all, stopped, tasks: [those]}: one task stopped, or
//                every live non-ambient one, without stopping the session (crow#1697)
//     set_options {command_id, options:{permission_mode?, model?, effort?, ultracode?, run_without_asking?}}
//                (model or effort null: back to Claude Code's default. Codex takes
//                them on its next turn: every `turn/start` carries them.
//                run_without_asking is OpenCode's, as at the start: false takes a
//                session in `auto` back to `default`)
//     options    {command_id}   → result {models, model, effort, permission_mode, ultracode, defaults: true}
//                (model and effort: the ones chosen, else the ones in effect;
//                null when not known. `defaults` says this runner reads those)
//                (only while Claude Code runs: a read never starts it. Codex lists
//                no models here)
//     ack        {through}
//     shutdown   {reason, when: now|idle, command_id?}
//
//   runner → crowd
//     welcome    {runner_id, session_id, protocol, versions, harnesses, refuses_hosted_model, pid,
//                 sdk_session_id, turn_state, pending_requests, live_tasks, last_seq, started, closing}
//                (live_tasks: the ids of the tasks still running that aren't
//                ambient, crow#1696; harnesses: the harnesses this runner build can
//                start, crow#1868; refuses_hosted_model: true, an OpenCode session sends
//                nothing to a model OpenCode hosts that nobody chose; an older crowd
//                ignores all three)
//     event      {runner_seq, event_id, event}   `event`: the runtime event
//                contract's envelope (ADR 0035), from bridge.mjs's canonical bridge
//     result     {command_id, ok, error?, …}
//
// `hello`, `welcome` and `shutdown` never change shape, whatever the protocol
// version: they are how a crowd and a runner of different versions agree to
// part (`shutdown {when: "idle"}`).
//
// Commands carry ids and are applied once: a repeated `command_id` (crowd
// retrying after a reconnect) gets the first answer again. A message's id is
// also its SDK message uuid, so its turn and item ids derive from it.

import { isAbsolute } from 'node:path';
import {
  EFFORT_LEVELS, SETTINGS_DELIVERY, appliedOptions, chromeEnabledByDefault, chromeExtraArgs, modelCatalog,
  readIdleOptions, stripInheritedSession,
} from './bridge.mjs';
import { briefedSystemPrompt } from './question-brief.mjs';
import { CONTRACT_VERSION, oneLine } from './runtime-events.mjs';
import { TRANSCRIPT_FORMAT_CODE, importHistory } from './runtime-history.mjs';

/** The socket protocol's version. crowd refuses a runner outside the range it
 *  speaks (`AgentRuntimeSupervisor.runnerProtocols`); a Swift test keeps the
 *  two equal. Bump only for a change an older crowd would misread. */
export const RUNNER_PROTOCOL_VERSION = 1;

/** The harness a `start` that names none runs: every crowd before crow#1868 meant Claude. */
export const DEFAULT_HARNESS = 'claude';

/** What the notices call each harness. */
const HARNESS_NAMES = { claude: 'Claude Code', codex: 'Codex', opencode: 'OpenCode', grok: 'Grok Build', antigravity: 'Antigravity' };

/** The permission modes a session may run in. `bypassPermissions` is not one:
 *  Crow never launches Claude Code that way. */
export const PERMISSION_MODES = ['default', 'acceptEdits', 'plan', 'auto', 'dontAsk'];

export const DEFAULT_TIMEOUTS = {
  // An interrupt's escalation (close the query after 10 s, report Claude
  // unresponsive 10 s later) is the canonical bridge's own.
  /** Force stop: SIGTERM to `claude`'s group, then SIGKILL after this long. */
  forceKill: 3_000,
  // A shutdown's three waits. Together they stay under crowd's 8 s stop
  // window (a Swift test checks), so crowd's SIGTERM after it only comes to
  // a runner that is stuck, and that SIGTERM cuts the shutdown short.
  /** Shutdown waits this long for the query (and its `claude`) to end. */
  claudeExit: 5_000,
  /** Then SIGTERM to a `claude` still there, and SIGKILL after this long. */
  shutdownKill: 1_000,
  /** Shutdown waits this long for crowd to ack the last events. Unacked ones
   *  stay in the journal, which crowd reads once the runner is gone. */
  finalAck: 1_000,
  /** With no crowd connected for this long, and nothing running or waiting, the runner exits. */
  orphan: 24 * 60 * 60 * 1000,
  /** A task that ends with no turn open wakes the agent to read its end:
   *  the idle check waits this long for that turn (crow#1696). */
  taskWake: 5_000,
  orphanCheck: 10 * 60 * 1000,
  /** How often a working `claude`'s descendants are recorded. */
  descendantPoll: 2_000,
  /** How long `options` waits for Claude Code to report its models. */
  initInfo: 20_000,
  /** How long a read made while no Claude Code ran stands: settings files change. */
  idleOptions: 60_000,
  /** How long `stop_task` waits for a task's end, well inside crowd's 30 s command wait. */
  stopTask: 5_000,
};

/** What the composer's pickers call each permission mode, for the notices. */
const MODE_LABELS = {
  default: 'Supervised', acceptEdits: 'Auto-accept edits', auto: 'Auto', plan: 'Plan', dontAsk: "Don't ask",
};

const REMEMBERED_RESULTS = 500;

/** The settings sources a work session's runner loads: Claude Code's defaults. */
export const DEFAULT_SETTING_SOURCES = ['user', 'project', 'local'];
/** The sources crowd may name. */
export const SETTING_SOURCES = ['user', 'project', 'local'];

/**
 * The SDK `query()` options for a runner's session. Unlike the chat spike's
 * `sidecarOptions`, Crow's hooks stay on (the runner is the session's only
 * agent, so `crow hook-event` must fire as it does for the terminal agent),
 * the permission mode is the session's, and the conversation resumes by id.
 * There is never a `continue`: it would pick whichever conversation ran last
 * in the worktree, not this session's. `additionalDirectories` is what a
 * terminal launch passes as `--add-dir` (an extra Manager's development root):
 * only the folders crowd names, never a blanket list.
 *
 * `settingSources` and `settings` are crowd's, passed to the SDK unchanged.
 * A review (crow#1635) sends `['user']` and a flag-settings object with
 * Crow's hooks and allowlist, so nothing in its clone (the PR head) is
 * loaded. A work session sends neither and loads all three sources.
 *
 * `skillsPlugin` is crowd's folder of Crow's own skills for the session
 * (crow#1989), loaded as a local plugin (`--plugin-dir`). A plugin named this
 * way loads whatever the setting sources are, so a review gets it too, where
 * skills from `additionalDirectories` need the `project` source.
 *
 * `chrome` is Claude in Chrome (crow#1682): `true` passes `--chrome`, `false`
 * `--no-chrome`. A `claude` the SDK spawns never turns it on by itself, even
 * with the operator's "Enabled by default" on, so the runner decides (see
 * `start`).
 *
 * `perTaskStopAffordance` (crow#1698) tells Claude Code that this consumer
 * stops background tasks one at a time (the SDK view's Details and
 * `crow stop-agent-task`, through `stop_task`), so Stop (an interrupt) ends
 * only the turn. Without it Claude Code fails closed and an interrupt also
 * stops every background subagent and workflow. Background commands and
 * Monitors outlive an interrupt either way: checked live on Agent SDK 0.3.332
 * with Claude Code 2.1.341.
 *
 * The system prompt is the `claude_code` preset with the ten-second brief
 * appended (crow#1714, question-brief.mjs): a question opens with what the
 * operator needs to answer it from the Inbox without reading the session.
 *
 * `promptSuggestions` (crow#1734) makes Claude Code send a `prompt_suggestion`
 * after a turn, its guess at the operator's next message; the translator turns
 * it into `suggestion.updated`. It is crowd's `prompt_suggestions`, passed
 * through by `start` as sent, and on unless that is `false`: an older crowd
 * that doesn't send it still gets suggestions. This is the one place the
 * default lives; the bridge passes the option to the query unchanged. crowd's
 * setting is read when the runner starts, so it applies to runners started
 * after the change.
 */
export function runnerQueryOptions({
  cwd, claude, resume, permissionMode, model, effort, additionalDirectories, env, spawnClaudeCodeProcess,
  settingSources, settings, chrome, promptSuggestions, skillsPlugin,
}) {
  const childEnv = stripInheritedSession(env);
  const options = {
    cwd,
    env: childEnv,
    systemPrompt: briefedSystemPrompt(),
    settingSources: settingSources || DEFAULT_SETTING_SOURCES,
    permissionMode: permissionMode || 'default',
    perTaskStopAffordance: true,
    promptSuggestions: promptSuggestions !== false,
    // A review's flag settings (its hooks and allowlist) stay off Claude
    // Code's command line (crow#1759).
    settingsDelivery: SETTINGS_DELIVERY,
  };
  if (settings) options.settings = settings;
  if (claude) options.pathToClaudeCodeExecutable = claude;
  if (resume) options.resume = resume;
  if (model) options.model = model;
  if (effort) options.effort = effort;
  if (additionalDirectories && additionalDirectories.length) options.additionalDirectories = [...additionalDirectories];
  if (skillsPlugin) options.plugins = [{ type: 'local', path: skillsPlugin }];
  if (spawnClaudeCodeProcess) options.spawnClaudeCodeProcess = spawnClaudeCodeProcess;
  const chromeArgs = chromeExtraArgs(chrome);
  if (Object.keys(chromeArgs).length) options.extraArgs = { ...(options.extraArgs || {}), ...chromeArgs };
  return options;
}

/** What is wrong with a `setting_sources` value, or null (absent is fine). */
export function settingSourcesProblem(value) {
  if (value == null) return null;
  if (!Array.isArray(value) || !value.every((v) => SETTING_SOURCES.includes(v))) {
    return 'options.setting_sources must be a list of ' + SETTING_SOURCES.join(', ');
  }
  return null;
}

/**
 * @param {object} deps
 * @param {string} deps.sessionId     The Crow session.
 * @param {string} deps.runnerId      This runner's random id (from its record).
 * @param {object} deps.versions      {bundle, node, sdk, claude} for the welcome.
 * @param {object} deps.journal       `createJournal(...)`.
 * @param {Function} deps.createBridge  bridge.mjs `createCanonicalBridge`.
 * @param {object} [deps.harnesses]   `{[harness]: async () => ({query, components})}`: the
 *                                    harnesses this runner build can start, each loaded only
 *                                    when a `start` names it (crow#1868). The welcome lists
 *                                    them. Without it, Claude alone, from `query` and
 *                                    `components`. A harness that drives its own process
 *                                    (Codex, crow#1870) loads `{createBridge, startProblem}`
 *                                    instead: codex-bridge.mjs.
 * @param {Function} [deps.query]     The SDK's `query`, when `harnesses` isn't given.
 * @param {Function} deps.spawnClaude `spawnClaudeGroup`.
 * @param {Function} [deps.createTracker]  `(pid, marker) => tracker`.
 * @param {Function} deps.killGroup   `(pid, signal) => bool`.
 * @param {Function} [deps.chromeDefault]  `() => bool`: Claude in Chrome when crowd
 *                                    doesn't say (`chromeEnabledByDefault(env)`).
 * @param {Function} [deps.loadHistory]  `({sessionId, conversationId, cwd, env}) =>
 *                                    {events, turnsShown, turnsTotal}`: a conversation's
 *                                    earlier turns (runtime-history.mjs `importHistory`).
 * @param {Function} [deps.readIdle]  `({query, options}) => {init, applied}`: the models
 *                                    and defaults of a session whose Claude Code isn't
 *                                    running (bridge.mjs `readIdleOptions`).
 * @param {object} [deps.components]  `{createServer}` (components.mjs `componentServerFactory`):
 *                                    the `show_component` tool on every query (crow#1638),
 *                                    when `harnesses` isn't given.
 * @param {Function} deps.cleanupFiles  `({keepJournal}) => void`: socket and record.
 * @param {Function} deps.closeServer
 * @param {Function} deps.exit
 */
export function createRunner(deps) {
  const {
    sessionId, runnerId, versions = {}, journal, log = () => {},
    createBridge, query, spawnClaude, createTracker = null, killGroup, components = null,
    env = process.env, pid = process.pid,
    chromeDefault = () => chromeEnabledByDefault(env),
    loadHistory = importHistory,
    readIdle = readIdleOptions,
    now = () => Date.now(), setTimer = setTimeout, clearTimer = clearTimeout,
    cleanupFiles = () => {}, closeServer = () => {}, exit = (code) => process.exit(code),
  } = deps;
  const timeouts = Object.assign({}, DEFAULT_TIMEOUTS, deps.timeouts || {});
  /** The harnesses this runner can start, each loaded only when started. */
  const harnesses = deps.harnesses || { [DEFAULT_HARNESS]: async () => ({ query, components }) };

  let conn = null;
  let lastSeen = now();
  let lastSeq = 0;
  let bridge = null;
  /** A start loading its harness: a second start waits for it. */
  let starting = null;
  let queryOptions = null;
  let sdkSessionId = null;
  /** How the last turn ended: `idle`, or `interrupted`. */
  let lastTurnEnd = 'idle';
  const results = new Map();
  let closing = false;
  let exitWhenIdle = null;
  let capInterrupted = false;
  /** The live `claude`: {child, pid, marker, sawInit, expected, tracker, pollTimer, stderrTail}. */
  let claude = null;
  let waiters = [];
  let orphanTimer = null;
  /**
   * When a task that isn't ambient last ended with no turn open, until a turn opens.
   * Not the translator's `pendingWake`, which names the wake turn's cause: that
   * keeps the first end (the one Claude reads first) for a minute, and is set
   * only after the `task.updated` this runner reacts to has been emitted. Is a
   * wake still due is a question about the latest end, asked as it is emitted.
   */
  let taskEndedAt = null;
  /** Looks again once a task's wake is no longer due. */
  let wakeTimer = null;
  /** Option changes that wait for the running turn to end (crow#1631). */
  let pendingOptions = null;
  /** A change on its way to the live query: `options` waits for it. */
  let applyingOptions = null;
  /** The SDK's `query`, for `readIdle`. */
  let claudeQuery = null;
  /** The last `readIdle`: {key, at, promise}. */
  let idleRead = null;
  /** The permission mode crowd was last told of: the start's, then what Claude Code reports. */
  let reportedMode = null;
  /** The mode Claude Code reported last (init and status frames). */
  let seenMode = null;
  /**
   * The started harness's own bridge, when it brings one (Codex, crow#1870):
   * `{name, startProblem}`. Null for Claude, whose bridge is the canonical one.
   */
  let own = null;

  // The canonical bridge's translator owns the turn: it opens one when Claude
  // Code runs a message (a steer it runs as the next turn included) and
  // closes it with Claude Code's result, so its state is the turn's.
  const busy = () => !!(bridge && bridge.translator.openTurnId);
  /**
   * The live tasks that aren't housekeeping (crow#1696): a background command,
   * Monitor, subagent or workflow outlives its turn, and ending the query
   * ends it. Ambient ones never hold the runner.
   */
  const liveTaskIds = () => (bridge ? bridge.translator.liveTasks.filter((t) => !t.ambient).map((t) => t.task_id) : []);
  /** When a task ended with no turn open, while the turn Claude Code wakes the agent with may still come, else null. */
  const wakeDueSince = () => (taskEndedAt != null && now() - taskEndedAt < timeouts.taskWake ? taskEndedAt : null);
  /**
   * Nothing running, asked or waiting to run: what `shutdown {when: "idle"}`
   * and the orphan exit wait for. A task still running keeps the runner, and
   * one that just ended keeps it a moment longer, for the turn that reads it.
   */
  const idle = () => !busy() && !(bridge && (bridge.pendingCount || bridge.waitingMessages))
    && liveTaskIds().length === 0 && wakeDueSince() == null;
  /** not_started | idle | running | interrupted */
  const turnState = () => (!bridge ? 'not_started' : busy() ? 'running' : lastTurnEnd);

  function send(frame) {
    if (!conn) return;
    try { conn.send(frame); } catch (e) { log('send failed: ' + (e && e.message)); }
  }

  // --- Waiting on state -----------------------------------------------------

  function wake() {
    for (const w of waiters.slice()) {
      if (w.pred()) {
        clearTimer(w.timer);
        waiters = waiters.filter((x) => x !== w);
        w.resolve(true);
      }
    }
  }

  /** True once `pred()` holds, false after `ms`. */
  function waitFor(pred, ms) {
    if (pred()) return Promise.resolve(true);
    return new Promise((resolve) => {
      const w = { pred, resolve };
      w.timer = setTimer(() => {
        waiters = waiters.filter((x) => x !== w);
        resolve(false);
      }, ms);
      waiters.push(w);
    });
  }

  function settles(promise, ms) {
    if (!promise) return Promise.resolve(true);
    let settled = false;
    promise.then(() => { settled = true; wake(); }, () => { settled = true; wake(); });
    return waitFor(() => settled, ms);
  }

  // --- Events -----------------------------------------------------------------

  function at() { return new Date(now()).toISOString(); }

  /** An event before any bridge exists, in the contract's envelope. */
  function runnerEvent(type, payload) {
    return { v: CONTRACT_VERSION, session_id: sessionId, at: at(), type, payload };
  }

  /** A notice the runner makes, through the translator so it carries the open turn. */
  function notice(level, code, text, data) {
    if (bridge) bridge.translator.notice(level, code, text, data === undefined ? {} : { data });
    else publish(runnerEvent('notice', data === undefined ? { level, code, text } : { level, code, text, data }));
  }

  /** Number, journal, then send one event. */
  function publish(event) {
    const seq = ++lastSeq;
    if (event && typeof event === 'object' && event.v != null && typeof event.type === 'string') {
      event.runner_seq = seq;
    }
    const entry = { runner_seq: seq, event_id: `${runnerId}:${seq}`, event };
    const { overCap } = journal.append(entry);
    send(Object.assign({ type: 'event' }, entry));
    if (overCap && !capInterrupted && busy()) {
      capInterrupted = true;
      const mib = Math.round(journal.liveBytes / (1024 * 1024));
      log(`journal at ${mib} MiB unacked; interrupting the turn`);
      notice('error', 'journal_full',
        `crowd hasn't stored the last ${mib} MiB of this session's events, so the turn was interrupted before any more could pile up.`);
      interrupt();
      stopChattyTasks();
    }
  }

  /**
   * The journal cap's interrupt spares background subagents and workflows
   * (`perTaskStopAffordance`, crow#1698), and they go on adding events of
   * their own, so it stops them too: what the interrupt stopped before that
   * declaration. Background commands and Monitors outlived it then as now;
   * they add only their task's events.
   */
  function stopChattyTasks() {
    if (!bridge || typeof bridge.stopTask !== 'function') return;
    for (const t of bridge.translator.liveTasks) {
      if (t.ambient || (t.kind !== 'subagent' && t.kind !== 'workflow')) continue;
      bridge.stopTask(t.task_id, { timeoutMs: timeouts.stopTask }).catch(() => {});
    }
  }

  /** What the welcome reports and the polling follows: the conversation and the turn. */
  function observe(e) {
    if (!e || typeof e !== 'object') return;
    const p = e.payload && typeof e.payload === 'object' ? e.payload : {};
    switch (e.type) {
      case 'session.started':
        if (p.conversation_id) sdkSessionId = p.conversation_id;
        if (claude) claude.sawInit = true;
        break;
      case 'turn.started':
        taskEndedAt = null;
        startPolling();
        break;
      case 'task.updated':
        // Claude Code wakes the agent to read a task's end. One that ended
        // with its process (`interrupted`) wakes nothing.
        if (!busy() && p.ambient !== true && !['running', 'interrupted'].includes(p.status)) taskEndedAt = now();
        break;
      case 'turn.completed':
        lastTurnEnd = p.status === 'interrupted' ? 'interrupted' : 'idle';
        capInterrupted = false;
        stopPolling();
        applyPendingOptions();
        break;
      default:
        break;
    }
    maybeExitWhenIdle();
  }

  function onBridgeEvent(event) {
    publish(event);
    observe(event);
    wake();
  }

  /**
   * Tell crowd when Claude Code reports a permission mode other than the one
   * crowd last heard of: a model without auto mode moves a session in auto to
   * default, and accepting a plan leaves plan mode. crowd keeps it as the
   * session's mode, so the composer's picker shows what is in effect.
   */
  function reportMode() {
    const mode = bridge && bridge.translator.permissionMode;
    // Only a new report counts: the translator keeps the last one it saw.
    if (!mode || mode === seenMode) return;
    seenMode = mode;
    if (mode === reportedMode) return;
    modeChanged(mode);
  }

  function modeChanged(mode) {
    const was = reportedMode;
    reportedMode = mode;
    notice('info', 'permission_mode', `Permission mode is now ${MODE_LABELS[mode] || mode}.`,
      was ? { permission_mode: mode, previous: was } : { permission_mode: mode });
  }

  function maybeExitWhenIdle() {
    if (!exitWhenIdle || closing) return;
    if (idle()) {
      const reason = exitWhenIdle;
      exitWhenIdle = null;
      shutdown(reason, 'now');
      return;
    }
    recheckAfterWake();
  }

  /** A wake that never comes doesn't hold a waiting shutdown: look again when it is no longer due. */
  function recheckAfterWake() {
    const since = wakeDueSince();
    if (since == null || wakeTimer) return;
    wakeTimer = setTimer(() => { wakeTimer = null; maybeExitWhenIdle(); }, since + timeouts.taskWake - now());
  }

  // --- claude -----------------------------------------------------------------

  function spawnClaudeCodeProcess(spawnOptions) {
    const rec = {
      pid: null, sawInit: false, expected: false, tracker: null, pollTimer: null, stderrTail: '',
      // Started while the operator typed (`warm`), for no message yet.
      ahead: !!(bridge && bridge.startingAhead),
    };
    const { child, marker } = spawnClaude(spawnOptions, {
      onStderr: (text) => {
        rec.stderrTail = (rec.stderrTail + text).slice(-2000);
        log('claude: ' + String(text).trimEnd());
      },
      onExit: (code, signal) => claudeExited(rec, code, signal),
    });
    rec.child = child;
    rec.pid = child.pid;
    rec.marker = marker;
    rec.tracker = createTracker && child.pid ? createTracker(child.pid, marker) : null;
    claude = rec;
    // The executable says which `claude` ran: a terminal's wrapper script
    // earlier on PATH is how crow#1797 hid.
    log(`claude started (pid ${child.pid}, ${spawnOptions.command})`);
    if (busy()) startPolling();
    return child;
  }

  function claudeExited(rec, code, signal) {
    rec.exited = true;
    if (rec.pollTimer) { clearTimer(rec.pollTimer); rec.pollTimer = null; }
    if (claude === rec) claude = null;
    log(`claude exited (${code != null ? 'status ' + code : signal})`);
    if (rec.tracker) {
      rec.tracker.cleanup().then((pids) => {
        if (pids.length) log(`killed ${pids.length} process(es) claude left behind: ${pids.join(', ')}`);
      }, () => {});
    }
    if (!rec.sawInit && rec.ahead) {
      // Nobody waited for it. A message starts another, which says so if it
      // can't start either.
      log('claude was started ahead of a message and ended before the conversation started');
    } else if (!rec.sawInit && !rec.expected && !closing) {
      const tail = rec.stderrTail.trim().split('\n').slice(-3).join(' ').slice(0, 500);
      notice('error', 'claude_start_failed',
        `Claude Code exited (${code != null ? 'status ' + code : signal}) before the conversation started.`
        + (tail ? ' ' + tail : ''));
    }
    wake();
  }

  function startPolling() {
    const rec = claude;
    if (!rec || !rec.tracker || rec.pollTimer) return;
    const tick = () => {
      rec.tracker.poll().catch(() => {}).then(() => {
        if (rec.pollTimer) rec.pollTimer = setTimer(tick, timeouts.descendantPoll);
      });
    };
    rec.pollTimer = setTimer(tick, 0);
  }

  function stopPolling() {
    const rec = claude;
    if (!rec || !rec.pollTimer) return;
    clearTimer(rec.pollTimer);
    rec.pollTimer = null;
    // One last look: anything the turn started is recorded before it settles.
    if (rec.tracker) rec.tracker.poll().catch(() => {});
  }

  // --- Commands -----------------------------------------------------------------

  const ok = (extra) => Object.assign({ ok: true }, extra);
  const fail = (error) => ({ ok: false, error });

  /**
   * Start the session's harness (crow#1868). `harness` is one the welcome
   * lists, Claude when absent; `binary` is its executable, and `claude`,
   * the name an older crowd sends, is read as Claude's. Only the harness
   * started is loaded: a runner that never starts Claude never loads the
   * Agent SDK. A second start while the first loads gets its answer.
   */
  function start(frame) {
    if (bridge) return ok({ already_started: true });
    if (starting) return starting.then((r) => (r.ok ? ok({ already_started: true }) : r));
    const pending = startHarness(frame);
    starting = pending;
    pending.finally(() => { if (starting === pending) starting = null; }).catch(() => {});
    return pending;
  }

  async function startHarness(frame) {
    const o = frame.options && typeof frame.options === 'object' ? frame.options : {};
    const harness = o.harness == null ? DEFAULT_HARNESS : o.harness;
    if (typeof harness !== 'string' || !harness) return fail('options.harness must name a harness');
    if (!Object.hasOwn(harnesses, harness)) {
      return fail(`this runner can't start ${harness}: it runs ${Object.keys(harnesses).join(', ')}`);
    }
    for (const key of ['binary', 'claude']) {
      if (o[key] != null && (typeof o[key] !== 'string' || !o[key])) return fail(`options.${key} must be a path`);
    }
    if (o.claude != null && harness !== 'claude') return fail(`options.claude is Claude Code's path; ${harness} takes options.binary`);
    if (o.binary != null && o.claude != null && o.binary !== o.claude) {
      return fail('options.binary and options.claude name different executables');
    }
    const binary = o.binary ?? o.claude;
    if (typeof o.cwd !== 'string' || !o.cwd || !binary) {
      return fail('options.cwd and options.binary are required');
    }
    if (o.permission_mode != null && !PERMISSION_MODES.includes(o.permission_mode)) {
      return fail('unknown permission_mode ' + o.permission_mode);
    }
    const sourcesProblem = settingSourcesProblem(o.setting_sources);
    if (sourcesProblem) return fail(sourcesProblem);
    if (o.settings != null && (typeof o.settings !== 'object' || Array.isArray(o.settings))) {
      return fail('options.settings must be an object');
    }
    const extra = o.additional_directories;
    if (extra != null && (!Array.isArray(extra) || !extra.every((d) => typeof d === 'string' && d))) {
      return fail('options.additional_directories must be a list of folders');
    }
    if (o.chrome != null && typeof o.chrome !== 'boolean') return fail('options.chrome must be true or false');
    if (o.import_history != null && typeof o.import_history !== 'boolean') {
      return fail('options.import_history must be true or false');
    }
    if (o.prompt_suggestions != null && typeof o.prompt_suggestions !== 'boolean') {
      return fail('options.prompt_suggestions must be true or false');
    }
    if (o.skills_plugin != null && (typeof o.skills_plugin !== 'string' || !isAbsolute(o.skills_plugin))) {
      return fail('options.skills_plugin must be an absolute folder');
    }
    let sdk;
    try {
      sdk = await harnesses[harness]();
    } catch (e) {
      const why = oneLine(String((e && e.message) || e), 300);
      log(`couldn't load ${harness}: ${why}`);
      return fail(`couldn't load the ${harness} harness: ${why}`);
    }
    // A shutdown that came while it loaded wins.
    if (closing) return fail('the runner is shutting down');
    if (sdk && typeof sdk.createBridge === 'function') return startOwnBridge(harness, o, binary, sdk);
    if (o.effort != null && !EFFORT_LEVELS.includes(o.effort)) return fail('unknown effort ' + o.effort);
    if (o.gateway != null) return fail(`options.gateway is Codex's; ${harness} takes its gateway from its settings`);
    if (o.mcp_servers != null) return fail(`options.mcp_servers is Codex's; ${harness} takes its MCP servers from its settings`);
    if (o.exclude_env != null) return fail(`options.exclude_env is Codex's; ${harness} doesn't take it`);
    if (o.writable_roots != null) return fail(`options.writable_roots is Codex's; ${harness} takes options.additional_directories`);
    if (o.review_isolation != null) return fail(`options.review_isolation is Codex's; ${harness} takes options.setting_sources`);
    if (o.run_without_asking != null) return fail(`options.run_without_asking is OpenCode's; ${harness} takes options.permission_mode`);
    // Claude in Chrome: crowd's choice when it makes one (a review is always
    // off), else what the operator's terminal `claude` does, the global
    // config's "Enabled by default".
    const chrome = typeof o.chrome === 'boolean' ? o.chrome : chromeDefault();
    queryOptions = runnerQueryOptions({
      cwd: o.cwd, claude: binary, resume: typeof o.resume === 'string' ? o.resume : null,
      permissionMode: o.permission_mode, model: typeof o.model === 'string' && o.model ? o.model : null,
      effort: o.effort || null, additionalDirectories: extra || null, env, spawnClaudeCodeProcess,
      settingSources: o.setting_sources == null ? null : o.setting_sources,
      settings: o.settings == null ? null : o.settings,
      chrome,
      // As sent (checked above); `runnerQueryOptions` owns the default.
      promptSuggestions: o.prompt_suggestions,
      skillsPlugin: o.skills_plugin || null,
    });
    reportedMode = queryOptions.permissionMode;
    claudeQuery = sdk.query;
    bridge = createBridge({
      query: sdk.query, emit: onBridgeEvent, sessionId, options: queryOptions, sdkVersion: versions.sdk || null,
      clock: { now, setTimeout: setTimer, clearTimeout: clearTimer },
      onPermissionMode: () => reportMode(),
      components: sdk.components || null,
    });
    if (o.resume) sdkSessionId = o.resume;
    // The sources only, never `settings`: it names the session's hooks.
    const sources = o.setting_sources == null ? '' : ', settings from ' + (o.setting_sources.join(' ') || 'nowhere');
    log(`started ${harness} in ${o.cwd} (${queryOptions.permissionMode}${o.resume ? ', resuming ' + o.resume : ''}${sources}`
      + `${chrome ? ', Claude in Chrome on' : ''})`);
    if (o.import_history === true && typeof o.resume === 'string' && o.resume) importEarlierTurns(o.cwd, o.resume);
    // The sources the query loads, so crowd can tell a runner that applies a
    // review's from an older one that would ignore them (crow#1635).
    return ok({ harness, setting_sources: queryOptions.settingSources });
  }

  /**
   * Start a harness that drives its own process (Codex, crow#1870). It checks
   * its own options; the start answers once the harness has loaded the
   * conversation, so one that can't start or resume fails the start with its
   * reason, and crowd stops the runner. Its process dying on its own later
   * ends the session as crashed (`crashed`); dying, or the runner starting to
   * stop, while the earlier turns are read fails the start as a failed load
   * does (crow#1874).
   */
  async function startOwnBridge(harness, o, binary, sdk) {
    const startProblem = typeof sdk.startProblem === 'function' ? sdk.startProblem : () => null;
    const problem = startProblem(o, env);
    if (problem) return fail(problem);
    const name = HARNESS_NAMES[harness] || harness;
    const importing = o.import_history === true && typeof o.resume === 'string' && !!o.resume;
    // With an import, what the bridge sends while it loads (session.started,
    // its warnings) waits for the earlier turns (crow#1874): those are older,
    // and an event stream's `at` never goes back. Claude's go out before its
    // session.started too.
    let held = importing ? [] : null;
    const release = () => {
      const waiting = held || [];
      held = null;
      for (const event of waiting) onBridgeEvent(event);
    };
    // Until the start answers, Codex dying ends the start, not the session:
    // it fails, as a load that failed does, so crowd stops the runner and a
    // switch rolls back to the terminal. It can die then only while the
    // earlier turns are read: the bridge reports an exit once it has loaded.
    let answered = false;
    let diedStarting = null;
    const b = sdk.createBridge({
      sessionId, env, log,
      emit: (event) => {
        // A shutdown during the import sends what waited first, then its end.
        if (held && closing) release();
        if (held) held.push(event); else onBridgeEvent(event);
      },
      clock: { now, setTimeout: setTimer, clearTimeout: clearTimer },
      crowVersion: versions.bundle || null,
      options: {
        cwd: o.cwd, binary, resume: typeof o.resume === 'string' && o.resume ? o.resume : null,
        permissionMode: o.permission_mode || 'default',
        model: typeof o.model === 'string' && o.model ? o.model : null, effort: o.effort || null,
        gateway: o.gateway || null, excludeEnv: o.exclude_env || [], mcpServers: o.mcp_servers || null,
        writableRoots: o.writable_roots || [], reviewIsolation: o.review_isolation === true,
        runWithoutAsking: o.run_without_asking === true, skillsPlugin: o.skills_plugin || null,
        // An ACP agent gives its earlier turns only while it opens the session (acp-history.mjs).
        importHistory: importing,
      },
      // Only an ACP agent leaves a mode by itself, once its session is open.
      onPermissionMode: (mode) => { if (bridge === b) modeChanged(mode); },
      onFatal: (why) => {
        if (!answered) { diedStarting = why; return; }
        release();
        crashed(name, why);
      },
    });
    try {
      await b.load();
    } catch (e) {
      const why = oneLine(String((e && e.message) || e), 1000);
      log(`couldn't start ${harness}: ${why}`);
      release();
      b.close();
      return fail(`${name} didn't start: ${why}`);
    }
    if (closing) {
      release();
      b.close();
      return fail('the runner is shutting down');
    }
    bridge = b;
    own = { name, startProblem, gateway: o.gateway || undefined };
    reportedMode = b.permissionMode;
    if (o.resume) sdkSessionId = o.resume;
    log(`started ${harness} in ${o.cwd} (${b.permissionMode}${o.resume ? ', resuming ' + o.resume : ''}`
      + `${o.gateway ? ', through the gateway' : ''}${b.reviewIsolation ? ', clone config kept out' : ''})`);
    // A harness Crow doesn't read back (OpenCode) says so, as a failed read does.
    const canImport = typeof b.importHistory === 'function';
    const read = importing ? (canImport ? await readOwnHistory(b) : { error: `Crow doesn't read ${name}'s earlier turns` }) : null;
    if (diedStarting || closing) {
      // What was read is dropped: it would follow the session's end, and an
      // empty store has the next start read it again.
      if (read && read.history) log(`dropped ${read.history.events.length} earlier events: the start failed`);
      bridge = null;
      own = null;
      release();
      b.close();
      if (closing) return fail('the runner is shutting down');
      log(`couldn't start ${harness}: ${diedStarting}`);
      return fail(`${name} didn't start: ${diedStarting}`);
    }
    if (read) publishOwnHistory(read, name, release);
    release();
    reportOwnMode(o.permission_mode);
    answered = true;
    // A review's isolation, as applied, so crowd can tell a runner that keeps
    // the clone's config out from an older one that would load it (crow#1875).
    return ok(b.reviewIsolation ? { harness, review_isolation: true } : { harness });
  }

  /**
   * A harness with its own bridge reads the conversation's earlier turns
   * back itself (Codex: `thread/turns/list`, crow#1874). Returns
   * `{history}`, or `{error}` when they can't be read.
   */
  async function readOwnHistory(b) {
    try {
      return { history: await b.importHistory() };
    } catch (e) {
      return { error: oneLine(String((e && e.message) || e), 300) };
    }
  }

  /**
   * The earlier turns go out before the start's result, as Claude's do
   * (importEarlierTurns), and before what the bridge sent while it loaded
   * (`release` sends that). A read that failed leaves the thread loaded and
   * says so in a notice, after the load's events: the conversation goes on,
   * only its earlier turns aren't drawn.
   */
  function publishOwnHistory({ history, error }, name, release) {
    if (!history) {
      log(`earlier turns not imported: ${error}`);
      release();
      notice('warning', 'history_unavailable',
        `The conversation's earlier turns couldn't be read from ${name}, so they aren't shown here.`, { error });
      return;
    }
    for (const event of history.events) publish(event);
    release();
    const total = history.turnsTotal === null ? 'more' : history.turnsTotal;
    log(`imported ${history.turnsShown} of ${total} earlier turns (${history.events.length} events)`);
  }

  /**
   * The harness's own process died, or stopped answering, with nobody asking
   * it to (its bridge has failed the open turn, naming why). The session ends
   * as crashed and the runner exits non-zero, so crowd's crash handling
   * applies: the crash-loop count, and restart recovery.
   */
  function crashed(name, why) {
    if (closing) return;
    log(`${name} crashed: ${why}`);
    shutdown('crashed', 'now');
  }

  /**
   * The conversation's earlier turns, which crowd's store doesn't hold yet (a
   * session switched from the terminal, crow#1686): read from its transcript
   * and sent ahead of anything live, as finished turns. They don't change the
   * runner's turn state: nothing runs. A transcript that can't be read leaves
   * a notice, and the session starts anyway. One in a format the import no
   * longer reads gets its own code, `transcript_format`, so a Claude Code
   * update that changed it shows up as that, not as a thinner timeline.
   */
  function importEarlierTurns(cwd, conversationId) {
    let history;
    try {
      history = loadHistory({ sessionId, conversationId, cwd, env });
    } catch (e) {
      const why = oneLine(String((e && e.message) || e), 300);
      log(`earlier turns not imported: ${why}`);
      if (e && e.code === TRANSCRIPT_FORMAT_CODE) {
        notice('warning', TRANSCRIPT_FORMAT_CODE,
          "Claude Code's transcript of this conversation is in a format Crow doesn't read, so its earlier turns aren't shown here. A Claude Code update may have changed it.",
          { error: why });
      } else {
        notice('warning', 'history_unavailable',
          "The conversation's earlier turns couldn't be read from Claude Code's transcript, so they aren't shown here.",
          { error: why });
      }
      return;
    }
    for (const event of history.events) publish(event);
    log(`imported ${history.turnsShown} of ${history.turnsTotal} earlier turns (${history.events.length} events)`);
  }

  /**
   * One message. Its `command_id` is its SDK uuid. With a turn running,
   * `start` and `queue` wait in Claude Code's queue and run as the next turn;
   * `steer` joins the running turn. Sent while a killed or closed query is
   * still ending, it waits and goes to the next query (the bridge holds it).
   */
  function message(frame) {
    if (!bridge) return fail('the runner has not been started');
    if (closing || exitWhenIdle) return fail('the runner is shutting down');
    const problem = bridge.handle({
      op: 'message', command_id: frame.command_id,
      content: frame.content !== undefined ? frame.content : frame.text,
      mode: frame.mode === undefined ? 'start' : frame.mode,
      attachments: frame.attachments,
    });
    return problem ? fail(problem) : ok();
  }

  function respond(frame) {
    if (!bridge) return fail('the runner has not been started');
    const problem = bridge.handle({
      op: 'respond', request_id: frame.request_id, decision: frame.decision,
      feedback: frame.feedback, answers: frame.answers,
    });
    return problem ? fail(problem) : ok();
  }

  /**
   * The SDK's interrupt, for the open turn. The bridge escalates one the turn
   * ignores: it closes the query after 10 s, then reports Claude unresponsive
   * 10 s later, which leaves Force stop to the operator.
   */
  function interrupt() {
    // Codex's bridge also takes one for a message whose turn Codex hasn't named yet.
    if (!busy() && !(bridge && bridge.starting)) return ok({ idle: true });
    const problem = bridge.handle({ op: 'interrupt' });
    return problem ? fail(problem) : ok();
  }

  /**
   * Kill `claude`'s whole group now. Its query ends with it: the open turn
   * closes as interrupted and its requests as cancelled. The runner stays for
   * the next message, which waits for that end and resumes by id.
   */
  function forceStop() {
    if (own) {
      // Its bridge kills the process now and ends the turn; the next message starts another.
      const killed = bridge.forceStop();
      notice('warning', 'force_stopped',
        `Force stopped: ${own.name} was killed and its open requests were cancelled. The next message resumes the conversation.`);
      return ok({ killed });
    }
    const rec = claude;
    if (bridge) {
      bridge.translator.interruptRequested();
      bridge.holdUntilQueryEnds();
    }
    if (rec) {
      rec.expected = true;
      killGroup(rec.pid, 'SIGTERM');
      setTimer(() => { if (!rec.exited) killGroup(rec.pid, 'SIGKILL'); }, timeouts.forceKill);
    }
    notice('warning', 'force_stopped',
      'Force stopped: Claude Code was killed and its open requests were cancelled. The next message resumes the conversation.');
    return ok({ killed: !!rec });
  }

  /**
   * Stop one task (`task_id`), or every live task that isn't housekeeping
   * (`all`), with the SDK's `stopTask` (crow#1697). Nothing else stops: the
   * turn runs on, and Claude Code is never restarted for it. Answers once
   * each task has ended or its wait ran out; `stopped` false says why.
   */
  async function stopTask(frame) {
    if (!bridge) return fail('the runner has not been started');
    const hasId = frame.task_id !== undefined && frame.task_id !== null;
    if (hasId && (typeof frame.task_id !== 'string' || !frame.task_id)) return fail('task_id must be a task id');
    if (frame.all !== undefined && typeof frame.all !== 'boolean') return fail('all must be true or false');
    if (hasId === (frame.all === true)) return fail('stop_task takes a task_id or all: true');
    const opts = { timeoutMs: timeouts.stopTask };
    if (!hasId) {
      const tasks = await bridge.stopAllTasks(opts);
      if (tasks.length) log(`stopped ${tasks.filter((t) => t.stopped).length} of ${tasks.length} task(s)`);
      return ok({ all: true, stopped: tasks.every((t) => t.stopped), tasks });
    }
    const answer = await bridge.stopTask(frame.task_id, opts);
    log(`stop of task ${frame.task_id}: ${answer.stopped ? 'stopped' : answer.reason}`);
    return ok(answer);
  }

  /**
   * Change the model, effort or permission mode (crow#1631). The next query
   * starts with them. The live one gets them now when no turn runs, else
   * when the running turn ends (`applied: "after_turn"`), so a turn never
   * changes model or mode halfway.
   */
  async function setOptions(frame) {
    if (!bridge) return fail('the runner has not been started');
    const o = frame.options && typeof frame.options === 'object' ? frame.options : {};
    if (o.permission_mode != null && !PERMISSION_MODES.includes(o.permission_mode)) {
      return fail('unknown permission_mode ' + o.permission_mode);
    }
    if (o.ultracode != null && typeof o.ultracode !== 'boolean') return fail('options.ultracode must be true or false');
    if (own) return o.ultracode == null ? setOwnOptions(o) : fail("options.ultracode is Claude Code's");
    if (o.effort != null && !EFFORT_LEVELS.includes(o.effort)) return fail('unknown effort ' + o.effort);
    const change = {};
    if (o.permission_mode) change.permission_mode = o.permission_mode;
    // A model or effort; null puts it back to Claude Code's default.
    if (o.model === null || (typeof o.model === 'string' && o.model)) change.model = o.model;
    if (o.effort === null || o.effort) change.effort = o.effort;
    // Claude Code's own rule: the session's, never saved. So it lasts as long as this runner.
    if (typeof o.ultracode === 'boolean') change.ultracode = o.ultracode;
    // For the next query (after a close or a crash) …
    if (change.permission_mode) queryOptions.permissionMode = change.permission_mode;
    for (const [key, value] of [['model', change.model], ['effort', change.effort]]) {
      if (!(key in change)) continue;
      if (value) queryOptions[key] = value;
      else delete queryOptions[key];
    }
    if ('ultracode' in change) {
      const { ultracode: _, ...settings } = queryOptions.settings || {};
      if (change.ultracode) settings.ultracode = true;
      if (Object.keys(settings).length) queryOptions.settings = settings;
      else delete queryOptions.settings;
    }
    // … and for the live one, now or once the turn ends. crowd keeps the
    // mode asked for from here on; it hears again only of another one.
    if (busy()) {
      pendingOptions = Object.assign(pendingOptions || {}, change);
      if (change.permission_mode) reportedMode = change.permission_mode;
      return ok({ applied: 'after_turn' });
    }
    return applyLive(change);
  }

  /**
   * A harness with its own bridge takes a change on its next turn: Codex's
   * every `turn/start` carries the mode, model and effort (ADR 0042), so a
   * running turn keeps what it started with.
   */
  function setOwnOptions(o) {
    const problem = own.startProblem({ effort: o.effort == null ? undefined : o.effort, model: o.model == null ? undefined : o.model, gateway: own.gateway,
      run_without_asking: o.run_without_asking == null ? undefined : o.run_without_asking }, env);
    if (problem) return fail(problem);
    const change = {};
    if (o.permission_mode) change.permission_mode = o.permission_mode;
    if (o.model === null || (typeof o.model === 'string' && o.model)) change.model = o.model;
    if (o.effort === null || o.effort) change.effort = o.effort;
    if (o.run_without_asking != null) change.run_without_asking = o.run_without_asking;
    bridge.setOptions(change);
    if (change.permission_mode) {
      reportedMode = bridge.permissionMode;
      reportOwnMode(change.permission_mode);
    } else if (bridge.permissionMode !== reportedMode) modeChanged(bridge.permissionMode); // the choice behind `auto` was taken back
    return ok({ applied: busy() ? 'after_turn' : 'now' });
  }

  /**
   * Tell crowd when a harness with its own bridge runs in another mode than
   * the one asked for: OpenCode's `auto` needs the operator's choice
   * (crow#2039), and Grok Build has no such mode (crow#2042).
   */
  function reportOwnMode(asked) {
    const mode = bridge.permissionMode;
    if (!asked || mode === asked) return;
    const label = MODE_LABELS[asked] || asked;
    const reason = typeof bridge.hasMode === 'function' && !bridge.hasMode(asked) ? `Crow can't run ${own.name} in ${label} mode.`
      : `${own.name} has no sandbox, so ${label} is off unless you choose it for its jobs or Managers in Settings.`;
    notice('info', 'permission_mode', `${reason} This session's permission mode is ${MODE_LABELS[mode] || mode}.`,
      { permission_mode: mode, previous: asked });
  }

  /** Apply a change to the live query (`applyChange`), which `options` waits for. */
  function applyLive(change, opts) {
    const applying = applyChange(change, opts);
    applyingOptions = applying;
    return applying.finally(() => { if (applyingOptions === applying) applyingOptions = null; });
  }

  function ultracodeAsked() {
    return !!(queryOptions.settings && queryOptions.settings.ultracode === true);
  }

  /** Model first (it decides the effort levels and auto mode), then effort, then mode. */
  async function applyChange(change, { report = false } = {}) {
    const q = bridge && bridge.query;
    // The model Claude Code reported last was the old one.
    const modelChanged = () => { if (bridge && 'model' in change) bridge.translator.forgetModel(); };
    if (!q) {
      modelChanged();
      return ok({ applied: 'next_query' });
    }
    let mode = null;
    try {
      // No model is Claude Code's default model; a null effort level, the
      // model's default effort.
      if ('model' in change && typeof q.setModel === 'function') await q.setModel(change.model || undefined);
      modelChanged();
      const flags = {};
      if ('effort' in change) flags.effortLevel = change.effort || null;
      if ('ultracode' in change) flags.ultracode = change.ultracode;
      // Another effort level sent alone turns ultracode off: send both to keep it.
      else if ('effort' in change && ultracodeAsked()) flags.ultracode = true;
      if (Object.keys(flags).length && typeof q.applyFlagSettings === 'function') await q.applyFlagSettings(flags);
      if (change.permission_mode && typeof q.setPermissionMode === 'function') {
        const answer = await q.setPermissionMode(change.permission_mode);
        mode = answer && typeof answer.mode === 'string' ? answer.mode : change.permission_mode;
      }
    } catch (e) {
      return fail('Claude Code refused the change: ' + ((e && e.message) || e));
    }
    const result = { applied: 'now' };
    if (mode) {
      // What Claude Code says is in effect, which may not be what was asked.
      result.permission_mode = mode;
      if (mode !== change.permission_mode) queryOptions.permissionMode = mode;
      if (report && mode !== change.permission_mode) modeChanged(mode);
      else reportedMode = mode;
    }
    return ok(result);
  }

  /**
   * The turn ended: apply what `set_options` held back. crowd already keeps
   * the mode it asked for, so it hears only of a mode other than that one.
   */
  function applyPendingOptions() {
    if (!pendingOptions) return;
    const change = pendingOptions;
    pendingOptions = null;
    applyLive(change, { report: true }).then((r) => {
      if (!r.ok) notice('warning', 'options_failed', `The model, effort or permission mode change didn't apply: ${r.error}`);
    });
  }

  /**
   * The models Claude Code offers, and the options the session runs with: the
   * model and effort chosen, else the ones Claude Code says are in effect, so
   * the composer can name the default. Read from the live query. With none
   * running, an isolated one reads them (`readIdle`): opening a session's
   * view must not start its hooks and MCP servers before anything is sent.
   */
  async function options() {
    if (!bridge) return fail('the runner has not been started');
    if (own) {
      const inEffect = typeof bridge.optionsInEffect === 'function' ? await bridge.optionsInEffect() : bridge;
      return ok({
        models: [], model: inEffect.model || null, effort: inEffect.effort || null,
        permission_mode: reportedMode || bridge.permissionMode, defaults: true,
      });
    }
    if (applyingOptions) await applyingOptions;
    let read;
    try {
      read = bridge.query ? await readLiveOptions() : await readIdleOnce();
    } catch (e) {
      return fail('Claude Code did not report its models: ' + ((e && e.message) || e));
    }
    // A change waiting for the turn to end isn't in effect yet, so what is
    // in effect isn't what the session will run with: leave it unnamed.
    const waits = pendingOptions || {};
    const applied = read.applied || {};
    return ok({
      models: modelCatalog(read.init),
      model: queryOptions.model || ('model' in waits ? null : applied.model || bridge.translator.model) || null,
      effort: queryOptions.effort || ('model' in waits || 'effort' in waits ? null : applied.effort) || null,
      permission_mode: reportedMode || queryOptions.permissionMode,
      // Null when this Claude Code doesn't say: nothing offers it then. A
      // model without it, or workflows turned off, leaves it false.
      ultracode: typeof applied.ultracode !== 'boolean' ? null : 'ultracode' in waits ? waits.ultracode : applied.ultracode,
      defaults: true,
    });
  }

  async function readLiveOptions() {
    const live = bridge.query;
    const init = await new Promise((resolve, reject) => {
      const timer = setTimer(() => reject(new Error(`no answer in ${Math.round(timeouts.initInfo / 1000)} s`)), timeouts.initInfo);
      bridge.initializationResult({ start: false }).then(
        (r) => { clearTimer(timer); resolve(r); },
        (e) => { clearTimer(timer); reject(e); });
    });
    return { init, applied: await appliedOptions(live) };
  }

  /** `readIdle`, once for a model and effort until it is `idleOptions` old. */
  function readIdleOnce() {
    if (closing) return Promise.reject(new Error('the runner is shutting down'));
    const key = JSON.stringify([queryOptions.model || null, queryOptions.effort || null, ultracodeAsked()]);
    if (idleRead && idleRead.key === key && now() - idleRead.at < timeouts.idleOptions) return idleRead.promise;
    const read = { key, at: now(), promise: Promise.resolve().then(() => readIdle({ query: claudeQuery, options: queryOptions })) };
    idleRead = read;
    // A failed read is tried again next time.
    read.promise.catch(() => { if (idleRead === read) idleRead = null; });
    return read.promise;
  }

  /**
   * The operator is typing a message: start Claude Code now, so its start-up
   * (its settings, hooks, MCP servers and the conversation it resumes) runs
   * while they type instead of after they press Send. Nothing goes to the
   * model, and a start that fails is only logged. crowd asks for it only in a
   * session it parked, whose hooks and MCP servers have run before; opening a
   * view still starts nothing (`options`). A harness with its own bridge
   * started its process, and loaded the conversation, at `start`.
   */
  function warm() {
    if (!bridge) return fail('the runner has not been started');
    if (closing || exitWhenIdle) return fail('the runner is shutting down');
    if (typeof bridge.warm === 'function') bridge.warm();
    return ok();
  }

  function apply(frame) {
    switch (frame.type) {
      case 'start': return start(frame);
      case 'warm': return warm();
      case 'message': return message(frame);
      case 'respond': return respond(frame);
      case 'interrupt': return interrupt();
      case 'force_stop': return forceStop();
      case 'stop_task': return stopTask(frame);
      case 'set_options': return setOptions(frame);
      case 'options': return options();
      case 'shutdown':
        // `command` starts it once the answer is out: it takes seconds.
        return ok();
      default: return fail('unknown command ' + frame.type);
    }
  }

  function command(frame) {
    const id = frame.command_id;
    const stop = () => shutdown(frame.reason || 'stopped', frame.when === 'idle' ? 'idle' : 'now');
    if (typeof id !== 'string' || !id) {
      // Shutdown may come without an id; every other command needs one.
      if (frame.type === 'shutdown') stop();
      else log('dropped a command without command_id: ' + frame.type);
      return;
    }
    let answer = results.get(id);
    if (!answer) {
      answer = Promise.resolve()
        .then(() => apply(frame))
        .catch((e) => fail(String((e && e.message) || e)));
      results.set(id, answer);
      if (results.size > REMEMBERED_RESULTS) results.delete(results.keys().next().value);
    }
    answer.then((r) => {
      send(Object.assign({ type: 'result', command_id: id }, r));
      if (frame.type === 'shutdown' && r.ok) stop();
    });
  }

  // --- Connections ------------------------------------------------------------

  function welcome() {
    return {
      type: 'welcome',
      runner_id: runnerId,
      session_id: sessionId,
      protocol: RUNNER_PROTOCOL_VERSION,
      versions: Object.assign({ events: CONTRACT_VERSION }, versions),
      harnesses: Object.keys(harnesses),
      // crowd replaces an OpenCode runner that doesn't say this.
      refuses_hosted_model: true,
      pid,
      sdk_session_id: sdkSessionId,
      turn_state: turnState(),
      pending_requests: bridge ? bridge.pendingRequestIds : [],
      live_tasks: liveTaskIds(),
      last_seq: lastSeq,
      started: !!bridge,
      closing: closing || !!exitWhenIdle,
    };
  }

  function hello(c, frame) {
    if (conn && conn !== c) {
      log('a newer crowd connection replaces the old one');
      try { conn.close(); } catch (_) { /* already closed */ }
    }
    conn = c;
    lastSeen = now();
    const through = Number.isInteger(frame.ack_through) && frame.ack_through <= lastSeq ? frame.ack_through : 0;
    journal.ack(through);
    log(`crowd ${frame.crowd_version || '?'} connected (protocol ${frame.protocol}, acked through ${through})`);
    send(welcome());
    for (const entry of journal.after(through)) send(Object.assign({ type: 'event' }, entry));
    wake();
  }

  function handleFrame(c, frame) {
    if (!frame || typeof frame !== 'object') return;
    if (frame.type === 'hello') return hello(c, frame);
    if (c !== conn) {
      // Not this runner's crowd (an older connection, or no hello yet).
      if (frame.command_id) {
        try { c.send({ type: 'result', command_id: frame.command_id, ok: false, error: 'say hello first' }); } catch (_) { /* gone */ }
      }
      return;
    }
    lastSeen = now();
    if (frame.type === 'ack') {
      if (Number.isInteger(frame.through) && frame.through <= lastSeq) journal.ack(frame.through);
      wake();
      return;
    }
    command(frame);
  }

  function detach(c) {
    if (conn !== c) return;
    conn = null;
    lastSeen = now();
    log('crowd disconnected');
    wake();
  }

  // --- Lifetime -----------------------------------------------------------------

  /**
   * Stop. `idle` waits until no turn runs, nothing is pending, and no task
   * that isn't ambient runs on past its turn (crow#1696). The query is
   * closed and its `claude` given 5 s to exit (then its group is killed), the
   * last events are sent, and the files go once crowd has acked them all. A
   * journal crowd never acked stays, with the record, for crowd to read.
   */
  /** Set while a shutdown runs: ends its remaining waits (`terminate`). */
  let cutShort = null;

  async function shutdown(reason, when = 'now') {
    if (closing) return;
    if (when === 'idle' && !idle()) {
      if (!exitWhenIdle) log(`will stop once idle (${reason})`);
      exitWhenIdle = reason;
      recheckAfterWake();
      return;
    }
    closing = true;
    exitWhenIdle = null;
    if (orphanTimer) clearTimer(orphanTimer);
    if (wakeTimer) clearTimer(wakeTimer);
    log(`stopping (${reason})`);
    const cut = new Promise((resolve) => { cutShort = resolve; });
    const orCut = (wait) => Promise.race([wait, cut.then(() => false)]);
    if (bridge) {
      if (claude) claude.expected = true;
      const done = bridge.done;
      bridge.close();
      await orCut(settles(done, timeouts.claudeExit));
    }
    const rec = claude;
    if (rec) {
      rec.expected = true;
      killGroup(rec.pid, 'SIGTERM');
      if (!(await orCut(waitFor(() => rec.exited, timeouts.shutdownKill)))) killGroup(rec.pid, 'SIGKILL');
    }
    const ended = reason === 'flipped' || reason === 'crashed' ? reason : 'stopped';
    if (bridge) bridge.translator.sessionEnded(ended);
    else publish(runnerEvent('session.ended', { reason: ended }));
    if (conn) await orCut(waitFor(() => journal.pending === 0 || !conn, timeouts.finalAck));
    const allAcked = journal.pending === 0;
    try { closeServer(); } catch (_) { /* ignore */ }
    try { cleanupFiles({ keepJournal: !allAcked }); } catch (e) { log('cleanup failed: ' + (e && e.message)); }
    if (allAcked) journal.remove();
    else journal.close();
    log(allAcked ? 'stopped' : `stopped with ${journal.pending} unacked event(s) left in the journal`);
    if (conn) { try { conn.close(); } catch (_) { /* gone */ } }
    // A crash exits non-zero: crowd reads the exit as unexpected (crashed).
    exit(reason === 'crashed' ? 1 : 0);
  }

  /**
   * SIGTERM (or SIGINT): shut down now. During a shutdown already running,
   * it stops waiting: `claude`'s group gets SIGKILL, unacked events stay in
   * the journal, and the runner cleans up and exits. crowd sends it only
   * after its stop window, to a runner that hasn't gone by then.
   */
  function terminate() {
    if (!closing) {
      shutdown('signal', 'now');
      return;
    }
    if (cutShort) {
      log('SIGTERM during shutdown: not waiting any longer');
      cutShort();
    }
  }

  function checkOrphan() {
    if (!conn && !closing && idle() && now() - lastSeen >= timeouts.orphan) {
      shutdown('orphaned', 'now');
      return;
    }
    orphanTimer = setTimer(checkOrphan, timeouts.orphanCheck);
  }
  orphanTimer = setTimer(checkOrphan, timeouts.orphanCheck);

  return {
    handleFrame,
    detach,
    shutdown,
    terminate,
    get state() {
      return {
        turnState: turnState(), pending: bridge ? bridge.pendingRequestIds : [], liveTasks: liveTaskIds(),
        lastSeq, sdkSessionId,
        connected: !!conn, started: !!bridge, closing, exitWhenIdle,
        waiting: bridge ? bridge.waitingMessages : 0, claudePid: claude ? claude.pid : null,
      };
    },
    /** For tests: the options the next query starts with. */
    get queryOptions() { return queryOptions; },
  };
}
