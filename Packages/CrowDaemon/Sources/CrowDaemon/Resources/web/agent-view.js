'use strict';
// Crow web UI — SDK session view (crow#1626). An SDK session (`agent_runtime:
// sdk`) has no agent terminal: its agent runs in crowd's runner, which streams
// structured events. This view draws them: streamed replies as markdown,
// thinking, tool rows grouped per run, folded finished runs, a status line
// with what the agent is doing and its working timer, and a composer that
// sends through `send`.
//
// It is the only view an SDK session gets. It never touches the Chat view's
// preference (`crow.chat.view`) or its transcript poll; Chat stays the
// terminal sessions' structured view, unchanged.
//
//   - Dispatch: `applySessionView()` (switcher.js selectSession) picks this
//     view or Chat by `sessionUsesAgentView(s)`. The router rewrites an SDK
//     session's /chat and /t/<id> URLs to the bare one, and a runtime switch
//     seen in list-sessions dispatches again (`onAgentViewSessions`).
//   - Data: one subscription through agent-stream.js's `subscribeAgentEvents`,
//     which owns the cursor, replays, snapshots, deltas and reconnects. Items
//     are kept per open session, keyed by id. Catch-up is held until the
//     stream syncs and renders once; live updates render once per frame.
//   - Status: `doing_now`, `working_since` and `running_subagents` come from
//     list-sessions (crowd derives them); the view never works them out from
//     items. While subagents run, items only name the one at work. The
//     status line above the composer is the one working indicator: the main
//     thread's timeline has no "Working for" row (crow#1687). Only a
//     subagent's thread has one, timing the subagent.
//   - Rows: agent-timeline.js derives and draws them; agent-tools.js gives
//     tool calls typed rows and draws the Tasks panel (crow#1628).
//   - Requests: agent-requests.js draws approvals and questions and answers
//     them (crow#1630); this file holds them and calls it after each render.
//   - Threads (crow#1629): the URL names the thread on screen, the main one
//     or a subagent's (`#/sessions/<id>/thread/<item id>`). A subagent's
//     thread is read-only, under a bar agent-subagents.js draws. Switching
//     keeps the stream; the main thread keeps its nodes and its scroll.
//   - Composer controls (Stop, steer or queue, the queue, pickers, images,
//     the context meter): agent-composer.js, through the `agentComposer*`
//     hooks below (crow#1631).
//   - Background work (crow#1698): `task.updated` events, and the snapshot's
//     `tasks`, are kept per task id. What runs is crowd's `background_tasks`;
//     the tasks only add what it doesn't carry (the launching call, a
//     subagent's progress, how a task ended). With no turn open the status
//     line says what runs, with Details and Stop (agent-background.js).
//   - History (crow#1732): the subscribe's snapshot is the main thread's
//     newest page alone. Older pages, and each subagent's thread, come from
//     `get-agent-snapshot` (agent-history.js) and go in by ordinal
//     (`agentMergeRows`). A later snapshot (a reset, a reopened socket) keeps
//     the pages already loaded, and the view fetches what it missed between
//     them; it starts over only when it missed more than that can cover.
//     Each open request's call and the calls above it come beside the page
//     (`request_items`), so an approval a subagent asks for shows its command
//     and its subagent before that subagent's thread is loaded. So does what
//     is still at work above the page (`open_items`): a running call shows
//     running, and ends in its place, however small the first page. One it
//     had no room for is named (`open_items_left_out`), and stays if held.
//   - Suggested next message (crow#1734): `suggestion.updated`, and the
//     snapshot's status row, set `view.suggestion`; a new turn, a
//     `session.started` or a send clears it. agent-suggestion.js shows it in
//     the empty composer and puts it in the box when taken.
//   - The harness (crow#1873): the snapshot's status row and each
//     `session.started` name the session's harness (`claude`, `codex`,
//     `opencode`, `grok`, `antigravity`) and
//     what it can do (`capabilities`). Tool rows and cards read each call
//     through that harness's reader (agent-tools.js), and the composer hides
//     a control the capabilities say the harness lacks (`agentCan`).

function sessionUsesAgentView(s) {
  return !!s && s.agent_runtime === 'sdk';
}

// The open session's state, or null while the view is closed.
let agentView = null;
// Unsent composer text per session.
const agentDrafts = new Map();
// Renders so far; tests read it to check that a replay renders once.
let agentRenderCount = 0;

function newAgentViewState(sessionId) {
  return {
    sessionId,
    stream: null,
    // item_id → the latest item snapshot, and ids in the session's order:
    // by ordinal where a snapshot or a page gave one, live items after the
    // item they followed (crow#1732).
    items: new Map(),
    order: [],
    // item_id → its ordinal, for the items a snapshot or a page brought.
    // Items first seen live have none: they are newer than every page.
    ordinals: new Map(),
    // Items held only because they came beside a page (the task list, an
    // open request's call and the calls above it), not in one: they may sit
    // anywhere in the history, so holding one says nothing about whether a
    // page meets what the view holds.
    carried: new Set(),
    // The session_seq of the newest event or snapshot taken: how far behind
    // a later snapshot finds the view.
    seenSeq: null,
    // item_id → the session_seq of the copy held, so a page read before a
    // live update doesn't put an older copy back.
    itemSeq: new Map(),
    // Thread ('main', or a subagent's task call id) → its pager: how far
    // back it is loaded, and the page on its way (agent-history.js).
    pages: new Map(),
    // How large the next older page is asked for (agent-history.js).
    pageBytes: AGENT_FIRST_PAGE_BYTES,
    // The page request on its way, if any: one at a time.
    paging: null,
    // Bumped when the model starts over, so a page answer for the old one
    // is dropped.
    generation: 0,
    // Set when a page went in above what is on screen: the next render
    // keeps the reader where they were.
    anchorTop: false,
    // The items then held only from beside a page: no place to measure from.
    anchorBeside: new Set(),
    // turn_id → { status, started_at, ended_at, duration_ms, failure, imported,
    // cause }
    turns: new Map(),
    // task_id → the latest `task.updated` snapshot (crow#1695), and the
    // session_seq it came at, so the newest subagent progress can be found.
    tasks: new Map(),
    taskSeq: new Map(),
    // Background work (agent-background.js): stops in flight or refused, by
    // task id ('*' for Stop all), and whether Details is open.
    stops: new Map(),
    backgroundOpen: false,
    // request_id → the open request.
    requests: new Map(),
    // What the latest snapshot couldn't carry for its open requests
    // (agentLeftOutOf, crow#1873): a change's files the card says it can't
    // show.
    requestItemsLeftOut: new Set(),
    // request_id → a request this view saw settle, for its outcome.
    resolved: new Map(),
    // False until the first subscribe syncs: the log shows "Loading…".
    synced: false,
    error: null,
    // Row key → { node, sig, type }: what the log drew last.
    nodes: new Map(),
    // Keys of the folds, groups and calls the reader opened.
    open: new Set(),
    framePending: false,
    // Pinned to the bottom until the reader scrolls up.
    stuck: true,
    sessionSig: null,
    sending: false,
    sendError: null,
    // The main conversation's most recently updated task list, { id, seq },
    // and whether the Tasks panel is open.
    todoList: null,
    tasksOpen: false,
    // The conversation's working directory (session.started), when the
    // session row has no worktree path.
    cwd: null,
    // The folder tool rows show paths relative to, as last drawn.
    root: null,
    // The thread on screen: null for the main one, else the item id of the
    // subagent's task tool call. `syncAgentThread` sets it from the URL.
    thread: null,
    // The main thread's nodes while a subagent's thread is up.
    mainNodes: null,
    // Thread ('' for the main one) → { top, stuck }: where the reader left it.
    threadScroll: new Map(),
    // Put back by the next render: a scroll position, and a request card or
    // row to bring into view ({ thread, requestId, itemId }).
    restoreScroll: null,
    focus: null,
    // The thread switches this view pushed, newest last ({ from, to } hashes),
    // so its Back can step back through history instead of adding to it.
    trail: [],
    // The suggested next message ({ text, turn_id }), until a turn starts
    // (crow#1734, agent-suggestion.js).
    suggestion: null,
    // The harness behind the conversation and what it can do (crow#1873),
    // from the snapshot's status row and each `session.started`. Null until
    // a runner has started the conversation.
    harness: null,
    capabilities: null,
    // The snapshot's `usage_total` ({ tokens }),
    // and turn_id → the tokens it counted that turn at (crow#1873,
    // `agentSessionUsage`). Null from a crowd that sends none.
    usageTotal: null,
    usageCounted: new Map(),
  };
}

// ---------------------------------------------------------------------------
// The harness (crow#1873)
// ---------------------------------------------------------------------------

// The harness each agent kind runs on the SDK runtime, for a session whose
// own harness the view hasn't heard yet (the Inbox, a session not open).
const AGENT_HARNESS_OF_KIND = { 'claude-code': 'claude', codex: 'codex', opencode: 'opencode', grok: 'grok', antigravity: 'antigravity' };

// Takes the harness and capabilities a snapshot's status row or a
// `session.started` names. Returns whether either changed.
function agentSetHarness(view, from) {
  if (!view || !from || typeof from !== 'object') return false;
  const harness = typeof from.harness === 'string' && from.harness ? from.harness : null;
  const caps = from.capabilities && typeof from.capabilities === 'object' ? from.capabilities : null;
  if (!harness && !caps) return false;
  const changed = (harness && harness !== view.harness)
    || (caps && JSON.stringify(caps) !== JSON.stringify(view.capabilities));
  if (harness) view.harness = harness;
  if (caps) view.capabilities = caps;
  return !!changed;
}

// The harness of a session: the open view's, once it has heard it, else the
// one its agent kind runs on. Null for a session the view can't place.
function agentHarnessForSession(sessionId) {
  if (agentView && agentView.sessionId === sessionId && agentView.harness) return agentView.harness;
  const s = typeof sessions !== 'undefined' && Array.isArray(sessions) ? sessions.find((x) => x.id === sessionId) : null;
  return (s && AGENT_HARNESS_OF_KIND[s.agent_kind]) || null;
}

// Whether the session's harness does `flag` of its `group` of capabilities
// (`agentCan(view, 'turns', 'supports_active_steering')`). Only an explicit
// false says no: before a runner has started the conversation, and from a
// crowd older than crow#1868, every control shows, as it did.
function agentCan(view, group, flag) {
  const caps = view && view.capabilities;
  const g = caps && typeof caps[group] === 'object' ? caps[group] : null;
  return !(g && g[flag] === false);
}

// Harnesses whose turns never carry `cost_usd` (crow#1873): Codex reports
// tokens only, so the header shows no estimated cost for it. Any other
// harness keeps the chip whatever its turns carry: Claude leaves the cost
// out of a resumed query's first result on purpose (runtime-events.mjs), so
// a missing cost says nothing about Claude.
const AGENT_HARNESSES_WITHOUT_COST = new Set(['codex']);

// Whether a session's harness reports no cost: its view's harness once that
// knows it, else the session row's agent kind, so the header can tell before
// the view has synced (crow#1873 review).
function agentHarnessReportsNoCost(sessionId) {
  return AGENT_HARNESSES_WITHOUT_COST.has(agentHarnessForSession(sessionId));
}

// The open SDK session's runtime usage, for the header (session-header.js):
// { tokens, context: { used_tokens, window_tokens } | null, noCost }.
// `noCost`: the session's harness reports no cost (by the harness, which the
// view knows before any turn ends, never by what the turns held carry). Null
// unless the view is open on the session and synced.
//
// `tokens` is the whole session's, whatever page of turns is loaded: the
// snapshot's `usage_total`, read by crowd from every turn, plus what each
// turn held has used since (`agentUsageDelta`). Without that total (a crowd
// older than crow#1873, or a stream that only replayed), the turns held are
// summed when they are the whole conversation; else `tokens` is null, and
// the header leaves it out rather than show part of it as the total.
function agentSessionUsage(sessionId) {
  const view = agentView;
  if (!view || view.sessionId !== sessionId || !view.synced) return null;
  const base = view.usageTotal;
  let tokens = base ? base.tokens : 0;
  for (const [id, t] of view.turns) tokens += base ? agentUsageDelta(view, id, t) : agentTurnTokens(t);
  if (!base) {
    // No snapshot means the stream replayed from the session's start; a
    // snapshot's page with older items left means part of it.
    const main = view.pages && view.pages.get('main');
    if (main && main.more) tokens = null;
  }
  const s = sessions.find((x) => x.id === sessionId) || {};
  const held = typeof agentComposerOpenState !== 'undefined' && agentComposerOpenState
    && agentComposerOpenState.sessionId === sessionId ? agentComposerOpenState.usage : null;
  const ctx = held || (s.agent_runner && s.agent_runner.context) || null;
  const context = ctx && typeof ctx.used_tokens === 'number'
    ? { used_tokens: ctx.used_tokens, window_tokens: typeof ctx.window_tokens === 'number' ? ctx.window_tokens : null }
    : null;
  return { tokens, context, noCost: agentHarnessReportsNoCost(sessionId) };
}

// What a turn used: its input and output tokens, 0 before it reports usage.
function agentTurnTokens(t) {
  const u = t && t.usage;
  if (!u || typeof u !== 'object') return 0;
  return (Number(u.total_input_tokens) || 0) + (Number(u.output_tokens) || 0);
}

// What a turn used beyond what the snapshot's total already counts. Every
// turn held when the snapshot came, and every one a page adds, counts in it
// as it stood (`view.usageCounted`); a turn started since counts in full.
function agentUsageDelta(view, id, t) {
  const counted = view.usageCounted.get(id);
  return agentTurnTokens(t) - (typeof counted === 'number' ? counted : 0);
}

// Takes a snapshot's `usage_total` (crow#1873): what every turn of the
// session used up to it. The turns held now are all in it, as they stand.
function agentTakeUsageTotal(view, total) {
  view.usageTotal = total && typeof total === 'object' && typeof total.tokens === 'number'
    ? { tokens: total.tokens } : null;
  view.usageCounted = new Map();
  for (const [id, t] of view.turns) view.usageCounted.set(id, agentTurnTokens(t));
}

function agentViewOpen() {
  const app = document.getElementById('app');
  return !!app && app.classList.contains('agent-active');
}

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------

// The open session's view: this one for an SDK session, else Chat (which
// shows the terminal when Chat is off), exactly as before.
function applySessionView() {
  const s = selectedId && !selectedBoard ? sessions.find((x) => x.id === selectedId) : null;
  if (sessionUsesAgentView(s)) { applyAgentView(); return; }
  leaveAgentView();
  if (typeof applyChatView === 'function') applyChatView();
}

function applyAgentView() {
  const app = document.getElementById('app');
  if (!app) return;
  if (!selectedId || selectedBoard) { leaveAgentView(); return; }
  // Chat stands down the way it does when it closes, without changing its
  // preference: the next terminal session opens in Chat again if it was on.
  app.classList.remove('chat-active');
  if (typeof stopChatPoll === 'function') stopChatPoll();
  if (typeof stopChatSpeech === 'function') stopChatSpeech();
  if (typeof cancelChatFollow === 'function') cancelChatFollow();
  if (typeof closeChatMenu === 'function') closeChatMenu();
  app.classList.add('agent-active');
  dictationLeave();
  ensureAgentDom();
  if (!agentView || agentView.sessionId !== selectedId) openAgentSession(selectedId);
  syncAgentThread();
  renderAgentStatus();
  scheduleAgentRender();
}

// Leaving for a terminal session, a board or home: close the subscription.
function leaveAgentView() {
  const app = document.getElementById('app');
  const was = !!app && app.classList.contains('agent-active');
  if (app) app.classList.remove('agent-active');
  dictationLeave();
  closeAgentSession();
  // The terminal was display:none while this view was up — refit it.
  if (was && typeof fitTerminal === 'function') setTimeout(fitTerminal, 30);
}

// list-sessions changed (sidebar.js refreshSessions). A runtime switch flips
// the open session's view; otherwise the status line and the timeline follow
// crowd's `doing_now` and `working_since`.
function onAgentViewSessions() {
  if (!selectedId || selectedBoard) return;
  const s = sessions.find((x) => x.id === selectedId);
  if (!s) return;
  const wants = sessionUsesAgentView(s);
  if (wants !== agentViewOpen()) { redispatchSessionView(s); return; }
  if (!wants || !agentView) return;
  renderAgentStatus();
  // crowd's queue too: a component's button reads Queued from it (crow#1638).
  const queued = (s.agent_queue && Array.isArray(s.agent_queue.entries) ? s.agent_queue.entries : []).map((e) => e && e.text);
  const sig = [s.doing_now || '', s.working_since || '', JSON.stringify(s.pending_request || null),
    s.name || '', JSON.stringify(queued)].join('|');
  if (agentView.sessionSig !== sig) {
    agentView.sessionSig = sig;
    scheduleAgentRender();
  }
}

function redispatchSessionView(s) {
  if (sessionUsesAgentView(s)) {
    navigate({ view: 'session', sessionId: s.id }, { replace: true });
    applyAgentView();
  } else {
    leaveAgentView();
    navigate({
      view: 'session', sessionId: s.id,
      terminalId: activeTerminal ? activeTerminal.id : null,
      chat: typeof chatViewShown === 'function' && chatViewShown(),
    }, { replace: true });
    if (typeof applyChatView === 'function') applyChatView();
  }
  // Either way its terminals changed: the agent's window closed or opened.
  if (typeof refreshTerminals === 'function') Promise.resolve(refreshTerminals()).catch(() => {});
  if (typeof renderHeader === 'function') renderHeader(s);
}

// ---------------------------------------------------------------------------
// Subscription and the item model
// ---------------------------------------------------------------------------

function openAgentSession(sessionId) {
  closeAgentSession();
  const view = newAgentViewState(sessionId);
  agentView = view;
  const log = document.getElementById('agent-log');
  if (log) log.textContent = '';
  const jump = document.getElementById('agent-jump');
  if (jump) jump.hidden = true;
  const input = document.getElementById('agent-input');
  if (input) {
    input.value = agentDrafts.get(sessionId) || '';
    agentAutosize(input);
    agentMaybeFocus(input);
  }
  renderAgentSendState();
  if (typeof agentComposerOpen === 'function') agentComposerOpen(sessionId);
  if (typeof subscribeAgentEvents !== 'function') return;
  // Handlers of a stream this view has since dropped do nothing.
  const mine = (fn) => (...args) => { if (agentView === view) fn(view, ...args); };
  view.stream = subscribeAgentEvents(sessionId, {
    onSnapshot: mine(agentOnSnapshot),
    onEvent: mine(agentOnEvent),
    onSync: mine(agentOnSync),
    onError: mine(agentOnError),
  });
}

function closeAgentSession() {
  const view = agentView;
  if (!view) return;
  if (typeof agentRequestsClosed === 'function') agentRequestsClosed(view);
  const input = document.getElementById('agent-input');
  if (input) agentDrafts.set(view.sessionId, input.value);
  agentView = null;
  if (typeof agentComposerClose === 'function') agentComposerClose();
  if (view.stream && typeof view.stream.unsubscribe === 'function') view.stream.unsubscribe();
  const log = document.getElementById('agent-log');
  if (log) log.textContent = '';
  const status = document.getElementById('agent-status');
  if (status) { status.textContent = ''; status.__sig = null; }
  if (typeof renderAgentBackground === 'function') renderAgentBackground(null, null);
  if (typeof renderAgentTasks === 'function') renderAgentTasks(null);
  if (typeof renderAgentThreadChrome === 'function') renderAgentThreadChrome(null);
}

// `seq` orders updates (the event's session_seq, or a snapshot row's
// updated_session_seq); without one the update counts as the newest.
function agentUpsertItem(view, item, seq) {
  if (!item || !item.item_id) return;
  if (!view.items.has(item.item_id)) view.order.push(item.item_id);
  view.items.set(item.item_id, item);
  if (typeof seq === 'number') view.itemSeq.set(item.item_id, seq);
  if (item.kind === 'todo_list' && !item.parent_item_id) {
    const held = view.todoList;
    const at = typeof seq === 'number' ? seq : (held ? held.seq + 1 : 0);
    if (!held || at >= held.seq) view.todoList = { id: item.item_id, seq: at };
  }
}

function agentSetTurn(view, turnId, patch) {
  if (!turnId) return;
  view.turns.set(turnId, Object.assign({ turn_id: turnId }, view.turns.get(turnId) || {}, patch));
}

// A task's latest snapshot replaces the one held (crow#1695): a reader never
// merges fields. `seq` orders them; a snapshot's tasks come at its seq.
function agentSetTask(view, task, seq) {
  if (!task || typeof task.task_id !== 'string' || !task.task_id) return;
  view.tasks.set(task.task_id, task);
  view.taskSeq.set(task.task_id, typeof seq === 'number' ? seq : 0);
}

// Empties the model: what a first snapshot starts from, and what a snapshot
// that can't join the pages held starts over from.
function agentResetModel(view) {
  view.items = new Map();
  view.order = [];
  view.ordinals = new Map();
  view.itemSeq = new Map();
  view.carried = new Set();
  view.turns = new Map();
  view.tasks = new Map();
  view.taskSeq = new Map();
  view.pages = new Map();
  view.paging = null;
  view.generation += 1;
}

// A snapshot row's turn, as the view keeps it.
function agentTurnFromRow(t) {
  return {
    turn_id: t.turn_id, status: t.status, user_item_id: t.user_item_id || null,
    started_at: t.started_at || null, ended_at: t.ended_at || null,
    duration_ms: typeof t.duration_ms === 'number' ? t.duration_ms : null, failure: t.failure || null,
    imported: t.imported === true, cause: t.cause || null,
    // What the turn used: the header's tokens read it (crow#1873).
    usage: t.usage && typeof t.usage === 'object' ? t.usage : null,
    // Its place among the session's turns. A turn seen only live has none.
    ordinal: typeof t.ordinal === 'number' ? t.ordinal : null,
  };
}

// Puts a snapshot's or a page's turns into the model and keeps the turns in
// the session's order, whatever order their pages load in: the composer and
// the status line read the last one as the current turn. A turn held takes a
// snapshot's row, but keeps its own against a page's (`fromPage`), which may
// be older. A turn not held goes after the last one it follows. Turns seen
// live since have no ordinal: a page's turn is older than those, a
// snapshot's newer. Returns the ids that weren't held.
function agentPlaceTurns(view, rows, fromPage) {
  const fresh = [];
  for (const t of rows || []) {
    if (!t || !t.turn_id) continue;
    const held = view.turns.get(t.turn_id);
    const turn = agentTurnFromRow(t);
    if (!held) fresh.push(turn);
    else if (!fromPage) view.turns.set(t.turn_id, turn);
    else if (held.ordinal == null) held.ordinal = turn.ordinal;
  }
  if (!fresh.length) return [];
  const order = [...view.turns.values()];
  for (const turn of fresh) {
    let to = turn.ordinal == null && !fromPage ? order.length : 0;
    if (turn.ordinal != null) {
      for (let i = order.length; i > 0 && !to; i--) {
        if (order[i - 1].ordinal != null && order[i - 1].ordinal < turn.ordinal) to = i;
      }
      while (!fromPage && to < order.length && order[to].ordinal == null) to++;
    }
    order.splice(to, 0, turn);
  }
  view.turns = new Map(order.map((t) => [t.turn_id, t]));
  return fresh.map((t) => t.turn_id);
}

// Puts a snapshot's or a page's rows ({ item, ordinal, updated_session_seq })
// into the model (crow#1732). An item held takes the row's copy, unless
// `keepNewer` and the copy held came at a later session_seq (a page read
// while live events were on their way). An item not held goes in by its
// ordinal. Returns how many went in that weren't held.
function agentMergeRows(view, rows, keepNewer) {
  const fresh = [];
  for (const row of rows || []) {
    if (!row || !row.item || !row.item.item_id) continue;
    const id = row.item.item_id;
    if (typeof row.ordinal === 'number') view.ordinals.set(id, row.ordinal);
    view.carried.delete(id);
    const seq = typeof row.updated_session_seq === 'number' ? row.updated_session_seq : null;
    if (!view.items.has(id)) { fresh.push(row); continue; }
    const held = view.itemSeq.get(id);
    if (keepNewer && seq != null && typeof held === 'number' && held > seq) continue;
    agentUpsertItem(view, row.item, seq != null ? seq : row.ordinal);
    agentSeedStream(view, view.items.get(id));
  }
  fresh.sort((a, b) => (a.ordinal || 0) - (b.ordinal || 0));
  for (const row of fresh) {
    agentUpsertItem(view, row.item, typeof row.updated_session_seq === 'number' ? row.updated_session_seq : row.ordinal);
    agentSeedStream(view, row.item);
  }
  if (fresh.length) agentSortOrder(view);
  return fresh.length;
}

// Items that come beside a page rather than in it (the task list, an open
// request's call and the calls above it): merged like a page's, and marked
// carried until a page brings them. One held from a page or live stays
// unmarked.
function agentMergeCarried(view, rows) {
  const carried = (rows || []).filter((r) => r && r.item && r.item.item_id)
    .map((r) => r.item.item_id).filter((id) => !view.items.has(id) || view.carried.has(id));
  agentMergeRows(view, rows, false);
  for (const id of carried) view.carried.add(id);
}

// Drops the open items held only from beside an earlier page, before a later
// snapshot merges. They sit where nothing is loaded, so once the snapshot
// doesn't name one again, nothing says how it ended: it would stay drawn as
// running. The older page that holds it brings it back. One the snapshot had
// no room for (`open_items_left_out`, `request_items_left_out`) is still at
// work, and stays.
function agentDropCarriedOpen(view, snap) {
  const working = new Set([].concat(snap.open_items_left_out || [], snap.request_items_left_out || []));
  const drop = new Set([...view.carried].filter((id) => {
    const item = view.items.get(id);
    return item && AGENT_OPEN_ITEM.has(item.status) && !working.has(id);
  }));
  if (!drop.size) return;
  for (const id of drop) {
    view.items.delete(id);
    view.ordinals.delete(id);
    view.itemSeq.delete(id);
    view.carried.delete(id);
  }
  view.order = view.order.filter((id) => !drop.has(id));
}

// Orders the items by ordinal. An item with none (first seen live, or a
// notice) stays right after the item it followed: it was newer than that
// one. Ordinals are the session's, across threads, and a thread's rows draw
// on their own, so only the order within one thread counts: there, every
// item a page of that thread can still bring that the view doesn't hold is
// older than the items seen live (a thread's newest page holds every item
// of it from its oldest on). Across threads the order is only approximate.
function agentSortOrder(view) {
  let key = -Infinity;
  const keyed = view.order.map((id, index) => {
    const ordinal = view.ordinals.get(id);
    if (typeof ordinal === 'number') key = ordinal;
    return { id, key, index };
  });
  keyed.sort((a, b) => (a.key - b.key) || (a.index - b.index));
  view.order = keyed.map((k) => k.id);
}

// A running item a page brought, into the stream's own copies, so a text
// delta for it appends to its whole text (agent-stream.js).
function agentSeedStream(view, item) {
  const stream = view.stream;
  if (!item || item.status !== 'running' || !stream || !(stream.items instanceof Map)) return;
  if (!stream.items.has(item.item_id)) stream.items.set(item.item_id, item);
}

// The subscribe's snapshot: the main thread's newest page (crow#1732), and
// what is true now (open requests and their calls, live tasks, the task
// list). It renders at sync. A later one (a reset, a reopened socket) keeps
// the pages already loaded: when it holds an item the view has, or is the
// whole thread, it joins them; else it lies above them all, and when the
// view is only a little behind it fetches the stretch between
// (agent-history.js `agentSnapshotKeeps`). Else the view starts over from it.
function agentOnSnapshot(view, snapshot) {
  const snap = snapshot || {};
  const rows = (snap.items || []).filter((r) => r && r.item && r.item.item_id);
  const at = typeof snap.snapshot_session_seq === 'number' ? snap.snapshot_session_seq : 0;
  const keeps = typeof agentSnapshotKeeps === 'function'
    ? agentSnapshotKeeps(view, rows, snap)
    : { meets: !snap.has_more_before, gap: false };
  if (!(keeps.meets || keeps.gap) || !view.items.size) agentResetModel(view);
  agentDropCarriedOpen(view, snap);
  view.requests = new Map();
  view.todoList = null;
  // The live tasks, and the ended ones the page's calls launched or its
  // turns woke on: what the events before the page said about them. A task
  // held as running that the snapshot doesn't name has ended since.
  for (const [id, t] of [...view.tasks]) {
    if (t && t.status === 'running') { view.tasks.delete(id); view.taskSeq.delete(id); }
  }
  for (const t of snap.tasks || []) agentSetTask(view, t, at);
  agentMergeRows(view, rows, false);
  // The current task list comes with the snapshot whether or not its item is
  // in the page: a list keeps the ordinal of the call that started it, so a
  // long run pushes it out of the newest items (crow#1628). So does each
  // open request's call, and the calls above it: a subagent's call is never
  // in the main thread's page, and the request bar reads its command and
  // its subagent from them. And so does what still works above the page.
  const held = new Set(rows.map((r) => r.item.item_id));
  const beside = [snap.task_list].concat(snap.request_items || [], snap.open_items || [])
    .filter((r) => r && r.item && r.item.item_id && !held.has(r.item.item_id));
  agentMergeCarried(view, beside);
  view.requestItemsLeftOut = agentLeftOutOf(snap);
  agentPlaceTurns(view, snap.turns, false);
  // What every turn used, the ones the page leaves out too (crow#1873).
  agentTakeUsageTotal(view, snap.usage_total);
  for (const r of snap.open_requests || []) {
    const req = r && r.request ? r.request : r;
    if (req && req.request_id) view.requests.set(req.request_id, req);
  }
  // The harness and its capabilities, from the latest session.started
  // (crow#1868), even once that event is pruned.
  agentSetHarness(view, snap.status);
  // crowd keeps the latest suggestion on the status row (crow#1734).
  view.suggestion = typeof agentSuggestionOf === 'function'
    ? agentSuggestionOf(snap.status && snap.status.prompt_suggestion) : null;
  // A running item held from before is the stream's to update again.
  for (const item of view.items.values()) agentSeedStream(view, item);
  if (typeof agentPagesOnSnapshot === 'function') agentPagesOnSnapshot(view, snap, keeps);
  view.seenSeq = at;
}

// One event. Catch-up (the stream is still awaiting its subscribe) only
// updates the model; the stream's sync renders it all at once.
function agentOnEvent(view, event, stream) {
  if (!event) return;
  const seq = event.session_seq;
  if (typeof seq === 'number' && (view.seenSeq == null || seq > view.seenSeq)) view.seenSeq = seq;
  const p = event.payload || {};
  switch (event.type) {
    case 'item.upserted':
      agentUpsertItem(view, p, event.session_seq);
      break;
    case 'item.delta': {
      // The stream appended the text to its own copy of the item.
      const held = stream && stream.items && stream.items.get(p.item_id);
      if (held) agentUpsertItem(view, held, event.session_seq);
      break;
    }
    case 'session.started': {
      // Paths in tool rows read relative to it (agent-tools.js).
      if (typeof p.cwd === 'string' && p.cwd) view.cwd = p.cwd;
      // The harness and what it can do: rows, cards and controls follow it
      // (crow#1873).
      const harness = agentSetHarness(view, p);
      // A runner starting the conversation again, or a new one (`/clear`).
      if (!view.suggestion && !harness) return;
      view.suggestion = null;
      break;
    }
    case 'turn.started':
      // An earlier turn read back from the transcript (crow#1686) starts
      // already over: it folds like any finished turn and never reads working.
      // A turn the agent began on its own says why (`cause`): a task's end
      // woke it (crow#1695).
      agentSetTurn(view, p.turn_id, {
        status: p.status || 'running', user_item_id: p.user_item_id || null,
        started_at: event.at || null, ended_at: null, imported: p.imported === true,
        cause: p.cause || null,
      });
      // The suggestion was for the message that opened it.
      if (p.imported !== true) view.suggestion = null;
      break;
    case 'turn.completed': {
      // The harness's result names the cause for sure, and replaces the one
      // inferred at the start.
      const patch = {
        status: p.status || 'completed', ended_at: event.at || null,
        duration_ms: typeof p.duration_ms === 'number' ? p.duration_ms : null, failure: p.failure || null,
        usage: p.usage && typeof p.usage === 'object' ? p.usage : null,
      };
      if (p.cause) patch.cause = p.cause;
      agentSetTurn(view, p.turn_id, patch);
      break;
    }
    case 'task.updated':
      agentSetTask(view, p, event.session_seq);
      break;
    case 'suggestion.updated':
      view.suggestion = typeof agentSuggestionOf === 'function' ? agentSuggestionOf(p) : null;
      break;
    case 'request.opened':
      if (p.request_id) view.requests.set(p.request_id, p);
      break;
    case 'request.resolved':
      if (p.request_id) { view.requests.delete(p.request_id); view.resolved.set(p.request_id, p); }
      break;
    case 'notice':
      agentUpsertItem(view, {
        item_id: 'notice:' + (event.session_seq != null ? event.session_seq : view.order.length),
        turn_id: p.turn_id || null, kind: 'notice', status: 'completed',
        level: p.level || null, code: p.code || null, text: p.text || '',
      });
      break;
    default:
      // `usage.updated` feeds the context meter only.
      if (typeof agentComposerOnEvent === 'function') agentComposerOnEvent(view, event);
      return;
  }
  if (typeof agentComposerOnEvent === 'function') agentComposerOnEvent(view, event);
  if (!(stream && stream.awaiting)) scheduleAgentRender();
}

function agentOnSync(view) {
  view.synced = true;
  view.error = null;
  view.errorPermanent = false;
  if (typeof agentPagesOnSync === 'function') agentPagesOnSync(view);
  scheduleAgentRender();
}

// A permanent error (crow#1677) is shown as crowd worded it; any other is
// tried again by the stream.
function agentOnError(view, error) {
  view.error = (error && error.message) || String(error || 'error');
  view.errorPermanent = agentStreamErrorIsPermanent(error);
  scheduleAgentRender();
}

function agentPlaceholderText(view) {
  if (!view.error) return 'Loading…';
  if (view.errorPermanent) return 'Couldn’t load this session’s events: ' + view.error;
  return 'Couldn’t load this session’s events. Retrying…';
}

// markdown-it arrived (agent-timeline.js): draw the replies again.
function onAgentMarkdownReady() {
  scheduleAgentRender();
  // A plan on the Inbox board too (inbox.js, crow#1714).
  if (typeof inboxMarkdownReady === 'function') inboxMarkdownReady();
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

// One render per animation frame, however many events arrive.
function scheduleAgentRender() {
  const view = agentView;
  if (!view || view.framePending) return;
  view.framePending = true;
  const run = () => {
    view.framePending = false;
    if (agentView === view) renderAgentView();
  };
  if (typeof requestAnimationFrame === 'function') requestAnimationFrame(run);
  else setTimeout(run, 16);
}

function agentTimelineModel(view) {
  const s = sessions.find((x) => x.id === view.sessionId) || {};
  const entries = view.order.map((id) => view.items.get(id)).filter(Boolean);
  return {
    entries: typeof agentRequestEntries === 'function' ? agentRequestEntries(view, entries) : entries,
    thread: view.thread,
    turns: view.turns,
    doingNow: s.doing_now || null,
    workingSince: s.working_since || null,
    approvalPending: view.requests.size > 0 || !!s.pending_request,
    requests: [...view.requests.values()],
    // Crowd's queued messages: a component's button reads Queued from them.
    queue: (s.agent_queue && Array.isArray(s.agent_queue.entries)) ? s.agent_queue.entries : [],
    // task_id → the latest task snapshot: a background command's card, a
    // subagent's progress and a wake's label read it (crow#1698).
    tasks: view.tasks,
  };
}

function renderAgentView() {
  const view = agentView;
  const log = document.getElementById('agent-log');
  if (!view || !log) return;
  // A thread the session doesn't have (a stale or mistyped link): the main
  // thread, in place of the URL. One whose items aren't loaded yet waits
  // for its newest page first (crow#1732).
  if (view.synced && view.thread && !agentThreadKnown(view, view.thread)
    && !(typeof agentThreadPending === 'function' && agentThreadPending(view, view.thread))) {
    navigate({ view: 'session', sessionId: view.sessionId }, { replace: true });
    syncAgentThread();
    return;
  }
  agentRenderCount += 1;
  let rows;
  if (!view.synced) {
    rows = [{ type: 'placeholder', key: 'placeholder',
      text: agentPlaceholderText(view) }];
  } else if (view.thread && typeof agentThreadRows === 'function') {
    rows = agentThreadRows(agentTimelineModel(view));
  } else {
    rows = agentBuildTimeline(agentTimelineModel(view));
  }
  // The top says where it stands: older messages loading, or the start
  // (agent-history.js).
  if (view.synced && typeof agentHistoryRows === 'function') rows = agentHistoryRows(view, rows);
  if (view.synced && !view.thread && !rows.length) {
    rows = [{ type: 'placeholder', key: 'empty', text: 'No messages yet. Send one to start.' }];
  }
  const seen = new Set();
  // Tool rows show paths relative to it, so a row redraws when it changes.
  view.root = agentSessionRoot(view);
  // Fold, group and call keys are per thread: one turn's folds in the main
  // thread and in a subagent's open on their own.
  const prefix = view.thread ? 'thread:' + view.thread + '/' : '';
  // A page went in: what is on screen stays where it is.
  const anchor = view.anchorTop && !view.stuck ? agentScrollAnchor(view, log, prefix) : null;
  view.anchorTop = false;
  agentReconcile(log, rows, view, prefix, seen);
  if (anchor) agentKeepScroll(log, anchor);
  for (const key of [...view.nodes.keys()]) if (!seen.has(key)) view.nodes.delete(key);
  if (typeof renderAgentTasks === 'function') renderAgentTasks(view.synced ? view : null);
  agentTickNow();
  if (view.restoreScroll) {
    log.scrollTop = view.restoreScroll.top;
    view.restoreScroll = null;
  }
  // The request bar and question panel first: they size the log, and a
  // focus may land in the panel.
  if (typeof renderAgentRequests === 'function') renderAgentRequests(view);
  if (view.focus && view.focus.thread === view.thread && view.synced) agentApplyFocus(view, log);
  if (view.stuck) log.scrollTop = log.scrollHeight;
  const jump = document.getElementById('agent-jump');
  if (jump) jump.hidden = view.stuck;
  if (typeof renderAgentThreadChrome === 'function') renderAgentThreadChrome(view);
  renderAgentStatus();
  // Near the top: the next older page (agent-history.js).
  if (typeof agentMaybeLoadOlder === 'function') agentMaybeLoadOlder(view);
}

// Where the reader is before a page goes in: the first row on screen below
// the history row (older pages go in right under it, so it and any prompt
// above it move off), and the scroll. A page that filled a stretch the view
// missed goes in further down: above what is on screen, or below it. A row
// with an item from beside the page is no place to measure from: the page
// goes in below it. With only such rows on screen, the distance from the
// bottom stays.
function agentScrollAnchor(view, log, prefix) {
  const at = { scrollTop: log.scrollTop, height: log.scrollHeight, node: null, top: 0 };
  const kids = Array.from(log.children);
  const history = view.nodes.get(prefix + 'history');
  const from = history ? kids.indexOf(history.node) + 1 : 0;
  const viewTop = log.getBoundingClientRect().top;
  for (let i = from; i < kids.length; i++) {
    const rect = kids[i].getBoundingClientRect();
    if (rect.bottom > viewTop && !agentRowDrawsAny(kids[i], view.anchorBeside)) { at.node = kids[i]; at.top = rect.top; break; }
  }
  return at;
}

// Whether a row draws one of the items `ids`.
function agentRowDrawsAny(node, ids) {
  if (!ids.size) return false;
  if (ids.has(node.dataset.itemId)) return true;
  for (const n of node.querySelectorAll('[data-item-id]')) if (ids.has(n.dataset.itemId)) return true;
  return false;
}

// That row back where it was. The browser's own scroll anchoring may have
// moved the scroll already: only what is left of the shift is added. Without
// the row (it went), the distance from the bottom stays.
function agentKeepScroll(log, anchor) {
  if (anchor.node && anchor.node.parentNode === log) {
    const shift = anchor.node.getBoundingClientRect().top - anchor.top;
    if (shift) log.scrollTop += shift;
  } else {
    log.scrollTop = anchor.scrollTop + (log.scrollHeight - anchor.height);
  }
}

// ---------------------------------------------------------------------------
// Threads (crow#1629)
// ---------------------------------------------------------------------------

// The thread the URL names for the open session: null for its main thread.
function agentRoutedThread() {
  if (!agentView || typeof currentRoute !== 'function') return null;
  const r = currentRoute();
  return r && r.view === 'session' && r.sessionId === agentView.sessionId ? r.threadId || null : null;
}

function agentThreadShown() { return !!(agentView && agentView.thread); }

// A subagent's launch is loaded, or (when it is older than the loaded items)
// some of its own items are. One with neither may still have items crowd
// hasn't sent: agent-history.js fetches its newest page before the view
// gives up on it (`agentThreadPending`).
function agentThreadKnown(view, id) {
  if (agentLaunchesSubagent(view.items.get(id))) return true;
  if (view.items.has(id)) return false;
  for (const item of view.items.values()) if (item.parent_item_id === id) return true;
  return false;
}

// A value for a quoted attribute selector.
function agentCssValue(v) {
  return window.CSS && CSS.escape ? CSS.escape(String(v)) : String(v).replace(/["\\]/g, '\\$&');
}

// Shows the thread the URL names. Called after the URL changed: by the router
// (Back, Forward, a link), by `applyAgentView`, and by the view's own links.
// The thread left behind keeps where it was scrolled, and the main thread its
// nodes too, so coming back finds it as it was.
function syncAgentThread() {
  const view = agentView;
  if (!view) return;
  // History moved under the trail (the browser's Back or Forward): drop the
  // steps that are no longer where we are.
  const here = location.hash || '#/';
  while (view.trail.length && view.trail[view.trail.length - 1].to !== here) view.trail.pop();
  const next = agentRoutedThread();
  if (next === view.thread) return;
  const log = document.getElementById('agent-log');
  view.threadScroll.set(view.thread || '', { top: log ? log.scrollTop : 0, stuck: view.stuck });
  if (!view.thread) view.mainNodes = view.nodes;
  view.thread = next;
  // A subagent's thread has no message box.
  dictationLeave();
  view.nodes = (!next && view.mainNodes) || new Map();
  if (!next) view.mainNodes = null;
  const back = view.threadScroll.get(next || '');
  view.restoreScroll = back || null;
  view.stuck = back ? back.stuck : true;
  if (log) {
    // A thread swaps the log's content in one go, not a frame later.
    renderAgentView();
  }
  // Words may have come while the box was hidden, where it can't be measured.
  const input = document.getElementById('agent-input');
  if (!next && input) agentAutosize(input);
}

// Opens a thread (null: the main one) as a new history entry, so Back
// returns to the thread it was opened from. `focus` names what to bring into
// view there: { requestId, itemId }.
function agentOpenThread(threadId, focus) {
  const view = agentView;
  if (!view) return;
  const from = location.hash || '#/';
  view.focus = focus ? Object.assign({ thread: threadId || null }, focus) : null;
  navigate({ view: 'session', sessionId: view.sessionId, threadId: threadId || null });
  const to = location.hash || '#/';
  if (to !== from) view.trail.push({ from, to });
  syncAgentThread();
}

// Goes to a thread up the chain (the bar's Back and breadcrumb): back through
// history when the entry behind this one is that thread, else as a new entry.
function agentGoToThread(threadId, focus) {
  const view = agentView;
  if (!view) return;
  const target = routeToHash({ view: 'session', sessionId: view.sessionId, threadId: threadId || null });
  const last = view.trail[view.trail.length - 1];
  if (last && last.from === target && last.to === (location.hash || '#/')) {
    view.trail.pop();
    view.focus = focus ? Object.assign({ thread: threadId || null }, focus) : null;
    // The hashchange this fires reaches the router, which syncs the view.
    history.back();
    return;
  }
  agentOpenThread(threadId, focus);
}

// Brings a request's card, or else a row, into view, opening the folds and
// groups around it.
function agentApplyFocus(view, log) {
  const focus = view.focus;
  view.focus = null;
  // An approval's card in the log (agent-requests.js marks it), or the
  // question panel showing that question, whose first option takes focus.
  let node = focus.requestId ? log.querySelector('[data-request="' + agentCssValue(focus.requestId) + '"]') : null;
  const panel = !node && focus.requestId ? document.getElementById('agent-question') : null;
  if (panel && !panel.hidden && panel.dataset.request === focus.requestId) {
    try { panel.scrollIntoView({ block: 'nearest' }); } catch (_) { panel.scrollIntoView(); }
    const first = panel.querySelector('.agent-question-option');
    if (first) first.focus();
    return;
  }
  if (!node && focus.itemId) node = log.querySelector('[data-item-id="' + agentCssValue(focus.itemId) + '"]');
  if (!node) return;
  for (let p = node.parentNode; p && p !== log; p = p.parentNode) {
    if (p.tagName === 'DETAILS' && !p.open) p.open = true;
  }
  view.stuck = false;
  try { node.scrollIntoView({ block: 'center' }); } catch (_) { node.scrollIntoView(); }
}

// Draws `rows` into `container`, keeping the node of every row whose
// signature didn't change and moving nodes only where the order did.
function agentReconcile(container, rows, view, prefix, seen) {
  const nodes = [];
  for (const row of rows) {
    const key = prefix + row.key;
    seen.add(key);
    const held = view.nodes.get(key);
    const sig = agentRowSig(row) + '|' + (view.root || '') + '|' + (view.harness || '');
    let node;
    if (held && held.type === row.type && held.sig === sig) {
      node = held.node;
    } else {
      node = agentRenderRow(row, agentRenderCtx(view, key, held && held.type === row.type ? held.node : null));
      view.nodes.set(key, { node, sig, type: row.type });
    }
    // Nested rows draw under their own prefix, so a node never moves between
    // containers.
    if (row.children && node.__agentBody) agentReconcile(node.__agentBody, row.children, view, key + '/', seen);
    nodes.push(node);
  }
  domPlaceChildren(container, nodes);
}

// The folder that tool rows show paths relative to: the session's worktree,
// else the conversation's working directory.
function agentSessionRoot(view) {
  const s = sessions.find((x) => x.id === view.sessionId);
  return (s && s.worktree_path) || view.cwd || null;
}

function agentRenderCtx(view, key, previous) {
  return {
    key,
    previous,
    root: view.root || null,
    // Rows read each call through this harness's reader (agent-tools.js).
    harness: view.harness || null,
    isOpen: (k) => view.open.has(k),
    setOpen: (k, open) => { if (open) view.open.add(k); else view.open.delete(k); },
  };
}

agentRowRenderers.placeholder = (row) => el('div', 'agent-placeholder', row.text);
// Drawn again when its words change: "Loading…", then why it didn't load.
agentRowSigs.placeholder = (row) => row.text;

// The status line above the composer: crowd's `doing_now`, and the working
// timer beside it. It is the session's one working indicator (crow#1687), and
// stays in view while the reader scrolls the log. Before the first turn event
// lands crowd has no `doing_now` yet, though `working_since` is set: the line
// reads "Working" then, so the start of a run is never blank. Empty when the
// session is idle. With no turn open and background work running, it says
// what runs instead, with Details and Stop (agent-background.js, crow#1698).
function renderAgentStatus() {
  const line = document.getElementById('agent-status');
  if (!line || !agentView) return;
  // The composer follows the row too: Stop, the queue, the options.
  if (typeof agentComposerOnSessions === 'function') agentComposerOnSessions();
  const s = sessions.find((x) => x.id === agentView.sessionId) || {};
  const background = typeof agentBackgroundStatus === 'function' && agentView.synced
    ? agentBackgroundStatus(agentView, s) : null;
  if (typeof renderAgentBackground === 'function') renderAgentBackground(agentView, background);
  if (background) return;
  let doing = s.doing_now || null;
  const since = s.working_since || null;
  // While subagents run: which, or how many (agent-subagents.js).
  const sub = typeof agentSubagentStatusLine === 'function' ? agentSubagentStatusLine(agentView, s) : null;
  if (sub) doing = sub.text;
  if (!doing && since && agentActiveRun(agentView.turns, since).active) doing = 'Working';
  const sig = String(doing) + '|' + String(since);
  if (line.__sig === sig) return;
  line.__sig = sig;
  line.classList.toggle('active', !!doing);
  // Drawn into the line as it stands, so its dot keeps pulsing as `doing_now`
  // moves (crow#1898).
  const fresh = document.createDocumentFragment();
  if (doing) {
    fresh.appendChild(el('span', 'agent-working-dot'));
    fresh.appendChild(el('span', 'agent-status-doing', doing));
    if (since) {
      fresh.appendChild(el('span', 'agent-status-sep', '·'));
      const t = el('span', 'agent-timer', '');
      t.dataset.since = since;
      fresh.appendChild(t);
    }
  }
  domMorphChildren(line, fresh);
  if (doing && since) agentTickNow();
}

// ---------------------------------------------------------------------------
// Timers. The view's timers (the status line's, a subagent thread's "Working
// for", a running command's, Stop's) are `[data-since]` nodes, like the
// sidebar rows' Working pills, so the sidebar's one-second ticker
// (session-row.js) moves them all: it writes only their text, never
// redraws the log, stops while the page is hidden and once no such node is
// left. The view writes its own nodes once when it draws them, then makes
// sure that ticker is running.
// ---------------------------------------------------------------------------

function agentTickNow() {
  const root = document.getElementById('agent-view');
  if (!root) return;
  const now = Date.now();
  let any = false;
  root.querySelectorAll('[data-since]').forEach((node) => {
    any = true;
    const t = Date.parse(node.dataset.since);
    const text = Number.isNaN(t) ? '' : agentFormatDuration(Math.max(0, now - t));
    if (node.textContent !== text) node.textContent = text;
  });
  if (any && typeof startSdkElapsedTimer === 'function') startSdkElapsedTimer();
}

// ---------------------------------------------------------------------------
// DOM, scrolling and the composer
// ---------------------------------------------------------------------------

function agentNearBottom(log) {
  return log.scrollHeight - log.scrollTop - log.clientHeight < 80;
}

function agentCoarsePointer() {
  try { return !!(window.matchMedia && window.matchMedia('(pointer: coarse)').matches); } catch (_) { return false; }
}

// Sized on a hidden copy, so the box never collapses under the log
// (composer-viewport.js, crow#1751).
function agentAutosize(input) {
  if (typeof composerFitHeight === 'function') { composerFitHeight(input); return; }
  input.style.height = 'auto';
  input.style.height = Math.min(input.scrollHeight, 160) + 'px';
}

// Focus the composer on desktop when a session opens, unless something else
// holds the keyboard. A phone keeps its keyboard down until a tap. What counts
// as open over the session is composer-focus.js's rule, which also gives the
// composer focus back after a click (crow#1733).
function agentMaybeFocus(input) {
  if (agentCoarsePointer()) return;
  const ae = document.activeElement;
  if (ae && ae !== input && ae !== document.body
    && (ae.tagName === 'INPUT' || ae.tagName === 'TEXTAREA' || ae.isContentEditable)) return;
  if (typeof composerFocusOverlayOpen === 'function' && composerFocusOverlayOpen()) return;
  try { input.focus({ preventScroll: true }); } catch (_) { input.focus(); }
}

function ensureAgentDom() {
  let root = document.getElementById('agent-view');
  if (root && root.querySelector('#agent-log')) return root;
  if (!root) {
    root = el('div', null);
    root.id = 'agent-view';
    const anchor = document.getElementById('chat-view') || document.getElementById('terminal-wrap');
    if (anchor && anchor.parentNode) anchor.parentNode.insertBefore(root, anchor.nextSibling);
    else (document.getElementById('detail') || document.body).appendChild(root);
  }
  // A subagent's thread: the bar naming it, above the log (agent-subagents.js).
  const bar = el('div', 'agent-thread-bar');
  bar.id = 'agent-thread-bar';
  bar.hidden = true;
  root.appendChild(bar);

  const log = el('div', null);
  log.id = 'agent-log';
  log.setAttribute('role', 'log');
  log.setAttribute('aria-live', 'polite');
  // A log at its bottom stays there when the box, the chip, the tray, the
  // queue, a request bar or the keyboard changes its height (crow#1751).
  const pin = typeof composerPinLog === 'function'
    ? composerPinLog(log, () => !!(agentView && agentView.stuck)) : null;
  log.addEventListener('scroll', () => {
    if (!agentView) return;
    // The browser clamping scrollTop as the log changed height, not the
    // reader scrolling: the pin above puts it back.
    if (pin && pin.resizing()) return;
    agentView.stuck = agentNearBottom(log);
    const jump = document.getElementById('agent-jump');
    if (jump) jump.hidden = agentView.stuck;
    // Scrolled near the top: the next older page (agent-history.js).
    if (typeof agentMaybeLoadOlder === 'function') agentMaybeLoadOlder(agentView);
  }, { passive: true });
  root.appendChild(log);
  // A window made taller may show the top of what is loaded.
  window.addEventListener('resize', () => {
    if (agentView && typeof agentMaybeLoadOlder === 'function') agentMaybeLoadOlder(agentView);
  }, { passive: true });

  const jump = el('button', 'agent-jump', '↓ Latest');
  jump.id = 'agent-jump';
  jump.type = 'button';
  jump.hidden = true;
  jump.onclick = () => {
    log.scrollTop = log.scrollHeight;
    if (agentView) agentView.stuck = true;
    jump.hidden = true;
  };
  root.appendChild(jump);

  const status = el('div', 'agent-status');
  status.id = 'agent-status';
  status.setAttribute('role', 'status');
  root.appendChild(status);

  // A subagent's thread has no composer: when its subagent waits on the
  // operator, this points to the request in the main thread.
  const note = el('div', 'agent-thread-note');
  note.id = 'agent-thread-note';
  note.setAttribute('role', 'status');
  note.hidden = true;
  root.appendChild(note);

  const error = el('div', 'agent-send-error');
  error.id = 'agent-send-error';
  error.setAttribute('role', 'alert');
  error.hidden = true;
  root.appendChild(error);

  const form = el('form', 'agent-composer');
  form.id = 'agent-composer';
  const input = document.createElement('textarea');
  input.id = 'agent-input';
  input.rows = 1;
  input.placeholder = 'Message the agent…';
  input.setAttribute('aria-label', 'Message the agent');
  input.addEventListener('input', () => {
    agentAutosize(input);
    // In a question the text is that question's answer, not the draft.
    if (typeof agentRequestsTakeInput === 'function' && agentRequestsTakeInput(agentView, input)) return;
    if (agentView) agentDrafts.set(agentView.sessionId, input.value);
  });
  input.addEventListener('keydown', (e) => {
    // Enter sends and Shift+Enter is a newline; with an on-screen keyboard
    // Enter is a newline and the button sends. An iPad with a hardware
    // keyboard sends (composer-viewport.js composerEnterSends, crow#1751).
    // ⌘/Ctrl+Enter queues (agent-composer.js).
    const sends = typeof composerEnterSends === 'function'
      ? composerEnterSends(e)
      : e.key === 'Enter' && !e.shiftKey && !e.isComposing && !agentCoarsePointer();
    if (sends && !e.metaKey && !e.ctrlKey) {
      e.preventDefault();
      sendAgentMessage();
    }
  });
  const send = el('button', 'compose-send agent-send');
  send.type = 'submit';
  send.id = 'agent-send';
  form.onsubmit = (e) => { e.preventDefault(); sendAgentMessage(); };
  root.appendChild(form);
  agentComposerMount(root, form, input, send);
  if (typeof agentSuggestionMount === 'function') agentSuggestionMount(root, form, input);
  return root;
}

function renderAgentSendState() {
  const send = document.getElementById('agent-send');
  if (send) send.disabled = !agentView || agentView.sending;
  const error = document.getElementById('agent-send-error');
  if (error) {
    const msg = agentView && agentView.sendError;
    error.textContent = msg || '';
    error.hidden = !msg;
  }
  // agent-requests.js puts the composer in its mode, then hands it to
  // agent-composer.js for its controls.
  if (typeof renderAgentComposerMode === 'function') renderAgentComposerMode();
  else if (typeof agentComposerRender === 'function') agentComposerRender();
}

// Sends the composer's text as one message through `send`, which crowd routes
// to the session's runtime. A failed send keeps the text. agent-composer.js
// adds the command id, steer or queue (`opts.queue`: ⌘/Ctrl) and the
// uploaded files, and holds the send while a file is still uploading.
async function sendAgentMessage(opts) {
  const view = agentView;
  const input = document.getElementById('agent-input');
  if (!view || !input || view.sending) return false;
  // What was said isn't in the box yet, whatever the box is for now.
  if (dictationActive(agentComposerFor(view.sessionId))) return false;
  // A pending approval takes the text as decline feedback, and a question
  // as its answer (agent-requests.js).
  const routed = typeof agentComposerRoute === 'function' ? agentComposerRoute(view, input) : null;
  if (routed) return routed;
  const text = input.value;
  const extra = typeof agentComposerSendParams === 'function' ? agentComposerSendParams(view, opts || {}) : null;
  if (extra && extra.blocked) return false;
  const files = (extra && extra.attachments) || [];
  if (!text.trim() && !files.length) return false;
  view.sending = true;
  view.sendError = null;
  renderAgentSendState();
  let ok = false;
  let result = null;
  try {
    result = await rpc('send', Object.assign({ session_id: view.sessionId, text, raw: true }, extra ? extra.params : {}));
    ok = true;
  } catch (e) {
    view.sendError = 'Couldn’t send: ' + ((e && e.message) || String(e));
  } finally {
    view.sending = false;
  }
  if (ok) {
    if (agentDrafts.get(view.sessionId) === text) agentDrafts.delete(view.sessionId);
    if (agentView === view && input.value === text) {
      input.value = '';
      agentAutosize(input);
      agentDrafts.delete(view.sessionId);
    }
    // Follow the reply.
    view.stuck = true;
    scheduleAgentRender();
    if (typeof agentComposerSent === 'function') agentComposerSent(view, Object.assign({ text }, extra), result);
    if (typeof agentSuggestionSent === 'function') agentSuggestionSent(view);
  }
  if (agentView === view) renderAgentSendState();
  return ok;
}
