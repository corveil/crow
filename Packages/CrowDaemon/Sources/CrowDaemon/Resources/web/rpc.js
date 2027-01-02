'use strict';
// Crow web UI — JSON-RPC client, /rpc socket, connection light, version banner, uiConfig. Extracted from app.js (CROW-1155).

// ---------------------------------------------------------------------------
// JSON-RPC over a single persistent /rpc WebSocket, correlated by id.
// ---------------------------------------------------------------------------
const rpcState = { nextId: 1, pending: new Map(), ready: null, ws: null };

// Per-method RPC deadlines, mirroring the CLI's table so the two clients agree
// on how long a verb is allowed to take (`CrowCLILib/Helpers.swift` default 30s,
// plus each command's explicit `timeoutSeconds:`). The flat 10s this replaced
// was shorter than the work for most write verbs — `add-merge-label` alone did a
// label create, a label add, and a full multi-provider board poll — so the modal
// that popped said "failed" about an action that was running fine and usually
// went on to succeed (#931).
//
// KEYS ARE WIRE METHOD NAMES, NOT CLI VERBS. `crow job run` sends `job-run`;
// Settings' "Run now" button sends `run-job` (a distinct handler). Both do the
// same work, so both are listed — keying off the CLI verb alone would leave the
// web button on the default.
const RPC_DEFAULT_TIMEOUT_MS = 30000;
const RPC_TIMEOUTS_MS = {
  // Rebuilds the whole scorecard from the event log.
  'rebuild-scorecard': 180000,
  // Historical backfill (CROW-1075): scan reads hundreds of transcript heads +
  // git remotes; upload is serial network I/O over the selected set.
  'backfill-scan': 180000,
  'backfill-upload': 600000,
  // Shell out to gh/glab/Jira across every configured repo; clone a repo and
  // spawn tmux; run a job's full command.
  'refresh-tickets': 120000,
  'start-review': 120000,
  'batch-start-review': 120000, // no CLI twin; at least as slow as start-review
  'job-run': 120000,
  'run-job': 120000,
  // Board reads and starts (the CLI's `boardTimeout`). New waits for the
  // setup itself (`wait`), with its own limit (quick-spawn.js).
  'work-on-issue': 60000,
  'batch-work-on-issues': 60000,
  'create-manager': 60000,
  'quick-action': 60000,
  'list-tickets': 60000,
  'list-reviews': 60000,
  // Ticket opens a Manager the same way Explore does (CROW-1289).
  'todo-explore': 90000,
  'todo-talk': 90000,
  'todo-ticket': 90000,
  'todo-work': 60000,
  'get-state': 60000,
  'mark-issue-done': 60000,
  // Uploads the session's log, then removes its folder: at once when it can be
  // renamed, else file by file. CLI: 300s.
  'delete-session': 300000,
  'add-merge-label': 60000,
  // The label, ci:full, GitHub auto-merge, then a fresh read of the PR.
  'set-autonomy': 60000,
  // Types a question card's answers into the picker key by key, checking the
  // screen after each one (CROW-1512). No CLI twin.
  'answer-question': 60000,
  // A runtime switch waits out the old agent and, on a failed start, rolls
  // back to a terminal: about 45 s at worst (crow#1624). CLI: 90s.
  'set-runtime': 90000,
  // A message to an SDK session whose runner was stopped (a completed
  // session left idle) starts the runner first (crow#1685), which for Grok
  // Build can take over two minutes (crow#2042). CLI: 190s.
  'send': 190000,
  // A task stop waits for its task's end (about 5 s), and crowd holds it
  // behind a runner start in flight (crow#1697). CLI: 190s.
  'stop-agent-task': 190000,
  // A git fetch, a worktree add, and the SDK runner's start up to its first
  // message (crow#1823). The New (crow#1834) and the Inbox's
  // Spawn a child (crow#1833) send it. CLI: 300s.
  'spawn-child': 300000,
  // The host check runs `claude`, `codex`, `opencode`, `grok` and `agy
  // --version` (20 s), then their sign-in probes (15 s, Grok Build's 35 s,
  // Antigravity's 25 s; crow#1875, crow#2037, crow#2042, crow#2044). CLI: 60s.
  'agent-runtime-status': 60000,
  // What New shows before Start (crow#1988): a gh, glab or Jira read, and the
  // same host check.
  'start-preview': 60000,
  'start-options': 60000,
};
function rpcTimeoutFor(method) {
  const ms = RPC_TIMEOUTS_MS[method];
  return typeof ms === 'number' ? ms : RPC_DEFAULT_TIMEOUT_MS;
}

// Reads that every `changed` nudge repeats, mostly for the same answer: the
// boards, and the open session's release. Each is sent with the digest of the
// reply this socket last brought for the same method and params, and crowd
// answers `unchanged` when the fresh one matches, instead of sending it all
// again. crowd keeps the same list (RPCReplyDigest.swift). A crowd from before
// this ignores `if_digest` and sends no `digest`, so nothing is ever held.
const RPC_DIGEST_METHODS = new Set([
  'list-sessions', 'list-sessions-live', 'list-tickets', 'list-reviews', 'version-update-get', 'release-get',
]);
// Replies a socket holds at most: every board, and the last few releases shown.
// The one that went unused the longest goes first, and is then read whole.
const RPC_MAX_HELD = 8;

// Holds a reply as the one used last.
function holdReply(ws, key, reply) {
  if (sessionDead) return; // a late answer brings nothing back
  ws.heldReplies.delete(key);
  ws.heldReplies.set(key, reply);
  if (ws.heldReplies.size > RPC_MAX_HELD) ws.heldReplies.delete(ws.heldReplies.keys().next().value);
}

// The login expired: no reply stays in memory, also on a silent socket that
// waits beside a new one (linkOld). A call under way keeps none either, and its
// `unchanged` then brings nothing.
function dropHeldReplies() {
  [rpcState.ws, ...linkOld].forEach((ws) => { if (ws) ws.heldReplies.clear(); });
  rpcState.pending.forEach((w) => { w.held = undefined; });
}

// A reply's result. `unchanged` means the one whose digest went out with this
// very request, so it is read from the waiter: a reply that landed in between
// may have replaced the newest one. It is parsed again each time because
// callers keep, and change, what they are given (clearDaemonRefreshFlag).
function rpcResultOf(msg, waiter) {
  if (msg.unchanged === true && waiter.held) return JSON.parse(waiter.held.text).result;
  return msg.result || {};
}

// A timed-out request keeps its `pending` entry, flagged `settled`, so the
// eventual reply can reach `onLate` instead of being dropped by `onmessage`'s
// `!waiter` guard. That means the map no longer empties itself: sweep on every
// new call. Ten minutes is far past any method's deadline, and the cap bounds a
// pathological run of timeouts.
const RPC_LATE_WINDOW_MS = 600000;
const RPC_MAX_SETTLED = 64;
function gcSettledRPCs() {
  const now = Date.now();
  const settled = [];
  rpcState.pending.forEach((w, id) => {
    if (!w.settled) return;
    if (now - w.settledAt > RPC_LATE_WINDOW_MS) rpcState.pending.delete(id);
    else settled.push(id);
  });
  // Map iteration is insertion order and ids are monotonic, so `settled` is
  // oldest-first — trim from the head, the least likely to still answer.
  for (let i = 0; i < settled.length - RPC_MAX_SETTLED; i++) rpcState.pending.delete(settled[i]);
}

function wsURL(path) {
  const proto = location.protocol === 'https:' ? 'wss' : 'ws';
  return proto + '://' + location.host + path;
}

// Connection light in the bottom-left status bar tracks the /rpc control socket
// (CROW-593): green when open, amber while (re)connecting.
let wsConnected = false;
// A remote (non-loopback) web session whose cookie is no longer valid — set when a
// disconnect + /auth/check probe confirms 401 (a crowd restart wiped its in-memory
// sessions). Stops the reconnect loop and flips the status bar to "Log in" (CROW-593).
let sessionDead = false;
// Set along with sessionDead when the probe answers 403: the web password was
// removed, so remote access is off and there is nothing to log in to. The scrim
// and status bar then say so and offer a reload instead of "Log in".
let remoteAccessOff = false;
// True once any /rpc socket has closed — a drop, or a boot connect that failed
// while crowd was down — so the next open must re-fetch. A first connect that
// simply succeeds needs nothing: boot already queued its own fetches.
let rpcResyncOnOpen = false;
function setWsConnected(v, code) {
  if (!v) rpcResyncOnOpen = true;
  if (wsConnected === v) return;
  wsConnected = v;
  // crow#1801: the diagnostic log records each /rpc open and drop, a drop with
  // its close code.
  if (window.crowDiag) window.crowDiag.wsChanged(v, code);
  renderStatusBar();
  // CROW-1460: the disconnected cover hid stale content; once /rpc is back,
  // repaint from live data at once instead of waiting out the 10s/20s polls.
  // Deferred a tick: onopen runs inside rpcConnect(), before its promise has been
  // stored as rpcState.ready, so an rpc() issued synchronously here would open a
  // second socket.
  if (v && rpcResyncOnOpen) {
    rpcResyncOnOpen = false;
    setTimeout(() => {
      onServerChanged();
      refreshBoard('scratch');
      // crow#1620: crowd dropped this connection's agent-event subscriptions
      // with the old socket; each stream subscribes again from its cursor.
      if (typeof onAgentStreamsReopened === 'function') onAgentStreamsReopened();
    }, 0);
  }
}

// A link can die without a word: a phone changes networks, a laptop leaves
// Wi-Fi. Nothing closes the socket then, and the page would say Connected over
// old data until the OS gave up on the connection, many minutes later. So a
// quiet socket is asked: `ping` goes out after LINK_QUIET_MS without a message,
// and no message of any kind within the limit after that means the link is dead.
// The page's own polls are answered more often than that, so a link in order
// carries no pings. crowd answers one before it dispatches anything, so a busy
// main actor can't hold it up; an older crowd answers "Unknown method", which
// says as much.
//
// What a browser can't show is a message still on its way: one big reply on a
// slow link looks like silence. So a socket gets the short limit only once it
// has brought all it was asked for without a long wait, which a connect makes
// it do: every board comes whole then. Any other gets the long one, which is as
// long as crowd itself waits before it closes a socket that answers nothing.
// Nor can it show a big message of its own leaving, with the ping behind it, so
// sending one (LINK_BIG_SEND) takes the short limit away until the socket has
// shown again that it is quick.
//
// That silence is a suspicion and not proof, so it closes nothing. The page says
// it is disconnected and opens a second socket while the first stays open
// (linkDoubt), and the first of the two to say something is used:
//   - The old one speaks: the page goes on with it, and nothing was lost. That
//     is a stalled link, a laptop whose Wi-Fi is still coming back, or a crowd
//     that was stopped; a new connect waits behind the same thing.
//   - The new one opens: the page uses it. The old one is closed once no write
//     waits on it, or after LINK_SLOW_LIMIT_MS without a word. Reads are given
//     up at once: the page makes them again on the new socket, and an old answer
//     could land on top of a newer one. The answer to one of them may have been
//     what took so long, so asking for it again gets the long limit (linkLate).
// Nothing is sent again.
//
// Time counts only while the page runs. A page that slept, or whose timers a
// hidden tab slows to one a minute, learns nothing from how late it is.
const LINK_TICK_MS = 1500;
const LINK_QUIET_MS = 6000;
const LINK_LIMIT_MS = 9000;
const LINK_SLOW_LIMIT_MS = 60000;
const LINK_SLOW_WAIT_MS = 4000;
const LINK_PROOF_MS = 5000;
const LINK_CONNECT_LIMIT_MS = 10000;
const LINK_LATE_TICK_MS = 5000;
const LINK_TICK_MAX_MS = 3000;
const LINK_BIG_SEND = 65536;    // characters
const LINK_DEAD_CODE = 4000;    // the close code for a socket the page gave up on
const LINK_READ = /^(list|get)-|-(list|get)$|^(agent-events-subscribe|agent-runtime-status|claude-auth-status|release-urls|start-options|start-preview|workspace-repos)$/;
let linkConnectLost = false; // the last connect got no answer: wait longer for this one
let linkTickAt = Date.now();
// Suspected sockets that are still open. `replaced` is set on one once another
// opened in its place.
const linkOld = new Set();
const linkLate = new Set();  // the reads given up with one, by method, until one like it is answered soon
let linkSilentSince = null;  // from a suspicion or a connect that hung, until /rpc is open: when the link last failed to answer

function linkPing(ws) {
  ws.pingedAt = ws.quiet;
  ws.pingSentAt = Date.now();
  // No entry in `pending`: whatever comes back, `onmessage` has heard it.
  ws.send(JSON.stringify({ jsonrpc: '2.0', id: rpcState.nextId++, method: 'ping', params: {} }));
}

function linkHeard(ws) {
  // How long the page has waited for this, if it was waiting.
  if (ws.quiet > ws.longestWait) {
    const now = Date.now();
    rpcState.pending.forEach((w) => {
      if (w.ws === ws && !w.settled) ws.longestWait = Math.max(ws.longestWait, Math.min(ws.quiet, now - w.sentAt));
    });
  }
  ws.quiet = 0;
  ws.pingedAt = null;
}

function linkTick() {
  const now = Date.now();
  const gap = Math.max(0, now - linkTickAt);
  linkTickAt = now;
  if (gap > LINK_LATE_TICK_MS && !document.hidden) { linkCheck(true); return; }
  const ran = Math.min(gap, LINK_TICK_MAX_MS);
  linkOld.forEach((old) => linkOldTick(old, ran));
  const ws = rpcState.ws;
  if (!ws) return;
  ws.quiet += ran;
  ws.age += ran;
  if (ws.readyState === 0) {
    if (ws.quiet >= LINK_CONNECT_LIMIT_MS * (linkConnectLost ? 2 : 1)) {
      linkConnectLost = true;
      linkGiveUpConnect(ws);
    }
  } else if (ws.readyState === 1) {
    if (!ws.quick && ws.age >= LINK_PROOF_MS && ws.longestWait < LINK_SLOW_WAIT_MS
        && ![...rpcState.pending.values()].some((w) => w.ws === ws && !w.settled)) ws.quick = true;
    if (ws.pingedAt == null) {
      if (ws.quiet >= LINK_QUIET_MS) linkPing(ws);
    } else {
      const late = [...rpcState.pending.values()].some((w) => w.ws === ws && !w.settled && linkLate.has(w.method));
      if (ws.quiet - ws.pingedAt >= (ws.quick && !late ? LINK_LIMIT_MS : LINK_SLOW_LIMIT_MS)) linkDoubt(ws);
    }
  }
}

// The page is back, or the network changed: ask now instead of waiting for the
// socket to go quiet. `again`: the page slept, so an answer may have been lost
// to that and not to the link. A connect caught by the change won't finish soon
// (the OS waits longer before each retry), so it starts over.
function linkCheck(again) {
  const ws = rpcState.ws;
  if (!ws) return;
  if (ws.readyState === 0) {
    if (ws.quiet >= LINK_TICK_MAX_MS) linkGiveUpConnect(ws);
  } else if (ws.readyState === 1 && (again || ws.pingedAt == null)) {
    linkPing(ws);
  }
}

function linkGiveUpConnect(ws) {
  linkSilentSince = Date.now();
  dropSocket(ws);
}

// Nothing came within the limit. See above for what becomes of `ws`.
function linkDoubt(ws) {
  if (sessionDead) { dropSocket(ws); return; }
  linkOld.add(ws);
  linkSilentSince = ws.pingSentAt;
  setWsConnected(false, LINK_DEAD_CODE);
  rpcState.ready = rpcConnect();
}

// A suspected socket said something, and no other opened yet: go on with this
// one. Whoever waits for the other to open gets this one.
function linkGoOnWith(old) {
  linkOld.delete(old);
  const other = rpcState.ws;
  if (other) {
    other.onclose = null;
    dropSocket(other);
    other.resolveReady(old);
  }
  rpcState.ws = old;
  rpcState.ready = old.ready;
  linkSilentSince = null;
  linkConnectLost = false;
  // It has to show again that it is quick, and the wait just now doesn't count.
  Object.assign(old, { age: 0, longestWait: 0, quick: false });
  setWsConnected(true);
}

// Another socket opened while these were silent.
function linkReplaceOld() {
  linkOld.forEach((old) => {
    if (old.replaced) return;
    old.replaced = true;
    rejectClosed(old, false, (w) => {
      if (!LINK_READ.test(w.method)) return false;
      linkLate.add(w.method);
      return true;
    });
    linkOldTick(old, 0);
  });
}

function linkOldTick(old, ran) {
  const waiting = [...rpcState.pending.values()].some((w) => w.ws === old);
  old.quiet += ran;
  if (sessionDead || (old.replaced && !waiting)) dropSocket(old);
  else if (old.pingedAt == null) { if (old.quiet >= LINK_QUIET_MS) linkPing(old); }
  else if (old.quiet - old.pingedAt >= LINK_SLOW_LIMIT_MS) dropSocket(old);
}

// Ends a socket that can't be closed in the ordinary way: its `onclose` would
// come only after the other side answers, or the browser stops waiting for that.
// It hears nothing more, so a late answer can't reach the page twice.
function dropSocket(ws) {
  const closed = ws.onclose;
  ws.onopen = ws.onmessage = ws.onerror = ws.onclose = null;
  try { ws.close(); } catch (_) { /* gone already */ }
  if (closed) closed({ code: LINK_DEAD_CODE });
}

// Rejects the calls that wait on `ws`, those `only` picks, instead of leaving
// them stuck until their deadline. Entries already settled by a timeout are
// dropped WITHOUT firing `onLate`: the socket died before the daemon answered,
// so we genuinely don't know the outcome, and "connection closed" is not an
// honest replacement for a "still running" advisory the user can already
// dismiss. Dropping them also keeps the map empty across a reconnect.
function rejectClosed(ws, tooLarge, only) {
  rpcState.pending.forEach((w, id) => {
    if (w.ws !== ws || (only && !only(w))) return;
    rpcState.pending.delete(id);
    if (w.timer) clearTimeout(w.timer);
    if (w.settled) return;
    if (!tooLarge) {
      const closed = new Error('rpc: connection closed');
      // Tagged too: crowd may have acted on the call before it went away.
      closed.rpcClosed = true;
      closed.rpcMethod = w.method;
      w.reject(closed);
      return;
    }
    const err = new Error(
      'rpc: ' + w.method
      + ' was too large for the daemon, which closed the connection (1009)');
    // Tagged like the timeout rejection below, so a caller can tell "too
    // big" from "daemon went away" without matching on the message text.
    err.rpcTooLarge = true;
    err.rpcMethod = w.method;
    w.reject(err);
  });
}

// app.js runs linkTick.
document.addEventListener('visibilitychange', () => { if (!document.hidden) linkCheck(false); });
window.addEventListener('online', () => linkCheck(false));
window.addEventListener('offline', () => linkCheck(false));

function rpcConnect() {
  let opening = null;
  const p = new Promise((resolve, reject) => {
    let opened = false;
    const ws = new WebSocket(wsURL('/rpc'));
    // Method and params -> { digest, text }: the last such reply this socket
    // brought. It goes with the socket, so a reconnect (a new crowd, a new
    // login) starts by reading everything whole.
    ws.heldReplies = new Map();
    // linkTick's account of this socket, in ms the page was running: since it
    // opened, since its last message, where in that a ping went out, and the
    // longest it let a call wait in silence.
    Object.assign(ws, { age: 0, quiet: 0, pingedAt: null, longestWait: 0, quick: false, resolveReady: resolve });
    rpcState.ws = ws;
    ws.onopen = () => {
      opened = true;
      ws.age = ws.quiet = 0;
      linkConnectLost = false;
      linkReplaceOld();
      setWsConnected(true);
      if (linkSilentSince != null) {
        // The terminal's socket ran over the same link.
        if (typeof onTerminalLinkBack === 'function') onTerminalLinkBack(linkSilentSince);
        linkSilentSince = null;
      }
      resolve(ws);
    };
    ws.onmessage = (event) => {
      linkHeard(ws);
      if (linkOld.has(ws)) {
        if (sessionDead) { dropSocket(ws); return; }
        if (!ws.replaced) linkGoOnWith(ws);
      }
      let msg;
      try { msg = JSON.parse(event.data); } catch (_) { return; }
      // crowd pushes to the new socket as well.
      if (msg.id == null && ws.replaced) return;
      // Server-initiated notification (no id): a state-change nudge from the
      // daemon — re-fetch the live surfaces now instead of waiting for the
      // interval poll (CROW-581, M-D).
      if (msg.id == null && msg.method === 'changed') { onServerChanged(); return; }
      // Automation event push (CROW-768): a moment Crow acted on the user's
      // behalf, which no client can derive from polled state.
      if (msg.id == null && msg.method === 'notify') { onServerNotify(msg.params); return; }
      // An SDK session's live events (agent-stream.js, crow#1620): pushed
      // only to connections subscribed to that session.
      if (msg.id == null && (msg.method === 'agent-event' || msg.method === 'agent-text-delta'
          || msg.method === 'agent-events-reset')) {
        if (typeof onAgentStreamFrame === 'function') onAgentStreamFrame(msg.method, msg.params);
        return;
      }
      // Claude Code sign-in (crow#1616): a sign-in flow ended or an account
      // signed out. Settings → Integrations re-reads the account status.
      if (msg.id == null && msg.method === 'claude-auth-changed') {
        if (typeof onClaudeAuthChanged === 'function') onClaudeAuthChanged(msg.params);
        return;
      }
      if (msg.id == null && msg.method === 'tui-record-event') {
        if (typeof onTuiRecordEvent === 'function') onTuiRecordEvent(msg.params);
        return;
      }
      const waiter = rpcState.pending.get(msg.id);
      if (!waiter) return;
      rpcState.pending.delete(msg.id);
      if (Date.now() - waiter.sentAt < LINK_SLOW_WAIT_MS) linkLate.delete(waiter.method);
      if (waiter.timer) clearTimeout(waiter.timer);
      if (msg.digest && !msg.unchanged && !msg.error && waiter.heldKey) {
        holdReply(ws, waiter.heldKey, { digest: msg.digest, text: event.data });
      }
      const rpcErr = msg.error ? new Error(msg.error.message || 'rpc error') : null;
      // The error's code and its JSON-RPC `data`, for callers that act on
      // them: `data.retry === false` means trying again won't help.
      if (rpcErr) { rpcErr.code = msg.error.code; rpcErr.data = msg.error.data; }
      // Late: this call's promise already rejected on its timeout, so settling
      // it again is a no-op and the answer would be lost. Hand it to `onLate`
      // instead — that is what lets a caller retract a "still running" advisory
      // once the daemon does answer (#931).
      if (waiter.settled) {
        if (waiter.onLate) {
          try { waiter.onLate(rpcErr ? null : rpcResultOf(msg, waiter), rpcErr); }
          catch (_) { /* a caller's late-handler must not kill the socket pump */ }
        }
        return;
      }
      if (rpcErr) waiter.reject(rpcErr);
      else waiter.resolve(rpcResultOf(msg, waiter));
    };
    ws.onclose = (event) => {
      // An old socket takes only its own calls with it: the page is on another.
      const old = linkOld.delete(ws);
      if (rpcState.ws === ws) rpcState.ws = null;
      if (!old) setWsConnected(false, event && event.code);
      if (linkSilentSince != null && !old) linkSilentSince = Date.now();
      // CROW-956: 1009 is `messageTooLarge` — crowd's per-message ceiling, not a
      // dead daemon. Both used to arrive here as a bare close, so a `set-config`
      // whose JSON outgrew the frame limit reported the same "connection closed"
      // as a crashed crowd, and the reconnect a second later made the UI look
      // healthy while the save simply never stuck. An absent or unknown code
      // still reads exactly as it did.
      const tooLarge = !!event && event.code === 1009;
      // Fail fast: a socket that closed before opening must reject so `await
      // rpcState.ready` can't hang when the daemon is down (review #8).
      if (!opened) reject(new Error('rpc: socket closed before open'));
      rejectClosed(ws, tooLarge);
      if (old) return;
      // Daemon's gone, so its in-flight refresh flag will never be cleared for
      // us. Drop it here rather than waiting for a board poll that may not run
      // (the interval only polls an *open* board) (CROW-771).
      clearDaemonRefreshFlag();
      // A crowd restart wipes its in-memory sessions, so a remote web cookie may now
      // be invalid — probe and, if so, stop reconnecting and surface "Log in" (CROW-593).
      handleAuthOnDisconnect();
      // Reconnect once — and only if this connection is still the active one, so
      // an rpc() opened during the window can't leave a duplicate socket that
      // double-fires `changed` refreshes (review #9). Skipped once the session is dead.
      // Deliberately NOT skipped after a 1009: that code is per-MESSAGE, not
      // per-connection — the socket is fine for every other request, and staying
      // offline over one oversized payload would take the whole UI down. Nothing
      // re-sends the offending message, so there is no retry loop.
      if (rpcState.ready === p) {
        rpcState.ready = null;
        setTimeout(() => { if (!rpcState.ready && !sessionDead) rpcState.ready = rpcConnect(); }, 1000);
      }
    };
    ws.onerror = () => ws.close();
    opening = ws;
  });
  if (opening) opening.ready = p;
  return p;
}

// `opts.timeoutMs` overrides the per-method table; `opts.onLate(result, error)`
// fires if the response arrives *after* this call already rejected on timeout —
// exactly once, with one of the two arguments non-null.
async function rpc(method, params, opts) {
  // Session is dead (cookie invalid): don't spin up doomed reconnects — fail fast so
  // background pollers stop churning and the "Log in" affordance stands (CROW-593).
  if (sessionDead) throw new Error(remoteAccessOff ? 'remote access is off' : 'session expired — log in');
  if (!rpcState.ready) rpcState.ready = rpcConnect();
  const ws = await rpcState.ready;
  const id = rpcState.nextId++;
  const o = opts || {};
  const ms = typeof o.timeoutMs === 'number' ? o.timeoutMs : rpcTimeoutFor(method);
  gcSettledRPCs();
  const heldKey = RPC_DIGEST_METHODS.has(method) ? method + ' ' + JSON.stringify(params || {}) : null;
  const held = heldKey ? ws.heldReplies.get(heldKey) : undefined;
  if (held) holdReply(ws, heldKey, held);
  const sent = heldKey ? Object.assign({}, params, { if_digest: held ? held.digest : '' }) : (params || {});
  return new Promise((resolve, reject) => {
    const waiter = {
      method, resolve, reject, held, heldKey,
      settled: false, settledAt: 0, sentAt: Date.now(),
      onLate: typeof o.onLate === 'function' ? o.onLate : null,
      timer: 0, ws,
    };
    rpcState.pending.set(id, waiter);
    const text = JSON.stringify({ jsonrpc: '2.0', id, method, params: sent });
    if (text.length > LINK_BIG_SEND) ws.quick = false;
    ws.send(text);
    waiter.timer = setTimeout(() => {
      const w = rpcState.pending.get(id);
      if (!w || w.settled) return;
      // Keep the entry, flagged — deleting it (as this used to) makes a late
      // reply hit `onmessage`'s `!waiter` guard and vanish, which is why the
      // failure modal could never be taken back down (#931).
      w.settled = true;
      w.settledAt = Date.now();
      const err = new Error(
        'rpc timeout: ' + method + ' (no response in ' + Math.round(ms / 1000) + 's)');
      // Tagged so a caller can tell "we stopped waiting" from "the daemon said
      // no" — the two deserve different words on screen.
      err.rpcTimeout = true;
      err.rpcMethod = method;
      w.reject(err);
    }, ms);
  });
}

// The daemon pushes a `changed` notification when its state moves (a new/edited
// session, or a board poll). Re-fetch the live surfaces on the next tick;
// bursts coalesce into one refresh, and every fetch is diff-guarded so an
// unchanged payload repaints nothing (CROW-581, M-D). The interval polls below
// remain as a slow fallback (and cover runtime PR/RC, which isn't store-backed
// and so doesn't trigger a nudge).
let changedNudgeScheduled = false;
function onServerChanged() {
  if (changedNudgeScheduled) return;
  changedNudgeScheduled = true;
  setTimeout(() => {
    changedNudgeScheduled = false;
    refreshSessions();
    refreshLive();
    refreshBoard('tickets');
    refreshBoard('reviews');
    if (selectedBoard === 'manager') refreshBoard('manager');
    // crow#1834: an open New box with nothing to offer looks again.
    if (typeof quickSpawnRetryLoad === 'function') quickSpawnRetryLoad();
    if (selectedId) refreshArtifacts(selectedId);
    refreshVersionUpdateBanner();
  }, 50);
}

const VERSION_BANNER_DISMISS_KEY = 'crow.updateBannerDismissedSha';
let versionBannerDismissedWithoutSha = false;
let versionBannerDismissedSha = '';

function isDismissedSha(sha) {
  if (!sha) return false;
  if (versionBannerDismissedSha === sha) return true;
  try {
    return localStorage.getItem(VERSION_BANNER_DISMISS_KEY) === sha;
  } catch (_) {
    return false;
  }
}

function syncUpdateBannerLayout(banner) {
  if (!banner || banner.hidden) {
    document.body.classList.remove('update-banner-visible');
    document.documentElement.style.removeProperty('--update-banner-height');
    return;
  }
  document.body.classList.add('update-banner-visible');
  document.documentElement.style.setProperty(
    '--update-banner-height', banner.offsetHeight + 'px');
}

function hideVersionUpdateBanner(banner, text) {
  if (!banner) return;
  if (text) text.textContent = '';
  const compareLink = banner.querySelector('.update-banner-compare-link');
  if (compareLink) {
    compareLink.hidden = true;
    compareLink.removeAttribute('href');
  }
  banner.hidden = true;
  syncUpdateBannerLayout(banner);
}

// Another machine whose Crow is behind and more than a week old (ADR 0058).
// Shown when this one has nothing to say: a machine nobody looks at would
// otherwise go on missing what this one has.
function staleMachinesNotice(machines) {
  const stale = machines || [];
  if (!stale.length) return null;
  const first = stale[0];
  const n = first.behind_by || 0;
  const text = stale.length === 1
    ? first.label + ' runs a Crow from ' + first.commit_date + ', ' + n + ' commit' + (n === 1 ? '' : 's')
      + ' behind origin/main.'
    : stale.length + ' of your machines run an old Crow: '
      + stale.map((m) => m.label + ' (' + m.commit_date + ')').join(', ') + '.';
  return {
    text: text + ' Settings \u2192 About lists them.',
    // Until one of them changes.
    key: stale.map((m) => m.machine_id + '@' + m.sha).sort().join(','),
  };
}

function renderVersionUpdateBanner(status, staleMachines) {
  const banner = document.getElementById('update-banner');
  if (!banner) return;
  const text = banner.querySelector('.update-banner-text');
  const compareLink = banner.querySelector('.update-banner-compare-link');
  const dismiss = banner.querySelector('.update-banner-dismiss');
  if (!text || !dismiss) return;

  let dismissRemoteSha = '';
  let dismissArmedWithoutSha = false;
  dismiss.onclick = () => {
    hideVersionUpdateBanner(banner, text);
    if (dismissRemoteSha) {
      versionBannerDismissedSha = dismissRemoteSha;
      try {
        localStorage.setItem(VERSION_BANNER_DISMISS_KEY, dismissRemoteSha);
      } catch (_) {}
    } else if (dismissArmedWithoutSha) {
      versionBannerDismissedWithoutSha = true;
    }
  };

  if (!status || status.state !== 'behind') {
    const notice = staleMachinesNotice(staleMachines);
    hideVersionUpdateBanner(banner, text);
    if (!notice || isDismissedSha(notice.key)) return;
    dismissRemoteSha = notice.key;
    banner.hidden = false;
    text.textContent = notice.text;
    syncUpdateBannerLayout(banner);
    return;
  }
  const remoteSha = status.remote_sha || '';
  if (remoteSha) versionBannerDismissedWithoutSha = false;
  if (remoteSha && isDismissedSha(remoteSha)) {
    hideVersionUpdateBanner(banner, text);
    return;
  }
  if (!remoteSha && versionBannerDismissedWithoutSha) {
    hideVersionUpdateBanner(banner, text);
    return;
  }
  const n = status.behind_by || 0;
  dismissRemoteSha = remoteSha;
  dismissArmedWithoutSha = !remoteSha;
  banner.hidden = false;
  const msg = 'A newer Crow build is available — '
    + n + ' commit' + (n === 1 ? '' : 's') + ' behind origin/main.';
  if (text.textContent !== msg) text.textContent = msg;
  if (compareLink) {
    if (status.compare_url && n > 0) {
      compareLink.href = status.compare_url;
      compareLink.hidden = false;
    } else {
      compareLink.hidden = true;
      compareLink.removeAttribute('href');
    }
  }
  syncUpdateBannerLayout(banner);
}

async function refreshVersionUpdateBanner(cachedStatus) {
  try {
    if (cachedStatus) {
      renderVersionUpdateBanner(cachedStatus);
      return;
    }
    const res = await rpc('version-update-get');
    renderVersionUpdateBanner(res && res.status, res && res.stale_machines);
  } catch (_) {
    const banner = document.getElementById('update-banner');
    if (banner) {
      hideVersionUpdateBanner(banner, banner.querySelector('.update-banner-text'));
    }
  }
}
window.refreshVersionUpdateBanner = refreshVersionUpdateBanner;

// Sidebar-affecting slice of AppConfig (CROW-581). `set-config` doesn't push a
// `changed`, so we load this on boot and re-load it when the Settings modal
// saves (via `window.reloadUIConfig`). Mirrors the desktop's
// `appState.hideSessionDetails`.
const uiConfig = { hideSessionDetails: false, brandmarkColor: 'gold', notifications: null, webPasswordSet: false, vsCodeAvailable: false, isLocal: false,
  // Session switcher overlay (CROW-976) — defaults mirror AppConfig.SwitcherSettings.
  switcherEnabled: true,
  switcherBinding: 'cmd+/',
  switcherCaptureInTerminal: true,
  switcherOrder: 'mru',
  switcherPreview: true,
  switcherInclude: {
    managers: false, jobs: false, reviews: true,
    active: true, paused: true, in_review: true, completed: false, archived: false,
  },
  // Terminal wheel-scroll sensitivity (CROW-835), consumed by enableWheelScroll.
  // Defaults mirror AppConfig.TerminalSettings: 3 local lines/notch on plain
  // shells, 1 forwarded notch/notch on agent surfaces.
  wheelScrollLines: 3, agentWheelNotches: 1,
  // Experimental Chat view (`crow ui set --chat-view`). null until the config
  // loads, so neither the toggle nor a sticky Chat mode flashes the wrong way.
  chatViewEnabled: null,
  // SDK runtime flag (#1614, `crow agents set --sdk-runtime`): whether new
  // sessions may run on the Agent SDK. Separate from the Chat view above. null
  // until the config loads, like chatViewEnabled.
  sdkRuntimeEnabled: null,
  // Whether new work sessions run on it (`--work-runtime sdk`), which the
  // New box needs (crow#1834). null until the config loads.
  sdkWorkRuntime: null,
  // Suggested next message in an SDK session's composer (#1734, `crow agents
  // set --sdk-prompt-suggestions`): on unless the config turns it off. null
  // until the config loads.
  sdkPromptSuggestions: null,
  // Debug mode (Settings → About, `crow ui set --debug-mode`): gates
  // diagnostic features such as the sidebar recording indicator.
  debugMode: false,
  // The CI queue controller (crow#1787): while on, the sidebar has the Merge
  // train pill, whose page shows its queues.
  ciQueueEnabled: false,
  // The merge train acts in some repo (crow#1983): the same pill.
  mergeTrainActs: false };
async function loadUIConfig() {
  try {
    const res = await rpc('get-config');
    const cfg = JSON.parse((res && res.config) || '{}');
    uiConfig.hideSessionDetails = !!(cfg.sidebar && cfg.sidebar.hideSessionDetails);
    // Particle crow color (CROW-1469): gold unless the setting says pink.
    uiConfig.brandmarkColor = (cfg.sidebar && cfg.sidebar.brandmarkColor === 'pink') ? 'pink' : 'gold';
    uiConfig.chatViewEnabled = !!(cfg.chatView && cfg.chatView.enabled);
    uiConfig.sdkRuntimeEnabled = !!(cfg.sdkRuntime && cfg.sdkRuntime.enabled === true);
    const workRuntime = uiConfig.sdkRuntimeEnabled && !!cfg.sdkRuntime.byKind && cfg.sdkRuntime.byKind.work === 'sdk';
    if (uiConfig.sdkWorkRuntime !== workRuntime) {
      uiConfig.sdkWorkRuntime = workRuntime;
      // An open New box and the Inbox's second-PR cards say when
      // it is off.
      if (typeof quickSpawnRerender === 'function') quickSpawnRerender();
      if (typeof inboxChanged === 'function') inboxChanged();
    }
    uiConfig.sdkPromptSuggestions = !(cfg.sdkRuntime && cfg.sdkRuntime.promptSuggestions === false);
    // Off hides a suggestion already shown at once; the runner stops asking
    // for new ones when it next starts (#1734).
    if (typeof agentSuggestionSync === 'function') agentSuggestionSync();
    // An open Settings modal holds its own copy of the config; bring its SDK
    // runtime controls up to date so a CLI write shows there too (#1614).
    if (window.CrowSettingsTabs && typeof window.CrowSettingsTabs.syncSdkRuntime === 'function') {
      window.CrowSettingsTabs.syncSdkRuntime(cfg.sdkRuntime);
    }
    uiConfig.ciQueueEnabled = !!(cfg.ciQueue && cfg.ciQueue.enabled === true);
    uiConfig.mergeTrainActs = !!(cfg.mergeTrain && (cfg.mergeTrain.actingRepos || []).length);
    uiConfig.debugMode = !!(cfg.debugMode && cfg.debugMode.enabled);
    const sw = cfg.switcher || {};
    uiConfig.switcherEnabled = sw.enabled !== false;
    uiConfig.switcherBinding = (sw.binding && String(sw.binding)) || 'cmd+/';
    uiConfig.switcherCaptureInTerminal = sw.captureInTerminal !== false;
    uiConfig.switcherOrder = (sw.order === 'sidebar') ? 'sidebar' : 'mru';
    uiConfig.switcherPreview = sw.preview !== false;
    const inc = sw.include || {};
    uiConfig.switcherInclude = {
      managers: !!inc.managers,
      jobs: !!inc.jobs,
      reviews: inc.reviews !== false,
      active: inc.active !== false,
      paused: inc.paused !== false,
      in_review: inc.inReview !== false,
      completed: !!inc.completed,
      archived: !!inc.archived,
    };
    // Wheel-scroll sensitivity (CROW-835). Fall back to the defaults for a config
    // that predates the `terminal` block or omits a knob; clamp to a sane floor of
    // 1 so a stray 0 can't wedge the wheel (Math.trunc would never emit a notch).
    const t = cfg.terminal || {};
    uiConfig.wheelScrollLines = Math.max(1, Number(t.wheelScrollLines) || 3);
    uiConfig.agentWheelNotches = Math.max(1, Number(t.agentWheelNotches) || 1);
    uiConfig.notifications = parseNotificationSettings(cfg.notifications);
    try {
      const nr = await rpc('notifications-get');
      const custom = (nr && nr.notifications && nr.notifications.custom_sounds) || [];
      // Canonical per-event voice defaults (voice spike) — the daemon owns the table.
      if (typeof setVoiceDefaults === 'function') setVoiceDefaults(nr && nr.notifications && nr.notifications.events);
      if (window.crowSound && window.crowSound.setCustomSounds) {
        window.crowSound.setCustomSounds(custom);
      }
    } catch (_) { /* custom sounds stay empty; built-in synth still works */ }
    // Presence of the (secret-stripped) webAuth block means a web password is set.
    uiConfig.webPasswordSet = !!cfg.webAuth;
    // Host capability: whether the VS Code `code` CLI is installed. Gates the
    // "Open in VS Code" detail-header button (CROW-749).
    uiConfig.vsCodeAvailable = !!(res && res.vs_code_available);
    // Is this a local-direct connection? The host-action buttons (Open in VS
    // Code / Open Terminal) launch apps on the daemon host and are loopback-gated
    // server-side, so hide them from proxied/remote sessions where they'd only
    // fail — same `/auth/context` signal the Settings secret editors use (CROW-749).
    try {
      const cr = await fetch('/auth/context', { cache: 'no-store' });
      uiConfig.isLocal = cr.ok ? !!(await cr.json()).local : false;
    } catch (_) { uiConfig.isLocal = false; }
    // First-run gate: pointer absent → show the setup wizard (CROW-605).
    if (res && res.configured === false && !document.getElementById('wizard')) {
      showWizard(res.default_dev_root || '');
    }
  } catch (_) { /* keep defaults */ }
  // Always, even when the load failed: the marks hold their first frame until
  // the color is known (brand-particles.js).
  if (window.crowBrand) window.crowBrand.setColor(uiConfig.brandmarkColor);
  renderSidebar();
  renderStatusBar();
  // A New box drawn before `isLocal` was known offers the other
  // machines now (crow#1941).
  if (typeof quickSpawnRerender === 'function') quickSpawnRerender();
  // An open SDK session isn't Chat's to re-apply (agent-view.js, crow#1626);
  // its header still follows the config.
  const open = selectedId && !selectedBoard ? sessions.find((x) => x.id === selectedId) : null;
  if (typeof sessionUsesAgentView === 'function' && sessionUsesAgentView(open)) {
    renderHeader(open);
  } else if (typeof onChatConfigLoaded === 'function') {
    onChatConfigLoaded();
  }
}
window.reloadUIConfig = loadUIConfig;
