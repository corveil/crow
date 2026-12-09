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
//     start      {command_id, options:{cwd, claude, resume?, permission_mode?, model?}}
//     message    {command_id, content:[blocks] | text, mode: start|steer|queue}
//     respond    {command_id, request_id, behavior: allow|deny, message?, answers?}
//     interrupt  {command_id}
//     force_stop {command_id}
//     set_options {command_id, options:{permission_mode?, model?}}
//     ack        {through}
//     shutdown   {reason, when: now|idle, command_id?}
//
//   runner → crowd
//     welcome    {runner_id, session_id, protocol, versions, pid, sdk_session_id,
//                 turn_state, pending_requests, last_seq, started, closing}
//     event      {runner_seq, event_id, event}
//     result     {command_id, ok, error?, …}
//
// `hello`, `welcome` and `shutdown` never change shape, whatever the protocol
// version: they are how a crowd and a runner of different versions agree to
// part (`shutdown {when: "idle"}`).
//
// Commands carry ids and are applied once: a repeated `command_id` (crowd
// retrying after a reconnect) gets the first answer again.

import { PROTOCOL_VERSION, stripInheritedSession } from './bridge.mjs';

/** The socket protocol's version. crowd refuses a runner outside the range it
 *  speaks (`AgentRuntimeSupervisor.runnerProtocols`); a Swift test keeps the
 *  two equal. Bump only for a change an older crowd would misread. */
export const RUNNER_PROTOCOL_VERSION = 1;

/** The permission modes a session may run in. `bypassPermissions` is not one:
 *  Crow never launches Claude Code that way. */
export const PERMISSION_MODES = ['default', 'acceptEdits', 'plan', 'auto', 'dontAsk'];

export const DEFAULT_TIMEOUTS = {
  /** An interrupt the turn ignores for this long escalates to closing the query. */
  interrupt: 10_000,
  /** A closed query that hasn't ended after this long is reported unresponsive. */
  closeConfirm: 5_000,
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
  orphanCheck: 10 * 60 * 1000,
  /** How often a working `claude`'s descendants are recorded. */
  descendantPoll: 2_000,
};

const REMEMBERED_RESULTS = 500;

/**
 * The SDK `query()` options for a runner's session. Unlike the chat spike's
 * `sidecarOptions`, Crow's hooks stay on (the runner is the session's only
 * agent, so `crow hook-event` must fire as it does for the terminal agent),
 * the permission mode is the session's, and the conversation resumes by id.
 * There is never a `continue`: it would pick whichever conversation ran last
 * in the worktree, not this session's.
 */
export function runnerQueryOptions({ cwd, claude, resume, permissionMode, model, env, spawnClaudeCodeProcess }) {
  const childEnv = stripInheritedSession(env);
  const options = {
    cwd,
    env: childEnv,
    systemPrompt: { type: 'preset', preset: 'claude_code' },
    settingSources: ['user', 'project', 'local'],
    permissionMode: permissionMode || 'default',
  };
  if (claude) options.pathToClaudeCodeExecutable = claude;
  if (resume) options.resume = resume;
  if (model) options.model = model;
  if (spawnClaudeCodeProcess) options.spawnClaudeCodeProcess = spawnClaudeCodeProcess;
  return options;
}

/** `content` blocks or a `text`, as the SDK's user message content; null when empty. */
export function normalizeContent(frame) {
  if (Array.isArray(frame.content)) {
    const blocks = frame.content.filter((b) => b && typeof b === 'object'
      && ((b.type === 'text' && typeof b.text === 'string') || (b.type === 'image' && b.source && typeof b.source === 'object')));
    if (blocks.length !== frame.content.length) return null;
    const hasSomething = blocks.some((b) => b.type === 'image' || b.text.trim());
    return hasSomething ? blocks : null;
  }
  if (typeof frame.text === 'string' && frame.text.trim()) return [{ type: 'text', text: frame.text }];
  return null;
}

/**
 * @param {object} deps
 * @param {string} deps.sessionId     The Crow session.
 * @param {string} deps.runnerId      This runner's random id (from its record).
 * @param {object} deps.versions      {bundle, node, sdk, claude} for the welcome.
 * @param {object} deps.journal       `createJournal(...)`.
 * @param {Function} deps.createBridge  bridge.mjs `createBridge`.
 * @param {Function} deps.query       The SDK's `query`.
 * @param {Function} deps.spawnClaude `spawnClaudeGroup`.
 * @param {Function} [deps.createTracker]  `(pid, marker) => tracker`.
 * @param {Function} deps.killGroup   `(pid, signal) => bool`.
 * @param {Function} deps.cleanupFiles  `({keepJournal}) => void`: socket and record.
 * @param {Function} deps.closeServer
 * @param {Function} deps.exit
 */
export function createRunner(deps) {
  const {
    sessionId, runnerId, versions = {}, journal, log = () => {},
    createBridge, query, spawnClaude, createTracker = null, killGroup,
    env = process.env, pid = process.pid,
    now = () => Date.now(), setTimer = setTimeout, clearTimer = clearTimeout,
    cleanupFiles = () => {}, closeServer = () => {}, exit = (code) => process.exit(code),
  } = deps;
  const timeouts = Object.assign({}, DEFAULT_TIMEOUTS, deps.timeouts || {});

  let conn = null;
  let lastSeen = now();
  let lastSeq = 0;
  let bridge = null;
  let queryOptions = null;
  let sdkSessionId = null;
  /** not_started | idle | running | interrupted */
  let turnState = 'not_started';
  /** Counts turns started, so a late cleanup never ends a newer turn. */
  let turnCount = 0;
  const pending = new Set();
  const queue = [];
  const results = new Map();
  let closing = false;
  let exitWhenIdle = null;
  let capInterrupted = false;
  let interruptEpoch = 0;
  /** The live `claude`: {child, pid, marker, sawInit, expected, tracker, pollTimer, stderrTail}. */
  let claude = null;
  /** Set while a query crowd killed or closed is still ending: messages wait
   *  for it, then go to a new query that resumes the conversation by id.
   *  Sent into the dying query, they would be lost with it. */
  let draining = null;
  let waiters = [];
  let orphanTimer = null;

  const busy = () => turnState === 'running';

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

  /** A runtime event the runner makes itself, in the contract's envelope. */
  function runnerEvent(type, payload) {
    return { v: PROTOCOL_VERSION, session_id: sessionId, at: at(), type, payload };
  }
  function notice(level, code, text) { return runnerEvent('notice', { level, code, text }); }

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
      publish(notice('error', 'journal_full',
        `crowd hasn't stored the last ${mib} MiB of this session's events, so the turn was interrupted before any more could pile up.`));
      interrupt();
    }
  }

  /** Track what crowd's welcome reports: the conversation, the turn, open requests. */
  function observe(e) {
    if (!e || typeof e !== 'object') return;
    const p = e.payload && typeof e.payload === 'object' ? e.payload : {};
    if (e.kind === 'ready' || e.type === 'session.started') {
      const id = e.kind === 'ready' ? e.sdk_session_id : p.conversation_id;
      if (id) sdkSessionId = id;
      if (claude) claude.sawInit = true;
    }
    if (e.kind === 'user' || e.type === 'turn.started') setTurn('running');
    if (e.kind === 'turn_end' || e.kind === 'exit' || e.type === 'turn.completed' || e.type === 'session.ended') {
      if (busy()) setTurn('idle');
    }
    if ((e.kind === 'permission' || e.kind === 'question') && e.request_id) pending.add(e.request_id);
    if (e.type === 'request.opened' && (p.id || p.request_id)) pending.add(p.id || p.request_id);
    if (e.kind === 'resolved' && e.request_id) pending.delete(e.request_id);
    if (e.type === 'request.resolved' && (p.id || p.request_id)) pending.delete(p.id || p.request_id);
    maybeExitWhenIdle();
  }

  function onBridgeEvent(event) {
    // Publish first: a turn end can send a queued message, whose own events
    // must come after it.
    publish(event);
    observe(event);
    wake();
  }

  function setTurn(next) {
    const was = turnState;
    if (was === next) return;
    turnState = next;
    if (next === 'running') {
      turnCount++;
      startPolling();
    }
    if (was === 'running') {
      stopPolling();
      capInterrupted = false;
      onIdle();
    }
  }

  function onIdle() {
    if (draining) return;
    if (queue.length && !closing) {
      const problem = deliver(queue.shift());
      if (problem) publish(notice('error', 'queued_message_failed', 'A queued message could not be sent: ' + problem));
      return;
    }
    maybeExitWhenIdle();
  }

  function maybeExitWhenIdle() {
    if (exitWhenIdle && !closing && !busy() && pending.size === 0 && queue.length === 0) {
      const reason = exitWhenIdle;
      exitWhenIdle = null;
      shutdown(reason, 'now');
    }
  }

  // --- claude -----------------------------------------------------------------

  function spawnClaudeCodeProcess(spawnOptions) {
    const rec = { pid: null, sawInit: false, expected: false, tracker: null, pollTimer: null, stderrTail: '' };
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
    log(`claude started (pid ${child.pid})`);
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
    if (!rec.sawInit && !rec.expected && !closing) {
      const tail = rec.stderrTail.trim().split('\n').slice(-3).join(' ').slice(0, 500);
      publish(notice('error', 'claude_start_failed',
        `Claude Code exited (${code != null ? 'status ' + code : signal}) before the conversation started.`
        + (tail ? ' ' + tail : '')));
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

  function deliver(blocks) {
    const text = blocks.filter((b) => b.type === 'text').map((b) => b.text).join('\n');
    return bridge.handle({ op: 'message', text, content: blocks });
  }

  function start(frame) {
    if (bridge) return ok({ already_started: true });
    const o = frame.options && typeof frame.options === 'object' ? frame.options : {};
    if (typeof o.cwd !== 'string' || !o.cwd || typeof o.claude !== 'string' || !o.claude) {
      return fail('options.cwd and options.claude are required');
    }
    if (o.permission_mode != null && !PERMISSION_MODES.includes(o.permission_mode)) {
      return fail('unknown permission_mode ' + o.permission_mode);
    }
    queryOptions = runnerQueryOptions({
      cwd: o.cwd, claude: o.claude, resume: typeof o.resume === 'string' ? o.resume : null,
      permissionMode: o.permission_mode, model: typeof o.model === 'string' ? o.model : null,
      env, spawnClaudeCodeProcess,
    });
    bridge = createBridge({ query, emit: onBridgeEvent, options: queryOptions });
    if (o.resume) sdkSessionId = o.resume;
    turnState = 'idle';
    log(`started in ${o.cwd} (${queryOptions.permissionMode}${o.resume ? ', resuming ' + o.resume : ''})`);
    return ok();
  }

  /** Hold messages until `done` (the query being killed or closed) settles. */
  function drain(done) {
    if (!done) return;
    const mark = {};
    draining = mark;
    const ended = () => {
      if (draining !== mark) return;
      draining = null;
      wake();
      if (!busy()) onIdle();
    };
    done.then(ended, ended);
  }

  function message(frame) {
    if (!bridge) return fail('the runner has not been started');
    if (closing || exitWhenIdle) return fail('the runner is shutting down');
    const blocks = normalizeContent(frame);
    if (!blocks) return fail('content required');
    const mode = frame.mode || 'start';
    if (!['start', 'steer', 'queue'].includes(mode)) return fail('mode must be start, steer or queue');
    if (draining) {
      queue.push(blocks);
      return ok({ queued: queue.length });
    }
    if (busy() && mode === 'start') return fail('a turn is running: steer or queue the message');
    if (busy() && mode === 'queue') {
      queue.push(blocks);
      return ok({ queued: queue.length });
    }
    const problem = deliver(blocks);
    return problem ? fail(problem) : ok();
  }

  function respond(frame) {
    if (!bridge) return fail('the runner has not been started');
    const problem = bridge.handle({
      op: 'respond', request_id: frame.request_id, behavior: frame.behavior,
      message: frame.message, answers: frame.answers,
    });
    return problem ? fail(problem) : ok();
  }

  /**
   * Interrupt, escalating: the SDK's interrupt; then, if the turn hasn't ended
   * in 10 s, close the query (the next message resumes the conversation in a
   * new one); then, if that hasn't ended it in 5 s, tell crowd Claude is
   * unresponsive, which leaves Force stop to the operator.
   */
  function interrupt() {
    if (!bridge || !busy()) return ok({ idle: true });
    const epoch = ++interruptEpoch;
    const turn = turnCount;
    bridge.handle({ op: 'interrupt' });
    (async () => {
      if (await waitFor(() => !busy(), timeouts.interrupt)) return;
      if (epoch !== interruptEpoch || closing) return;
      log('interrupt: the turn is still running; closing the query');
      if (claude) claude.expected = true;
      const done = bridge.done;
      drain(done);
      bridge.close();
      if (await settles(done, timeouts.closeConfirm)) {
        // The interrupted turn, unless a held message has started the next.
        if (busy() && turnCount === turn) setTurn('idle');
        return;
      }
      if (epoch !== interruptEpoch || closing) return;
      publish(notice('warning', 'interrupt_unresponsive',
        "Claude didn't stop: it ignored the interrupt, and closing its query didn't end the turn. Force stop it."));
    })();
    return ok();
  }

  /** Kill `claude`'s whole group now; the runner stays for the next message. */
  function forceStop() {
    interruptEpoch++;
    queue.length = 0;
    // The query lives until the SDK sees its `claude` die.
    if (bridge) drain(bridge.done);
    const rec = claude;
    if (busy() || rec) setTurn('interrupted');
    if (rec) {
      rec.expected = true;
      killGroup(rec.pid, 'SIGTERM');
      setTimer(() => { if (!rec.exited) killGroup(rec.pid, 'SIGKILL'); }, timeouts.forceKill);
    }
    publish(notice('warning', 'force_stopped',
      'Force stopped: Claude Code was killed and its open requests were cancelled. The next message resumes the conversation.'));
    return ok({ killed: !!rec });
  }

  async function setOptions(frame) {
    if (!bridge) return fail('the runner has not been started');
    const o = frame.options && typeof frame.options === 'object' ? frame.options : {};
    if (o.permission_mode != null && !PERMISSION_MODES.includes(o.permission_mode)) {
      return fail('unknown permission_mode ' + o.permission_mode);
    }
    // For the next query (after a close or a crash) …
    if (o.permission_mode) queryOptions.permissionMode = o.permission_mode;
    if (typeof o.model === 'string' && o.model) queryOptions.model = o.model;
    // … and for the live one.
    const q = bridge.query;
    try {
      if (q && o.permission_mode && typeof q.setPermissionMode === 'function') await q.setPermissionMode(o.permission_mode);
      if (q && typeof o.model === 'string' && o.model && typeof q.setModel === 'function') await q.setModel(o.model);
    } catch (e) {
      return fail('Claude Code refused the change: ' + ((e && e.message) || e));
    }
    return ok();
  }

  function apply(frame) {
    switch (frame.type) {
      case 'start': return start(frame);
      case 'message': return message(frame);
      case 'respond': return respond(frame);
      case 'interrupt': return interrupt();
      case 'force_stop': return forceStop();
      case 'set_options': return setOptions(frame);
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
      versions: Object.assign({ events: PROTOCOL_VERSION }, versions),
      pid,
      sdk_session_id: sdkSessionId,
      turn_state: turnState,
      pending_requests: [...pending],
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
   * Stop. `idle` waits until no turn runs and nothing is pending. The query is
   * closed and its `claude` given 5 s to exit (then its group is killed), the
   * last events are sent, and the files go once crowd has acked them all. A
   * journal crowd never acked stays, with the record, for crowd to read.
   */
  /** Set while a shutdown runs: ends its remaining waits (`terminate`). */
  let cutShort = null;

  async function shutdown(reason, when = 'now') {
    if (closing) return;
    if (when === 'idle' && (busy() || pending.size || queue.length)) {
      if (!exitWhenIdle) log(`will stop once idle (${reason})`);
      exitWhenIdle = reason;
      return;
    }
    closing = true;
    exitWhenIdle = null;
    queue.length = 0;
    if (orphanTimer) clearTimer(orphanTimer);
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
    publish(runnerEvent('session.ended', { reason: reason === 'flipped' ? 'flipped' : 'stopped' }));
    if (conn) await orCut(waitFor(() => journal.pending === 0 || !conn, timeouts.finalAck));
    const allAcked = journal.pending === 0;
    try { closeServer(); } catch (_) { /* ignore */ }
    try { cleanupFiles({ keepJournal: !allAcked }); } catch (e) { log('cleanup failed: ' + (e && e.message)); }
    if (allAcked) journal.remove();
    else journal.close();
    log(allAcked ? 'stopped' : `stopped with ${journal.pending} unacked event(s) left in the journal`);
    if (conn) { try { conn.close(); } catch (_) { /* gone */ } }
    exit(0);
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
    if (!conn && !closing && !busy() && pending.size === 0 && now() - lastSeen >= timeouts.orphan) {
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
        turnState, pending: [...pending], lastSeq, sdkSessionId, connected: !!conn,
        started: !!bridge, closing, exitWhenIdle, queued: queue.length, claudePid: claude ? claude.pid : null,
      };
    },
    /** For tests: the options the next query starts with. */
    get queryOptions() { return queryOptions; },
  };
}
