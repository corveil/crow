'use strict';
// Crow web UI — Shared client state, sidebar grouping/select, refresh/render, ICONS.
// Extracted from app.js (CROW-1155); chrome / glyphs / rows / menus split out (CROW-1238).

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------
let sessions = [];
// False until the first successful list-sessions RPC. While false and sessions
// are empty, the sidebar paints skeleton placeholders instead of "No sessions"
// (CROW-613). A localStorage cache can populate `sessions` before that RPC.
let sessionsLoaded = false;
let selectedId = null;
let terminals = [];
let activeTerminal = null; // { id, name, window }
// Live per-session state (remote-control + PR) from list-sessions-live, keyed
// by session id. Runtime-only — empty when the desktop app isn't running.
let liveById = {};

// Boards (Ticket Board / Reviews), mirroring the desktop's full-pane boards.
// Served by `crowd` off its own IssueTracker (CROW-581 M-C), so they populate
// whether or not the desktop app is running.
let selectedBoard = null; // 'tickets' | 'reviews' | 'scorecard' | 'scratch' | 'inbox' | 'dispatch-log' | 'new-session' | null
const boardData = { tickets: null, reviews: null, scorecard: null, scratch: null };

// Last-known sidebar layout (sessions + ticket/review badge counts) so first
// paint isn't blank while /rpc connects (CROW-613).
const SIDEBAR_CACHE_KEY = 'crow.sidebar.cache';
// True when boot restored a cache entry (including an empty sessions list) —
// distinguishes "remembered empty" from a cold start that should show skeletons.
let sidebarCacheHit = false;
function clearSidebarCache() {
  try { localStorage.removeItem(SIDEBAR_CACHE_KEY); } catch (_) {}
  sidebarCacheHit = false;
}
// Drop EVERY localStorage payload that could leak one user's workspace to the
// next on a shared/kiosk browser, at the two auth boundaries (explicit logout,
// cookie death). The notification history holds the same class of data as the
// sidebar cache — session names, server-supplied PR/issue titles and bodies,
// issue URLs — so it has to be purged alongside it (review, CROW-909). One
// helper so a future cached store can't be wired into one auth path and missed
// on the other. NOT called from the boot-catch recovery, which only wants to
// discard a *corrupt* sidebar cache, not a valid history.
function purgeSharedBrowserCaches() {
  clearSidebarCache();
  notifHistory = [];
  try { localStorage.removeItem(NOTIF_HISTORY_KEY); } catch (_) {}
}
// The in-page counterpart of purgeSharedBrowserCaches, for session expiry only
// (CROW-1460). The opaque #679 scrim already hides the workspace, but the data
// itself — session list, boards, terminal scrollback — must not sit in memory
// on a shared browser after the session is gone. Nothing repaints it: rpc()
// fails fast once sessionDead is set, and the only way back is the login page,
// whose reload starts the client from scratch.
function clearPageDataOnExpiry() {
  sessions = [];
  sessionsLoaded = false;
  liveById = {};
  terminals = [];
  activeTerminal = null;
  Object.keys(boardData).forEach((k) => { boardData[k] = null; });
  try { if (term) term.reset(); } catch (_) {}
  if (typeof stopChatPoll === 'function') stopChatPoll();
  // Don't keep reading a reply aloud behind the expiry scrim (#1488).
  if (typeof stopChatSpeech === 'function') stopChatSpeech();
  if (typeof cancelChatFollow === 'function') cancelChatFollow(); // #1507
  if (typeof chatState !== 'undefined') chatState = null;
  if (typeof leaveAgentView === 'function') leaveAgentView(); // crow#1626
  ['sidebar', 'board', 'detail-header', 'detail-artifacts', 'detail-recordings', 'tabbar', 'chat-view', 'agent-view']
    .forEach((id) => { const n = document.getElementById(id); if (n) n.textContent = ''; });
}
function restoreSidebarCache() {
  try {
    const raw = localStorage.getItem(SIDEBAR_CACHE_KEY);
    if (!raw) return;
    const data = JSON.parse(raw);
    if (Array.isArray(data.sessions)) sessions = data.sessions;
    // The Working shelf's flag (crow#1819), so a reload doesn't draw the
    // old order until the first poll.
    if (data.inbox === true) threadsInboxOn = true;
    // The Settled section's flag (crow#1827), likewise.
    if (data.settle === true) threadsSettleOn = true;
    // The session groups' (crow#1826), with the groups to draw.
    if (data.groups === true || Array.isArray(data.sessionGroups)) {
      applySessionGroups(data.groups === true, data.sessionGroups);
    }
    // And the Snoozed section's (crow#1828), so a snoozed row doesn't flash
    // back into its old section.
    if (data.snooze === true) threadsSnoozeOn = true;
    // And the new-session draft's (crow#1834), so "+" opens the draft, not a
    // Manager, before the first poll answers.
    if (typeof data.quickSpawn === 'boolean') {
      threadsQuickSpawnOn = data.quickSpawn;
      quickSpawnFlagKnown = true;
    }
    if (data.tickets) boardData.tickets = data.tickets;
    if (data.reviews) boardData.reviews = data.reviews;
    // `loading` is runtime-only and never survives a reload meaningfully: a
    // cache written mid-fetch would otherwise boot showing a spinner that only
    // a successful `list-tickets` could clear. Also scrubs legacy caches
    // written before `persistSidebarCache` started stripping it (CROW-771).
    if (boardData.tickets) boardData.tickets.loading = false;
    sidebarCacheHit = true;
  } catch (_) { /* corrupt cache — start empty */ }
}
function persistSidebarCache() {
  try {
    localStorage.setItem(SIDEBAR_CACHE_KEY, JSON.stringify({
      sessions,
      inbox: threadsInboxOn,
      settle: threadsSettleOn,
      groups: threadsGroupsOn,
      sessionGroups: sessionGroupList,
      snooze: threadsSnoozeOn,
      // Only once crowd (or an earlier cache) has said: a board refresh can
      // save the cache before the first list-sessions answer, and the
      // default `false` saved then would read as a known "off" on the next
      // load, so "+" would make a Manager without asking.
      quickSpawn: quickSpawnFlagKnown ? threadsQuickSpawnOn : undefined,
      // Strip the runtime-only in-flight flag — a cache written mid-fetch must
      // not resurrect a spinner on the next boot (CROW-771).
      tickets: boardData.tickets && Object.assign({}, boardData.tickets, { loading: false }),
      reviews: boardData.reviews,
    }));
    sidebarCacheHit = true;
  } catch (_) { /* quota / private mode */ }
}
let ticketFilter = 'Backlog'; // pipeline segment ('All' or a status rawValue); default to Backlog so the Tickets view opens on the intake queue (CROW-795). 'All' stays a selectable tab.
let ticketSearch = ''; // #714: case-insensitive substring on ticket text, composed with ticketFilter
let reviewSearch = ''; // #714: case-insensitive substring across review text
// Session multi-select (#5): toggled by the sidebar checkmark button; holds the
// ids of sessions ticked for a bulk action (delete).
let selectionMode = false;
const selectedSessionIDs = new Set();
// Ticket-board multi-select (CROW-660): mirrors the native TicketBoardView
// multi-select. Toggled by the board's Select button; holds the urls of tickets
// ticked for the batch "Start Working (N)" action.
let ticketSelectionMode = false;
const selectedIssueIDs = new Set();
// Review-board multi-select (CROW-865): the same pattern, restoring the retired
// ReviewBoardView's batch kickoff. Holds the urls of pending reviews ticked for
// the batch "Start Review (N)" action.
let reviewSelectionMode = false;
const selectedReviewURLs = new Set();
// CROW-751 board controls (session-only, like ticketFilter/ticketSearch above).
let ticketRepoFilter = 'All';     // repo selector; 'All' or a repo slug ("org/repo")
let ticketSort = 'updated_desc';  // one of TICKET_SORT_OPTIONS keys
const expandedIssueURLs = new Set(); // urls whose description excerpt is expanded
// Epics (CROW-1609), session-only like the controls above.
let ticketEpicFilter = 'All';     // 'All' or an epic id (ticketEpicId) — that epic's sub-tickets only
let epicsCollapsed = false;       // the board's Epics section folded to its heading
// Sort control options (value → label). Replaces the old hardcoded updated-desc.
const TICKET_SORT_OPTIONS = [
  ['updated_desc', 'Updated (newest)'],
  ['updated_asc', 'Updated (oldest)'],
  ['created_desc', 'Created (newest)'],
  ['created_asc', 'Created (oldest)'],
  ['title_asc', 'Title (A–Z)'],
  ['status', 'Status'],
];
const PIPELINE = ['All', 'Backlog', 'Ready', 'In Progress', 'In Review', 'Done'];
// Ticket pipeline status → accent color, keyed by CrowCore TicketStatus.rawValue.
// Paired with TICKET_STATUS_ICON below as the single source of truth for the pipeline
// headings and the sidebar counts, so a category's icon + color can't drift between the
// two (web reland of #732; the SwiftUI TicketStatus.color extension is gone on this branch).
const TICKET_STATUS_COLOR = {
  'Backlog': 'var(--text-muted)',
  'Ready': 'var(--blue)',
  'In Progress': 'var(--orange)',
  'In Review': 'var(--purple)',
  'Done': 'var(--green)',
  'Unknown': 'var(--text-muted)',
};
// Ticket pipeline status → glyph name in ICONS (the SF-symbol equivalents #734 used).
// Same keys as TICKET_STATUS_COLOR, so the pair stays in lockstep.
const TICKET_STATUS_ICON = {
  'Backlog': 'tray',
  'Ready': 'flag',
  'In Progress': 'bolt',
  'In Review': 'eye',
  'Done': 'checkCircle',
  'Unknown': 'help',
};

const STATUS_COLOR = {
  active: 'var(--green)', paused: 'var(--yellow)',
  inReview: 'var(--accent)', completed: 'var(--accent)', archived: 'var(--text-muted)',
};
const AGENT_GLYPH = { 'claude-code': '✦', cursor: '▲', codex: '◆', 'open-code': '◇', opencode: '◇', grok: '⚡', antigravity: '↑', muse: '✶' };

// Sidebar session groups (Managers now live in the nav pill row, not a group).
// Every status of a work session or job must land in some group: one that
// matches none renders nowhere (crow#1813). "Paused" is its own section rather
// than part of Active, so what is running and what was set aside stay apart. A
// paused review stays under Reviews, which comes first.
const GROUPS = [
  { title: 'Jobs', match: (s) => s.status === 'active' && s.kind === 'job' },
  { title: 'Active', match: (s) => s.status === 'active' && s.kind === 'work' },
  { title: 'Reviews', match: (s) => s.kind === 'review' && s.status !== 'completed' && s.status !== 'archived' },
  { title: 'In Review', match: (s) => s.status === 'inReview' && s.kind !== 'manager' },
  { title: 'Paused', match: (s) => s.status === 'paused' && (s.kind === 'work' || s.kind === 'job') },
  { title: 'Completed', match: (s) => (s.status === 'completed' || s.status === 'archived') && s.kind !== 'manager' },
];

// Assign sessions to sidebar sections without the duplicate rows that used to
// render for one PR (CROW-877):
//   1. dedup by session id — a payload that repeats an id renders once;
//   2. first-match grouping — each session lands in the FIRST group it matches,
//      not every one, so a `kind:'review'` + `status:'inReview'` session can't
//      appear in both "Reviews" and "In Review";
//   3. collapse same-PR duplicates WITHIN a section, and only among
//      completed/archived rows — a merged PR (its completed work row + completed
//      review clone both land in "Completed") and any pile-up of identical
//      completed `review-<repo>-<pr>` clones become one row.
// Collapsing AFTER assignment, never across sections, is deliberate: a live work
// row in "Active"/"In Review" is never hidden by an open review clone in
// "Reviews", and a collapse survivor can never be a row that matches no group —
// the two failure modes of a pre-assignment collapse. Restricting collapse to
// TERMINAL rows is equally deliberate: two live sessions can legitimately share
// a PR within one section (e.g. a manual "Start Review" racing the auto-review
// clone lands two open reviews in "Reviews"), and hiding either would strand a
// running agent with no way to select or delete it (CROW-877 review).
// Managers carry no PR link and match no GROUP, so they drop out here and are
// rendered by renderSidebar's dedicated extra-Manager pass. The primary is the
// nav pill (`isPrimaryManager`), not a row in that pass.
function isTerminal(s) {
  return s.status === 'completed' || s.status === 'archived';
}
// Collapse a PR's duplicate rows within one section, keeping one survivor.
// Returns { rows, collapsedIds }: the rows to render, plus the ids folded away
// so the section's select-all can still reach them (they'd otherwise be
// undeletable from the sidebar — CROW-877 review). Only terminal rows collapse,
// so a live session is never hidden. A pair collapses only when at least one
// side is a review CLONE — a merged PR's work row + its completed review clone,
// or a pile-up of completed clones. Two independent work/job sessions that
// happen to share a PR (a follow-up session, or a manual `add-link`) are NEVER
// folded; both render. A work row represents the PR over a review clone.
// Uses the shared `prUrlForSession` (hoisted; defined below) so "does this row
// have a PR" means one thing across the file.
function collapsePRDuplicates(rows) {
  const byPR = new Map();       // PR URL -> index into `out`
  const out = [];
  const collapsedIds = [];
  for (const s of rows) {
    const url = prUrlForSession(s);
    if (!url || !isTerminal(s)) { out.push(s); continue; }
    const idx = byPR.get(url);
    if (idx === undefined) { byPR.set(url, out.length); out.push(s); continue; }
    const prior = out[idx];
    if (prior.kind !== 'review' && s.kind !== 'review') { out.push(s); continue; }  // two non-clones: keep both
    if (prior.kind === 'review' && s.kind !== 'review') {                            // work supersedes a clone
      collapsedIds.push(prior.id);
      out[idx] = s;
    } else {                                                                          // clone folds into the survivor
      collapsedIds.push(s.id);
    }
  }
  return { rows: out, collapsedIds };
}
// `now` (ms) is for tests; it decides whether a terminal row's Working hold
// has ended (crow#1819). Reads the hold, never moves it: trackWorkingShelf
// does that once per render, so the switcher can call this too.
function groupSessions(list, now) {
  const inbox = threadsInboxOn;
  const at = now != null ? now : Date.now();
  const seenIds = new Set();
  let titles = inbox ? INBOX_GROUP_TITLES : GROUPS.map((g) => g.title);
  // Settled sits right above Completed (crow#1827).
  if (threadsSettleOn) titles = titles.flatMap((t) => (t === 'Completed' ? [SETTLED_TITLE, t] : [t]));
  // And Snoozed right above those (crow#1828).
  titles = withSnoozedTitle(titles);
  const buckets = titles.map((title) => ({ title, assigned: [] }));
  for (const s of list) {
    if (seenIds.has(s.id)) continue;
    seenIds.add(s.id);
    // A snoozed session, extra Managers included, sits in Snoozed until it
    // wakes (crow#1828), settled or not: it says when it comes back.
    if (snoozedInSidebar(s)) {
      buckets[titles.indexOf(SNOOZED_TITLE)].assigned.push(s);
      continue;
    }
    // A settled session leaves its section, whatever it is doing; an extra
    // Manager leaves its place at the top too.
    if (isSettledRow(s)) {
      buckets[titles.indexOf(SETTLED_TITLE)].assigned.push(s);
      continue;
    }
    const gi = GROUPS.findIndex((g) => g.match(s));
    if (gi < 0) continue;
    let title = GROUPS[gi].title;
    if (inbox && SHELF_FROM.has(title) && onWorkingShelf(s, at)) title = WORKING_TITLE;
    buckets[titles.indexOf(title)].assigned.push(s);
  }
  const out = [];
  for (const b of buckets) {
    if (!b.assigned.length) continue;
    const assigned = b.title === SNOOZED_TITLE ? bySoonestWake(b.assigned)
      : b.title === SETTLED_TITLE ? bySettledNewest(b.assigned)
      : (inbox && INBOX_SORTED.has(b.title) ? byInboxNewest(b.assigned) : b.assigned);
    const { rows, collapsedIds } = collapsePRDuplicates(assigned);
    // `allIds` = rendered survivors + folded-away ids, so a section's "select
    // all" (and thus bulk-delete) still reaches the hidden collapsed rows.
    out.push({ title: b.title, rows, allIds: rows.map((r) => r.id).concat(collapsedIds) });
  }
  return out;
}

// ---------------------------------------------------------------------------
// Working shelf and inbox order (crow#1819, trial flag `threads.inbox`)
// ---------------------------------------------------------------------------
// With the flag on, a work or review row whose agent (or its background
// subagents) is working, and that waits on nothing, leaves Active, In Review or Reviews for a collapsible
// Working section below Active. So does an SDK parent waiting on its children
// (crow#1830, `threads.children`). When it finishes, fails or asks, it goes back
// to its own section, which sorts by `inbox_at` (newest first), so it lands at
// the top. Jobs keep their section and extra Managers their drag order. With
// the flag off none of this runs, and the sidebar is as it was.
//
// The flag's state comes from `list-sessions` (`flags['threads.inbox']`), so
// `crow flag on|off` shows within one poll.
const INBOX_FLAG_KEY = 'threads.inbox';
let threadsInboxOn = false;
const WORKING_TITLE = 'Working';
// The sections a working row leaves for the shelf.
const SHELF_FROM = new Set(['Active', 'Reviews', 'In Review']);
// The sections sorted by `inbox_at`, Working included.
const INBOX_SORTED = new Set(['Active', 'Working', 'Reviews', 'In Review']);
// GROUPS' order with Working right after Active.
const INBOX_GROUP_TITLES = GROUPS.map((g) => g.title)
  .flatMap((title) => (title === 'Active' ? [title, WORKING_TITLE] : [title]));
// crowd holds an SDK session at `working` for 2 s after its run ends
// (`RuntimeSessionStatus.workingExitHold`), so a chained turn doesn't bounce
// its row. A terminal session's hooks have no hold: the browser holds its row
// on the shelf for as long. A row that now needs you is never held.
const WORKING_GRACE_MS = 2000;
// An SDK session's last background subagent ended while a command or Monitor
// runs on: the browser holds its row for the turn that reads the subagent's
// end, as long as crowd waits for one (`RuntimeSessionStatus.backgroundExitHold`).
// crowd's own hold can't say so here: the live command keeps `working` anyway.
const AGENT_WAKE_GRACE_MS = 5000;
const shelfWasWorking = new Set(); // terminal rows last seen working, SDK rows last seen with background subagents
const shelfHoldUntil = new Map(); // row id → when its hold ends (ms)
let shelfRepaintTimer = null;
// Whether the Working section is folded to its heading, per browser.
const WORKING_COLLAPSED_KEY = 'crow.sidebar.workingCollapsed';
let workingCollapsed = (() => {
  try { return localStorage.getItem(WORKING_COLLAPSED_KEY) === '1'; } catch (_) { return false; }
})();

function setWorkingCollapsed(collapsed) {
  workingCollapsed = !!collapsed;
  try {
    if (workingCollapsed) localStorage.setItem(WORKING_COLLAPSED_KEY, '1');
    else localStorage.removeItem(WORKING_COLLAPSED_KEY);
  } catch (_) { /* private mode: it holds for this page */ }
  renderSidebar();
}

// The other status sections (Jobs, Active, Reviews, In Review, Paused,
// Completed) fold too, whatever the flags. Each starts open, and this browser
// remembers the folded ones, by title.
const SECTIONS_COLLAPSED_KEY = 'crow.sidebar.sectionsCollapsed';
const sectionsCollapsed = (() => {
  try {
    const raw = JSON.parse(localStorage.getItem(SECTIONS_COLLAPSED_KEY) || '[]');
    return new Set(Array.isArray(raw) ? raw.filter((t) => typeof t === 'string') : []);
  } catch (_) { return new Set(); }
})();

function setSectionCollapsed(title, collapsed) {
  if (collapsed) sectionsCollapsed.add(title); else sectionsCollapsed.delete(title);
  try {
    if (sectionsCollapsed.size) localStorage.setItem(SECTIONS_COLLAPSED_KEY, JSON.stringify([...sectionsCollapsed]));
    else localStorage.removeItem(SECTIONS_COLLAPSED_KEY);
  } catch (_) { /* private mode: it holds for this page */ }
  renderSidebar();
}

// Something waits on the operator: a question, an approval, or a review Crow
// stopped prompting about (crow#1919).
function needsYou(s) {
  return !!(s.attention || s.pending_request) || reviewPromptStopped(s);
}

// Whether `s` reads Working at `now` (ms): the one test for the Working pill
// (sdkStatusPill, terminalStatusPill, a group heading's), the session
// switcher's card and the primary Manager's dot (activityIndicator), and the
// Working section (crow#1979). True through the browser's holds below, so the pill
// stays as long as the row does. crowd's `SessionChildren.pillKind` has the
// same rule for a child's chip.
function readsWorking(s, now) {
  return workingNow(s) || (shelfHoldUntil.get(s.id) || 0) > now;
}

// The agent is running a turn, or its subagents are, and it waits on nothing.
// crowd's 2 s hold keeps `agent_state` at `working`, so a chained turn stays
// put.
function workingNow(s) {
  if (s.activity !== 'working' || needsYou(s) || agentExited(s) || s.usage_limit) return false;
  return s.agent_runtime !== 'sdk' || s.agent_state === 'working' || backgroundAgentsWorking(s);
}

// An SDK session whose turn has ended but whose background work runs on reads
// `activity: working` with `agent_state: idle` (crow#1696). Subagents and
// workflows are the session's own work: they end by themselves and wake the
// agent, so it is still working. Commands and Monitors alone are not: a dev
// server never ends, and the agent's final reply is there to read. With no
// task left, crowd is holding `working` for the turn that reads the last
// one's end, so the row stays for it.
function backgroundAgentsWorking(s) {
  return !sdkBackgroundWork(s).length || hasBackgroundAgents(s);
}

function hasBackgroundAgents(s) {
  return sdkBackgroundWork(s).some((t) => t.kind === 'subagent' || t.kind === 'workflow');
}

function onWorkingShelf(s, now) {
  return readsWorking(s, now) || waitingOnChildren(s);
}

// An SDK parent whose own run ended while a child is live: its row reads
// Waiting on N (crow#1830), and it stays on the shelf with the work it waits
// on, from Active or In Review alike. It comes back when the last child
// finishes, or at once when it needs you, fails, or its agent exits, as
// sdkStatusPill decides.
function waitingOnChildren(s) {
  return !!waitingOnChildrenPillOf(s);
}

function shelfSection(s) {
  const g = GROUPS.find((x) => x.match(s));
  return g && SHELF_FROM.has(g.title) ? g.title : null;
}

// Start and end rows' holds from the rows as they are now. Run before each
// render: a terminal row seen working, then not, is held for the grace,
// unless it now needs you, its agent exited, or it left the shelf's sections.
// So is an SDK row whose background subagents have ended while a command or
// Monitor runs on; crowd holds every other SDK row itself.
function trackWorkingShelf(list, now) {
  if (!threadsInboxOn) {
    shelfWasWorking.clear();
    shelfHoldUntil.clear();
    return;
  }
  const seen = new Set();
  for (const s of list) {
    seen.add(s.id);
    const sdk = s.agent_runtime === 'sdk';
    if (!shelfSection(s)) {
      shelfWasWorking.delete(s.id);
      shelfHoldUntil.delete(s.id);
      continue;
    }
    if (workingNow(s)) {
      if (!sdk || hasBackgroundAgents(s)) shelfWasWorking.add(s.id);
      else shelfWasWorking.delete(s.id);
      shelfHoldUntil.delete(s.id);
      continue;
    }
    if (needsYou(s) || agentExited(s) || (sdk && (s.activity !== 'working' || s.usage_limit))) {
      shelfWasWorking.delete(s.id);
      shelfHoldUntil.delete(s.id);
      continue;
    }
    if (shelfWasWorking.delete(s.id)) {
      shelfHoldUntil.set(s.id, now + (sdk ? AGENT_WAKE_GRACE_MS : WORKING_GRACE_MS));
    }
  }
  for (const id of [...shelfWasWorking]) if (!seen.has(id)) shelfWasWorking.delete(id);
  for (const [id, until] of [...shelfHoldUntil]) if (!seen.has(id) || until <= now) shelfHoldUntil.delete(id);
  // The holds differ in length, so the timer is for the one that ends first;
  // its repaint comes back here for the next.
  if (shelfHoldUntil.size) scheduleShelfRepaint(Math.min(...shelfHoldUntil.values()) - now);
}

// Repaint when a hold ends, so the row goes back without waiting on a poll.
// The held ids are in the sidebar's signature, so that render rebuilds.
function scheduleShelfRepaint(ms) {
  if (shelfRepaintTimer) clearTimeout(shelfRepaintTimer);
  shelfRepaintTimer = setTimeout(() => {
    shelfRepaintTimer = null;
    renderSidebar();
  }, ms + 50);
}

// The rows held on the shelf at `now`, for the sidebar's signature.
function heldOnShelf(now) {
  return [...shelfHoldUntil].filter(([, until]) => until > now).map(([id]) => id).sort();
}

function inboxTime(s) {
  const t = Date.parse(s && s.inbox_at);
  return isNaN(t) ? -Infinity : t;
}

// Newest `inbox_at` first. Rows without one (an older crowd) keep their
// order, after the rest.
function byInboxNewest(rows) {
  return rows
    .map((s, i) => ({ s, i, t: inboxTime(s) }))
    .sort((a, b) => (b.t === a.t ? a.i - b.i : (b.t > a.t ? 1 : -1)))
    .map((x) => x.s);
}

// ---------------------------------------------------------------------------
// Settled sessions (crow#1827, trial flag `threads.settle`)
// ---------------------------------------------------------------------------
// With the flag on, a session set aside as done for now (`settled_at`, by
// Settle on its row or menu, `crow settle-session` or auto-settle) leaves
// Active, In Review, Reviews or Paused, and an extra Manager its place at the
// top, for a Settled section above Completed. The section is folded to its
// heading unless this browser opened it. Any new turn or request brings the
// session back (crowd clears `settled_at`). With the flag off none of this
// runs, and the sidebar is as it was.
const SETTLE_FLAG_KEY = 'threads.settle';
let threadsSettleOn = false;
const SETTLED_TITLE = 'Settled';
// Folded unless this browser opened it.
const SETTLED_EXPANDED_KEY = 'crow.sidebar.settledExpanded';
let settledExpanded = (() => {
  try { return localStorage.getItem(SETTLED_EXPANDED_KEY) === '1'; } catch (_) { return false; }
})();

function setSettledExpanded(expanded) {
  settledExpanded = !!expanded;
  try {
    if (settledExpanded) localStorage.setItem(SETTLED_EXPANDED_KEY, '1');
    else localStorage.removeItem(SETTLED_EXPANDED_KEY);
  } catch (_) { /* private mode: it holds for this page */ }
  renderSidebar();
}

// ---------------------------------------------------------------------------
// Snoozed section (crow#1828, trial flag `threads.snooze`)
// ---------------------------------------------------------------------------
// With the flag on, a snoozed session (`snoozed_until` set) leaves its section,
// or Settled, for a Snoozed one above Settled and Completed. It is folded to
// its heading by default, soonest wake first, and each row says when it wakes.
// When crowd wakes it, it goes back to its own section with a Woke pill until
// it is opened (session-row.js). The menu items and the snooze dialog are in
// session-snooze.js. With the flag off none of this runs, and the sidebar is
// as it was.
const SNOOZE_FLAG_KEY = 'threads.snooze';
let threadsSnoozeOn = false;
// `threads.quickSpawn` (crow#1834): "+" opens the new-session draft
// (quick-spawn.js) instead of creating a Manager. Here, with the other flags,
// so it exists before any render reads it.
const QUICK_SPAWN_FLAG_KEY = 'threads.quickSpawn';
let threadsQuickSpawnOn = false;
// Whether crowd (list-sessions) or the sidebar cache has said what the flag
// is, this page load. Until one has, "+" asks crowd before it acts: guessing
// off would make a Manager the operator didn't want (sidebar-chrome.js).
let quickSpawnFlagKnown = false;
// The `threads.children` trial (crow#1831): with it on, a Stop on a session
// whose children are working asks whether they stop too (agent-composer.js).
// It changes nothing in the sidebar.
const CHILDREN_FLAG_KEY = 'threads.children';
let threadsChildrenOn = false;
const SNOOZED_TITLE = 'Snoozed';
// Folded unless this browser unfolded it.
const SNOOZED_EXPANDED_KEY = 'crow.sidebar.snoozedExpanded';
let snoozedExpanded = (() => {
  try { return localStorage.getItem(SNOOZED_EXPANDED_KEY) === '1'; } catch (_) { return false; }
})();

function setSnoozedExpanded(expanded) {
  snoozedExpanded = !!expanded;
  try {
    if (snoozedExpanded) localStorage.setItem(SNOOZED_EXPANDED_KEY, '1');
    else localStorage.removeItem(SNOOZED_EXPANDED_KEY);
  } catch (_) { /* private mode: it holds for this page */ }
  renderSidebar();
}

// The sessions Settle applies to: open ones, never the primary Manager or a
// job run. crowd refuses the rest.
function settleOffered(s) {
  return threadsSettleOn && !!s && !isPrimaryManager(s) && s.kind !== 'job'
    && (s.status === 'active' || s.status === 'paused' || s.status === 'inReview');
}

// Drawn under Settled: settled and still open. A completed or archived
// session keeps its own section, whatever `settled_at` says.
function isSettledRow(s) {
  return settleOffered(s) && !!s.settled_at;
}

function settledTime(s) {
  const t = Date.parse(s && s.settled_at);
  return isNaN(t) ? -Infinity : t;
}

// Most recently settled first, so the one just set aside is on top.
function bySettledNewest(rows) {
  return rows
    .map((s, i) => ({ s, i, t: settledTime(s) }))
    .sort((a, b) => (b.t === a.t ? a.i - b.i : (b.t > a.t ? 1 : -1)))
    .map((x) => x.s);
}

// Whether the row belongs in the Snoozed section: the flag is on and crowd
// holds a snooze for it. The primary Manager is never snoozed: it stays the
// nav pill.
function snoozedInSidebar(s) {
  return threadsSnoozeOn && !!(s && s.snoozed_until) && !isPrimaryManager(s);
}

// The section titles with Snoozed before Settled (crow#1827) when it is
// there, else before Completed.
function withSnoozedTitle(titles) {
  if (!threadsSnoozeOn) return titles;
  const settled = titles.indexOf(SETTLED_TITLE);
  const at = settled >= 0 ? settled : titles.indexOf('Completed');
  return at < 0 ? titles.concat([SNOOZED_TITLE])
    : titles.slice(0, at).concat([SNOOZED_TITLE], titles.slice(at));
}

// Soonest wake first; an indefinite snooze (year 9999) last.
function bySoonestWake(rows) {
  const t = (s) => { const v = Date.parse(s.snoozed_until); return isNaN(v) ? Infinity : v; };
  return rows.map((s, i) => ({ s, i, t: t(s) }))
    .sort((a, b) => (a.t === b.t ? a.i - b.i : (a.t < b.t ? -1 : 1)))
    .map((x) => x.s);
}

// ---------------------------------------------------------------------------
// Sidebar
// ---------------------------------------------------------------------------
// Last-started list-sessions wins. A poll that began before `todo-done`
// can return later with the old Scratch link and would put "Mark Scratch
// Done" back on a Manager that just finished the item (CROW-1288).
let sessionsRefreshGen = 0;
// Extra-Manager drag (CROW-1294). While a reorder RPC is in flight, or a poll
// started before that RPC settled, list-sessions must not paint the pre-drop
// order back over the sidebar. The overlay uses the local extra-Manager id
// order and the server's session objects, so other fields still refresh.
let managerReorderInFlight = 0;
let managerReorderEpoch = 0;
let managerReorderChain = Promise.resolve();
// Bumped when a reorder RPC fails. Later drops already queued were computed
// against an optimistic order the server rejected, so they must not run.
let managerReorderChainGen = 0;
// Set for the whole grip gesture. renderSidebar bails so a poll cannot
// destroy the row under the pointer.
let managerDrag = null;

// SDK sessions (#1621): `unseen_completion` is true when the latest turn
// completed after the operator last opened the session. Opening one records
// the visit; terminal sessions never call it, unless they show a Woke pill
// (`snooze_woke`, crow#1828), which the visit clears too. One call per
// session at a time.
const markVisitedInFlight = new Set();
function markSessionVisitedIfSDK(session) {
  if (!session || markVisitedInFlight.has(session.id)) return;
  if (session.agent_runtime !== 'sdk' && session.snooze_woke !== true) return;
  markVisitedInFlight.add(session.id);
  Promise.resolve()
    .then(() => rpc('mark-session-visited', { session_id: session.id }))
    .catch(() => { /* the next open or refresh retries */ })
    .then(() => { markVisitedInFlight.delete(session.id); });
}

// The open session finished a turn while it was on screen: it has been seen.
function markOpenSessionSeen() {
  if (!selectedId || selectedBoard || document.hidden) return;
  const open = sessions.find((x) => x.id === selectedId);
  // A session that woke from its snooze while open has been seen too (crow#1828).
  if (open && (open.unseen_completion === true || open.snooze_woke === true)) markSessionVisitedIfSDK(open);
}

async function refreshSessions() {
  const gen = ++sessionsRefreshGen;
  const reorderEpochAtStart = managerReorderEpoch;
  try {
    const res = await rpc('list-sessions');
    if (gen !== sessionsRefreshGen) return;
    let next = res.sessions || [];
    if (managerReorderInFlight > 0 || reorderEpochAtStart !== managerReorderEpoch) {
      next = applyExtraManagerOrder(next, extraManagersOf(sessions).map((s) => s.id));
    }
    // `idle_seconds` alone moves on every call (crow#1799): it is not a change,
    // so an idle poll doesn't rewrite the sidebar cache.
    // The `threads.inbox` trial flag rides the same payload (crow#1819).
    const nextInbox = !!(res.flags && res.flags[INBOX_FLAG_KEY] === true);
    // And `threads.settle`'s (crow#1827) and `threads.snooze`'s (crow#1828).
    const nextSettle = !!(res.flags && res.flags[SETTLE_FLAG_KEY] === true);
    const nextSnooze = !!(res.flags && res.flags[SNOOZE_FLAG_KEY] === true);
    // And `threads.quickSpawn`'s, for "+" and the new-session draft (crow#1834).
    const nextQuickSpawn = !!(res.flags && res.flags[QUICK_SPAWN_FLAG_KEY] === true);
    // A cache written before the flag was kept in it is rewritten once.
    const quickSpawnFlipped = nextQuickSpawn !== threadsQuickSpawnOn || !quickSpawnFlagKnown;
    // And the `threads.groups` flag with the groups themselves (crow#1826).
    const nextGroupsOn = !!(res.flags && res.flags[GROUPS_FLAG_KEY] === true);
    const nextGroups = Array.isArray(res.groups) ? res.groups : [];
    const changed = nextInbox !== threadsInboxOn || nextSettle !== threadsSettleOn
      || nextSnooze !== threadsSnoozeOn || quickSpawnFlipped
      || nextGroupsOn !== threadsGroupsOn
      || JSON.stringify(nextGroups) !== JSON.stringify(sessionGroupList)
      || JSON.stringify(sessionsSignatureView(sessions)) !== JSON.stringify(sessionsSignatureView(next));
    // The open session's Scratch link lives on this payload (CROW-1288).
    // Re-render the header when it appears or disappears so "Mark Scratch
    // Done" tracks Explore / todo-done without waiting on the live poll,
    // and without rebuilding the header on every unrelated session tick
    // (that would drop an in-flight In Review spinner).
    const previousScratch = selectedId
      ? (((sessions.find((s) => s.id === selectedId) || {}).linked_scratch) || null)
      : null;
    sessions = next;
    threadsInboxOn = nextInbox;
    threadsSettleOn = nextSettle;
    threadsSnoozeOn = nextSnooze;
    threadsQuickSpawnOn = nextQuickSpawn;
    quickSpawnFlagKnown = true;
    // A draft start whose answer was lost settles when its session arrives.
    if (typeof quickSpawnOnSessions === 'function') quickSpawnOnSessions(next);
    // An open draft says whether the trial is on (quick-spawn.js).
    if (quickSpawnFlipped && typeof quickSpawnRerender === 'function') quickSpawnRerender();
    // And `skills.catchUp` (crow#1829): the Catch up item and row button.
    // Each row's signature carries whether it offers the button, so a flip
    // redraws exactly the rows it changes.
    if (typeof skillsCatchUpOn !== 'undefined') {
      skillsCatchUpOn = !!(res.flags && res.flags[CATCH_UP_FLAG_KEY] === true);
    }
    threadsChildrenOn = !!(res.flags && res.flags[CHILDREN_FLAG_KEY] === true);
    applySessionGroups(nextGroupsOn, nextGroups);
    sessionsLoaded = true;
    if (changed) persistSidebarCache();
    detectSessionSounds();
    markOpenSessionSeen();
    // The Inbox reads the sessions whose open requests changed (inbox.js,
    // crow#1714), whichever way this refresh ends.
    if (typeof inboxOnSessions === 'function') inboxOnSessions();
    // Dispatch runs waiting for approval ride the Inbox too, while the
    // `machines.dispatch` flag is on (inbox.js, crow#1824).
    if (typeof inboxOnDispatchFlag === 'function') {
      inboxOnDispatchFlag(!!(res.flags && res.flags['machines.dispatch'] === true));
    }
    // And the scheduled jobs that keep failing (inbox.js, crow#1980).
    if (typeof inboxOnFailingJobs === 'function') inboxOnFailingJobs(res.failing_jobs);
    // The New Manager dialog's Host field, while `machines.picker` is on
    // (machine-picker.js, crow#1832).
    if (typeof machinePickerOnFlags === 'function') machinePickerOnFlags(res.flags);
    // A deep link held back until the id could actually be judged (CROW-936).
    if (pendingRoute) {
      const route = pendingRoute;
      pendingRoute = null;
      // Detached from the enclosing try: we're past its catch by now, so a
      // rejection here would surface as an unhandled one rather than being
      // swallowed the way the "transient — next poll retries" intent expects.
      applyRoute(route).catch(() => {});
      return; // applyRoute re-renders via selectSession / showSessionNotFound
    }
    // The retention reaper deletes completed sessions out from under us. Without
    // this the open session just goes blank: renderHeader(undefined) returns
    // early, leaving an empty header, an orphan "+" tab and a frozen terminal.
    if (selectedId && !sessions.some((s) => s.id === selectedId)) {
      showSessionNotFound(selectedId);
      return; // showEmptyDetail renders the sidebar itself
    }
    renderSidebar();
    // The open SDK session's status line, and its view when a runtime switch
    // flipped it (agent-view.js, crow#1626).
    if (typeof onAgentViewSessions === 'function') onAgentViewSessions();
    if (selectedId) {
      const open = sessions.find((x) => x.id === selectedId);
      const nextScratch = (open && open.linked_scratch) || null;
      if (open && JSON.stringify(previousScratch) !== JSON.stringify(nextScratch)) {
        renderHeader(open);
      }
    }
  } catch (_) { /* transient — next poll retries */ }
}

// Batched live per-session state (remote-control + PR). Merged into the sidebar
// rows + detail header; empty when the desktop app isn't running.
async function refreshLive() {
  try {
    const res = await rpc('list-sessions-live');
    liveById = res.sessions || {};
  } catch (_) { return; }
  detectSessionSounds();
  renderSidebar();
  if (selectedId) {
    const s = sessions.find((x) => x.id === selectedId);
    if (s) renderHeaderIfChanged(s);
  }
}

function liveFor(id) { return liveById[id] || {}; }

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text != null) node.textContent = text;
  return node;
}

// The animated particle crow (CROW-1469), built once and kept: the sidebar
// reconciles in place (crow#1858) and even a forced rebuild re-appends this
// same node, so the canvas keeps its one WebGL context and the formation isn't
// replayed on each poll. The <img> of
// /brand.svg inside is the fallback when WebGL is unavailable.
let sidebarBrandNode = null;
function sidebarBrandmark() {
  if (sidebarBrandNode) return sidebarBrandNode;
  const host = el('div', 'brand-mark');
  host.id = 'brand-img';
  host.setAttribute('role', 'img');
  host.setAttribute('aria-label', 'Crow');
  const img = document.createElement('img');
  img.src = window.crowBrand ? window.crowBrand.src() : '/brand.svg';
  img.alt = '';
  host.appendChild(img);
  if (window.crowBrand) window.crowBrand.mount(host);
  sidebarBrandNode = host;
  return host;
}

// The sidebar is reconciled in place, not torn down (crow#1858). Each piece of
// it (the brand mark, the top stack, the bulk bar, each divider, each session
// row, the footer) is a keyed node with its own signature, built from only
// what that piece draws. A render draws the pieces whose signature changed (a
// session row into the node it has, crow#1898; any other as a new node), moves
// the ones whose place changed, removes the ones that left, and leaves
// every other node alone, so a pulsing dot keeps its phase while another
// agent's `doing_now` or token count ticks. Before this, any change to one
// whole-sidebar signature rebuilt every row, and restarted every animation,
// several times a second while agents worked.
//
// `lastSidebarSig` is the whole layout's signature, to skip a render that
// would change nothing. Setting it to null forces a full rebuild: every keyed
// node is dropped and built again (the manager drag, the recording toggle,
// boot recovery).
let lastSidebarSig = null;
// key → { node, sig, shape } for the nodes the last render placed.
let sidebarNodes = new Map();

// `list-sessions` rows without `context.idle_seconds` (crow#1799). The daemon
// works it out against its own clock on every call, so it differs on every
// poll. refreshSessions compares this view to decide whether the payload
// changed (and the sidebar cache is worth rewriting).
function sessionsSignatureView(list) {
  return (list || []).map((s) => {
    const c = s && s.context;
    if (!c || typeof c !== 'object' || !('idle_seconds' in c)) return s;
    const context = Object.assign({}, c);
    delete context.idle_seconds;
    return Object.assign({}, s, { context });
  });
}

// The top stack's signature (CROW-917): the Tickets card, the nav pills and
// their badges, the primary Manager pill, and the icon column. Session rows
// are not in it: each row has its own (sessionRowSignature).
function sidebarSignature() {
  const primary = sessions.find(isPrimaryManager);
  let manager = null;
  if (primary) {
    const ind = activityIndicator(primary);
    const rec = recordingRowView(primary);
    manager = [primary.id, selectedId === primary.id, ind.color, !!ind.pulse,
      !!liveFor(primary.id).remote_control_active, rec && rec.slice(0, 3)];
  }
  return JSON.stringify([
    selectedBoard, manager,
    boardData.tickets && boardData.tickets.counts,
    boardData.tickets && boardData.tickets.done_last_24h,
    boardData.reviews && boardData.reviews.unseen,
    scratchOpenCount(),
    // The Inbox's count (crow#1714): its requests aren't in `sessions`. And
    // whether its pill shows, which follows the SDK runtime flag: a flag
    // flipped by `loadUIConfig` must repaint the top stack.
    typeof inboxCount === 'function' ? inboxCount() : 0,
    typeof inboxOffered === 'function' ? inboxOffered() : false,
    // The bell's unread badge (CROW-909) — not store-backed, so name it here so
    // an appended notification actually repaints the badge.
    notifUnreadCount(),
    // The ↻ spins off this, and the local half isn't in `boardData` (CROW-771).
    ticketsRefreshing(),
    selectionMode,
    !!uiConfig.debugMode,
    // "+" says what it starts (crow#1834).
    threadsQuickSpawnOn,
  ]);
}

// What the sidebar should hold, in order: `{ key, sig, build, patch, shape,
// update }` per node. `build` makes a fresh node; `patch`, when given, updates
// a kept one with what its signature leaves out. `update(node, fresh)`, when
// given, draws a changed signature into the kept node, as long as `shape` is
// the same.
function sidebarPlan(now) {
  const plan = [];
  const keys = new Map();
  const add = (key, sig, build, patch, shape, update) => {
    // A key twice (a repeated title) gets a suffix, so neither steals the
    // other's node.
    const n = keys.get(key) || 0;
    keys.set(key, n + 1);
    plan.push({ key: n ? key + '#' + n : key, sig, build, patch, shape, update });
  };
  // `inGroup` indents a row under its group's heading (crow#1826). It isn't in
  // the row's signature: a row that joins or leaves a group keeps its node.
  const addRow = (s, drag, inGroup) => add('row:' + s.id, sessionRowSignature(s) + (drag ? '|drag' : ''), () => {
    const row = sessionRow(s);
    if (drag) attachExtraManagerDrag(row, s);
    if (inGroup) row.classList.add('in-group');
    return row;
  }, (node) => {
    patchSessionRow(node, s);
    if (node.classList.contains('in-group') !== !!inGroup) node.classList.toggle('in-group', !!inGroup);
  }, sessionRowShape(drag), updateSessionRow);
  const addHeading = (key, sig, selection, build, pill) => add(key, sig, build,
    (node) => patchHeading(node, pill), headingShape(selection), domMorph);
  const allSelected = (ids) => !!ids.length && ids.every((id) => selectedSessionIDs.has(id));

  add('brand', '', sidebarBrandmark);
  // Two-column sidebar top (CROW-917): a left stack [tickets → Reviews/Scorecard
  // → Manager] over a far-right column of four stacked icon buttons
  // [bell, gear, +, select], grouped and centered in the column (CROW-922).
  add('top', sidebarSignature(), () => {
    const top = el('div', 'sidebar-top');
    top.appendChild(sidebarLeftStack());
    top.appendChild(sidebarIconColumn());
    return top;
  });
  if (selectionMode) add('bulk', String(selectedSessionIDs.size) + '|' + threadsGroupsOn, bulkActionBar);

  // Cold start only: structured skeleton rows so the left pane isn't blank
  // while list-sessions is in flight. A cached empty workspace keeps the
  // remembered "No sessions" state instead of shimmering (CROW-613).
  if (!sessionsLoaded && !sessions.length && !sidebarCacheHit) {
    add('skeleton-divider', '', () => el('div', 'divider', 'Active'));
    for (let i = 0; i < 4; i++) {
      add('skeleton:' + i, String(!!uiConfig.hideSessionDetails), () => skeletonRow(i));
    }
    add('footer', '', sidebarStatusFooter);
    return plan;
  }

  // Extra Managers render as rows, no section header. The primary is the nav
  // pill (`isPrimaryManager`), not "first manager in the array" — a drop must
  // not be able to move the pill onto a different session (CROW-1294).
  // A settled extra Manager is under Settled instead (crow#1827), and a
  // snoozed one under Snoozed (crow#1828).
  const extras = extraManagersOf(sessions).filter((m) => !isSettledRow(m) && !snoozedInSidebar(m));
  const drag = !selectionMode && extras.length > 1;
  for (const m of extras) addRow(m, drag);

  // Sessions the new-session draft is starting, until their own rows arrive,
  // and the ones crowd refused (quick-spawn.js, crow#1834).
  const starting = typeof quickSpawnShown === 'function' ? quickSpawnShown(sessions) : [];
  if (starting.length) {
    add('quick-spawn-divider', '', () => el('div', 'divider', 'Starting'));
    for (const p of starting) add('quick-spawn:' + p.id, quickSpawnRowSignature(p), () => quickSpawnRow(p));
  }

  // A section's rows. With `threads.groups` on (crow#1826), each group with
  // members here first, as a heading over its members (only the open session
  // while the heading is folded), then the ungrouped rows.
  const addSectionRows = (section, rows) => {
    if (!threadsGroupsOn) {
      for (const s of rows) addRow(s, false);
      return;
    }
    const { groups, ungrouped } = splitSectionByGroup(rows);
    for (const { group, rows: members } of groups) {
      const collapsed = isGroupCollapsed(section, group.id);
      const pill = collapsed ? groupPill(members) : null;
      const ids = members.map((s) => s.id);
      const selection = selectionMode ? [ids, allSelected(ids)] : null;
      addHeading('group:' + section + ':' + group.id,
        groupHeadingSignature(section, group, members, collapsed, pill, selection), selection,
        () => groupHeading(section, group, members, collapsed, pill), pill);
      for (const s of members) {
        if (collapsed && s.id !== selectedId) continue;
        addRow(s, false, true);
      }
    }
    for (const s of ungrouped) addRow(s, false);
  };

  let shown = 0;
  for (const { title, rows, allIds } of groupSessions(sessions, now)) {
    const selection = selectionMode ? [allIds, allSelected(allIds)] : null;
    if (title === WORKING_TITLE) {
      addHeading('divider:' + title, JSON.stringify([rows.length, workingCollapsed, selection]), selection,
        () => workingShelfHeader(rows.length, allIds));
      // A folded shelf still counts: its sessions exist, so no "No sessions".
      shown += rows.length;
      if (workingCollapsed) continue;
      addSectionRows(title, rows);
      continue;
    }
    if (title === SETTLED_TITLE) {
      addHeading('divider:' + title, JSON.stringify([rows.length, settledExpanded, selection]), selection,
        () => settledSectionHeader(rows.length, allIds));
      // A folded section still counts: its sessions exist.
      shown += rows.length;
      if (!settledExpanded) continue;
      addSectionRows(title, rows);
      continue;
    }
    if (title === SNOOZED_TITLE) {
      addHeading('divider:' + title, JSON.stringify([rows.length, snoozedExpanded, selection]), selection,
        () => snoozedHeader(rows.length, allIds));
      shown += rows.length;
      if (!snoozedExpanded) continue;
      addSectionRows(title, rows);
      continue;
    }
    const collapsed = sectionsCollapsed.has(title);
    // Folded, the heading shows its most urgent row's pill, as a folded
    // group's does, so a session that needs you isn't hidden.
    const pill = collapsed ? groupPill(rows, SECTION_PILL_RANK) : null;
    addHeading('divider:' + title, JSON.stringify([rows.length, collapsed, pillSignature(pill), selection]), selection,
      () => sectionHeader(title, rows.length, allIds, collapsed, pill), pill);
    // Rows under a folded heading still count, as the folded shelf's do.
    shown += rows.length;
    if (!collapsed) addSectionRows(title, rows);
  }
  const anyManager = extras.length > 0 || sessions.some(isPrimaryManager);
  if ((sessionsLoaded || sidebarCacheHit) && !shown && !anyManager && !starting.length) {
    add('empty', '', () => el('div', 'empty', 'No sessions'));
  }
  // Last child: the phone-width status bar (CROW-1584), hidden on desktop.
  add('footer', '', sidebarStatusFooter);
  return plan;
}

// Which of `positions` (each node's current index among the root's children,
// -1 for a new node) can stay where it is: a longest increasing run. Every
// other node is moved, and moving a node restarts its animations, so this
// moves as few as it can.
function sidebarStayMask(positions) {
  const tails = [];      // tails[k]: smallest position ending a run of length k+1
  const tailAt = [];     // tailAt[k]: the plan index of that position
  const prev = new Array(positions.length).fill(-1);
  for (let i = 0; i < positions.length; i++) {
    const v = positions[i];
    if (v < 0) continue;
    let lo = 0;
    let hi = tails.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (tails[mid] < v) lo = mid + 1; else hi = mid;
    }
    tails[lo] = v;
    tailAt[lo] = i;
    prev[i] = lo > 0 ? tailAt[lo - 1] : -1;
  }
  const stay = new Array(positions.length).fill(false);
  for (let k = tailAt.length ? tailAt[tailAt.length - 1] : -1; k >= 0; k = prev[k]) stay[k] = true;
  return stay;
}

// Make `root` hold the plan's nodes in order, reusing every node whose
// signature is unchanged, and updating a changed session row in its node.
// Returns how many nodes it built, updated, moved and removed.
function reconcileSidebar(root, plan) {
  const before = sidebarNodes;
  const after = new Map();
  let built = 0;
  let rowsBuilt = 0;
  let updated = 0;
  const nodes = plan.map((item) => {
    const had = before.get(item.key);
    const held = had && had.node.parentNode === root ? had : null;
    let node;
    if (held && held.sig === item.sig) {
      node = held.node;
      if (item.patch) item.patch(node);
    } else {
      node = item.build();
      if (held && item.update && held.shape === item.shape && item.update(held.node, node)) {
        node = held.node;
        updated++;
      } else {
        built++;
        if (item.key.startsWith('row:')) rowsBuilt++;
      }
    }
    after.set(item.key, { node, sig: item.sig, shape: item.shape });
    return node;
  });
  const wanted = new Set(nodes);
  let removed = 0;
  for (const child of Array.from(root.childNodes)) {
    if (!wanted.has(child)) { root.removeChild(child); removed++; }
  }
  const at = new Map(Array.from(root.childNodes, (n, i) => [n, i]));
  const stay = sidebarStayMask(nodes.map((n) => (at.has(n) ? at.get(n) : -1)));
  let moved = 0;
  let anchor = null;
  for (let i = nodes.length - 1; i >= 0; i--) {
    if (!stay[i]) {
      if (at.has(nodes[i])) moved++;
      root.insertBefore(nodes[i], anchor);
    }
    anchor = nodes[i];
  }
  sidebarNodes = after;
  return { built, rowsBuilt, updated, moved, removed };
}

function renderSidebar() {
  // Before anything else, even mid-drag: a row that stopped working starts
  // its hold now, not on the render after the drag (crow#1819).
  const now = Date.now();
  trackWorkingShelf(sessions, now);
  if (managerDrag) {
    // A poll mid-drag must not rebuild the row the pointer is holding.
    // Clearing the signature makes the next render (after pointerup) rebuild.
    lastSidebarSig = null;
    return;
  }
  // The phone's ☰ carries the Inbox's count while the sidebar is hidden.
  if (typeof renderInboxBadge === 'function') renderInboxBadge();
  const root = document.getElementById('sidebar');
  const plan = sidebarPlan(now);
  const sig = JSON.stringify(plan.map((item) => [item.key, item.sig]));
  if (lastSidebarSig === null) sidebarNodes = new Map(); // forced: build every node again
  else if (sig === lastSidebarSig && plan.every((item) => {
    const had = sidebarNodes.get(item.key);
    return had && had.node.parentNode === root;
  })) {
    // Nothing the sidebar draws changed: only bring kept rows' tooltips up to date.
    for (const item of plan) if (item.patch) item.patch(sidebarNodes.get(item.key).node);
    return;
  }
  lastSidebarSig = sig;
  const { built, rowsBuilt, updated, moved, removed } = reconcileSidebar(root, plan);
  // crow#1801 / crow#1858: renders that changed the sidebar's DOM, and how
  // many session rows they built as new nodes (one updated in place isn't
  // counted, crow#1898), per diagnostic snapshot.
  if (window.crowDiag && (built || updated || moved || removed)) {
    window.crowDiag.count('sidebar_renders');
    if (rowsBuilt) window.crowDiag.count('sidebar_rows_rebuilt', rowsBuilt);
  }
}

// The primary Manager is the nav pill. `is_primary_manager` is authoritative.
// A sidebar cache written before that flag existed still names the well-known
// id; an explicit false never promotes a row into the pill.
const PRIMARY_MANAGER_ID = '00000000-0000-0000-0000-000000000000';
function isPrimaryManager(s) {
  if (!s || s.kind !== 'manager') return false;
  if (s.is_primary_manager === true) return true;
  if (s.is_primary_manager === false) return false;
  return String(s.id).toLowerCase() === PRIMARY_MANAGER_ID;
}

function extraManagersOf(list) {
  return list.filter((s) => s.kind === 'manager' && !isPrimaryManager(s));
}

// Permute extra Managers among the indices they already occupy. `beforeId`
// null places `movingId` last. Returns `list` unchanged (same reference) when
// the drop doesn't move anything, so the caller can skip the RPC.
function reorderExtraManagers(list, movingId, beforeId) {
  const extras = extraManagersOf(list);
  const movingIdx = extras.findIndex((s) => s.id === movingId);
  if (movingIdx < 0) return list;
  const currentBefore = movingIdx + 1 < extras.length ? extras[movingIdx + 1].id : null;
  if ((beforeId || null) === currentBefore) return list;
  const moving = extras[movingIdx];
  const rest = extras.filter((s) => s.id !== movingId);
  let insertAt = rest.length;
  if (beforeId) {
    const i = rest.findIndex((s) => s.id === beforeId);
    if (i < 0) return list;
    insertAt = i;
  }
  rest.splice(insertAt, 0, moving);
  const next = list.slice();
  let k = 0;
  for (let i = 0; i < next.length; i++) {
    if (next[i].kind === 'manager' && !isPrimaryManager(next[i])) next[i] = rest[k++];
  }
  return next;
}

// Place server session objects into the local extra-Manager order. Ids the
// local order doesn't mention (a Manager created while the drag was in
// flight) follow, which is also where `create-manager` appends them.
function applyExtraManagerOrder(list, orderIds) {
  const extras = extraManagersOf(list);
  const byId = new Map(extras.map((s) => [s.id, s]));
  const placed = [];
  const seen = new Set();
  for (const id of orderIds) {
    const s = byId.get(id);
    if (!s || seen.has(id)) continue;
    placed.push(s);
    seen.add(id);
  }
  for (const s of extras) if (!seen.has(s.id)) placed.push(s);
  const next = list.slice();
  let k = 0;
  for (let i = 0; i < next.length; i++) {
    if (next[i].kind === 'manager' && !isPrimaryManager(next[i]) && k < placed.length) {
      next[i] = placed[k++];
    }
  }
  return next;
}

function managersInSidebarOrder(list) {
  const primary = [];
  const extras = [];
  for (const m of list) {
    if (m.kind !== 'manager') continue;
    if (isPrimaryManager(m)) primary.push(m);
    else extras.push(m);
  }
  return primary.concat(extras);
}

function attachExtraManagerDrag(row, session) {
  row.dataset.extraManager = '1';
  row.dataset.sessionId = session.id;
  const lead = row.querySelector('.row-lead');
  if (!lead) return;
  const grip = el('button', 'mgr-grip', '⋮⋮');
  grip.type = 'button';
  grip.title = 'Drag to reorder';
  grip.setAttribute('aria-label', 'Drag to reorder');
  grip.addEventListener('click', (e) => { e.preventDefault(); e.stopPropagation(); });
  // The row's long-press listens for touchstart. A grip drag is not a menu.
  grip.addEventListener('touchstart', (e) => e.stopPropagation(), { passive: true });
  grip.addEventListener('pointerdown', (e) => startManagerDrag(e, session, row));
  lead.insertBefore(grip, lead.firstChild);
}

function startManagerDrag(e, session, row) {
  if (selectionMode || managerDrag) return;
  if (e.button != null && e.button !== 0) return;
  e.preventDefault();
  e.stopPropagation();
  const grip = e.currentTarget;
  const pointerId = e.pointerId;
  managerDrag = { movingId: session.id, pointerId: pointerId, startY: e.clientY, active: false, beforeId: null, row: row };
  try { grip.setPointerCapture(pointerId); } catch (_) {}
  let ended = false;
  function finish(ev) {
    if (ended) return;
    const drag = managerDrag;
    if (!drag || (ev.pointerId != null && ev.pointerId !== drag.pointerId)) return;
    ended = true;
    grip.removeEventListener('pointermove', onMove);
    grip.removeEventListener('pointerup', finish);
    grip.removeEventListener('pointercancel', finish);
    grip.removeEventListener('lostpointercapture', finish);
    const movingId = drag.movingId;
    const beforeId = drag.beforeId;
    const active = drag.active;
    managerDrag = null;
    document.body.classList.remove('mgr-reordering');
    clearManagerDropMarkers();
    if (active && ev.type === 'pointerup') commitManagerReorder(movingId, beforeId);
    else {
      lastSidebarSig = null;
      renderSidebar();
    }
  }
  function onMove(ev) {
    const drag = managerDrag;
    if (!drag || ev.pointerId !== drag.pointerId) return;
    if (!drag.active && Math.abs(ev.clientY - drag.startY) < 4) return;
    drag.active = true;
    drag.row.classList.add('mgr-dragging');
    document.body.classList.add('mgr-reordering');
    drag.beforeId = managerDropBeforeId(ev.clientY, drag.movingId);
    paintManagerDrop(drag.movingId, drag.beforeId);
  }
  grip.addEventListener('pointermove', onMove);
  grip.addEventListener('pointerup', finish);
  grip.addEventListener('pointercancel', finish);
  // pointerup releases capture, which then fires lostpointercapture. `ended`
  // makes that second event a no-op. If capture is lost without a pointerup,
  // this cancels the drag instead of leaving the sidebar frozen.
  grip.addEventListener('lostpointercapture', finish);
}

function managerDropBeforeId(clientY, movingId) {
  const rows = document.querySelectorAll('#sidebar .session-row[data-extra-manager]');
  for (const row of rows) {
    if (row.dataset.sessionId === movingId) continue;
    const rect = row.getBoundingClientRect();
    if (clientY < rect.top + rect.height / 2) return row.dataset.sessionId;
  }
  return null;
}

function paintManagerDrop(movingId, beforeId) {
  clearManagerDropMarkers();
  const rows = [...document.querySelectorAll('#sidebar .session-row[data-extra-manager]')];
  if (beforeId) {
    const target = rows.find((r) => r.dataset.sessionId === beforeId);
    if (target) target.classList.add('mgr-drop-before');
    return;
  }
  const last = rows.filter((r) => r.dataset.sessionId !== movingId).pop();
  if (last) last.classList.add('mgr-drop-after');
}

function clearManagerDropMarkers() {
  document.querySelectorAll('.mgr-drop-before, .mgr-drop-after').forEach((n) => {
    n.classList.remove('mgr-drop-before', 'mgr-drop-after');
  });
}

function managerReorderParams(movingId, beforeId, list) {
  if (beforeId) return { session_id: movingId, before_id: beforeId };
  const extras = extraManagersOf(list);
  const idx = extras.findIndex((s) => s.id === movingId);
  if (idx <= 0) return null;
  return { session_id: movingId, after_id: extras[idx - 1].id };
}

function commitManagerReorder(movingId, beforeId) {
  const next = reorderExtraManagers(sessions, movingId, beforeId);
  if (next === sessions) {
    lastSidebarSig = null;
    renderSidebar();
    return;
  }
  const params = managerReorderParams(movingId, beforeId, next);
  if (!params) {
    lastSidebarSig = null;
    renderSidebar();
    return;
  }
  sessions = next;
  lastSidebarSig = null;
  renderSidebar();
  const gen = managerReorderChainGen;
  managerReorderInFlight++;
  managerReorderChain = managerReorderChain.then(() => {
    if (gen !== managerReorderChainGen) {
      managerReorderInFlight = Math.max(0, managerReorderInFlight - 1);
      managerReorderEpoch++;
      return;
    }
    return deliverManagerReorder(params);
  });
}

async function deliverManagerReorder(params) {
  try {
    await rpc('reorder-manager', params);
  } catch (e) {
    managerReorderChainGen++;
    try {
      const res = await rpc('list-sessions');
      sessions = res.sessions || sessions;
    } catch (_) { /* next poll retries */ }
    lastSidebarSig = null;
    renderSidebar();
    alertModal('Could not reorder Manager: ' + (e.message || e));
  } finally {
    managerReorderInFlight = Math.max(0, managerReorderInFlight - 1);
    managerReorderEpoch++;
  }
}

// Placeholder session card matching .session-row geometry so real rows swap in
// without a full re-layout jump (CROW-613).
function skeletonRow(i) {
  const row = el('div', 'session-row skeleton-row');
  row.setAttribute('aria-hidden', 'true');
  // Stagger the shimmer so the column doesn't pulse in lockstep.
  row.style.setProperty('--skel-delay', ((i % 4) * 0.12) + 's');
  const top = el('div', 'row-top');
  top.appendChild(el('span', 'skel skel-agent'));
  top.appendChild(el('span', 'skel skel-name'));
  top.appendChild(el('span', 'skel skel-dot'));
  row.appendChild(top);
  if (!uiConfig.hideSessionDetails) {
    row.appendChild(el('div', 'skel skel-subtle'));
    row.appendChild(el('div', 'skel skel-meta'));
  }
  return row;
}

// ---- Multi-select (#5 / CROW-593) ----------------------------------------

function toggleSelect(id) {
  if (selectedSessionIDs.has(id)) selectedSessionIDs.delete(id);
  else selectedSessionIDs.add(id);
  renderSidebar();
}

// A status section's heading (Jobs, Active, Completed, …). `ids` is the
// section's full id set (survivors + PR-collapsed rows), so "select all"
// reaches the hidden rows too.
function sectionHeader(title, count, ids, collapsed, pill) {
  return foldableHeader({
    title, count, ids, collapsed, pill, what: 'the ' + title + ' section',
    onToggle: () => setSectionCollapsed(title, !sectionsCollapsed.has(title)),
  });
}

// A section's heading: a toggle that folds the section to its heading and
// says how many sessions it holds, then in selection mode its select-all.
// `what` names what it shows and hides, for the tooltip. The node outlives
// its state (headingShape), so `onToggle` reads the state when it runs.
function foldableHeader({ title, count, ids, collapsed, pill, what, cls, onToggle }) {
  const head = el('div', 'divider divider-sel' + (cls ? ' ' + cls : ''));
  const toggle = el('button', 'shelf-toggle');
  toggle.type = 'button';
  toggle.setAttribute('aria-expanded', String(!collapsed));
  toggle.title = (collapsed ? 'Show ' : 'Hide ') + what;
  toggle.appendChild(el('span', 'shelf-chevron', collapsed ? '▸' : '▾'));
  toggle.appendChild(el('span', 'divider-label', title));
  toggle.appendChild(el('span', 'shelf-count', String(count)));
  if (pill) toggle.appendChild(sdkPillNode(pill));
  toggle.onclick = (e) => {
    e.stopPropagation();
    onToggle();
  };
  head.appendChild(toggle);
  if (selectionMode) head.appendChild(selectAllButton(ids));
  return head;
}

function selectAllButton(ids) {
  const allSel = ids.length && ids.every((id) => selectedSessionIDs.has(id));
  const btn = el('button', 'divider-selall', allSel ? 'Clear' : 'All');
  btn.title = allSel ? 'Deselect all in section' : 'Select all in section';
  btn.onclick = (e) => {
    e.stopPropagation();
    if (allSel) ids.forEach((id) => selectedSessionIDs.delete(id));
    else ids.forEach((id) => selectedSessionIDs.add(id));
    renderSidebar();
  };
  return btn;
}

// The Working section's heading (crow#1819).
function workingShelfHeader(count, ids) {
  return foldableHeader({
    title: WORKING_TITLE, count, ids, collapsed: workingCollapsed, cls: 'divider-shelf',
    what: 'the sessions that are working', onToggle: () => setWorkingCollapsed(!workingCollapsed),
  });
}

// The Settled section's heading (crow#1827): folded by default.
function settledSectionHeader(count, ids) {
  return foldableHeader({
    title: SETTLED_TITLE, count, ids, collapsed: !settledExpanded, cls: 'divider-shelf divider-settled',
    what: 'the settled sessions', onToggle: () => setSettledExpanded(!settledExpanded),
  });
}

// The Snoozed section's heading (crow#1828): folded by default.
function snoozedHeader(count, ids) {
  return foldableHeader({
    title: SNOOZED_TITLE, count, ids, collapsed: !snoozedExpanded, cls: 'divider-shelf divider-snoozed',
    what: 'the snoozed sessions', onToggle: () => setSnoozedExpanded(!snoozedExpanded),
  });
}

// "N selected" + cancel + bulk-delete, mirroring the desktop bulkActionBar.
function bulkActionBar() {
  const bar = el('div', 'bulk-bar');
  bar.appendChild(el('span', 'bulk-count', selectedSessionIDs.size + ' selected'));
  bar.appendChild(el('div', 'bulk-spacer'));
  const cancel = el('button', 'bulk-x', '✕');
  cancel.title = 'Cancel selection';
  cancel.onclick = () => { selectionMode = false; selectedSessionIDs.clear(); renderSidebar(); };
  bar.appendChild(cancel);
  // Put the ticked sessions in a group (crow#1826).
  if (selectedSessionIDs.size && threadsGroupsOn) {
    const group = el('button', 'bulk-group', 'Group…');
    group.type = 'button';
    group.title = 'Add the selected sessions to a group';
    group.onclick = () => groupSelectedSessions(group);
    bar.appendChild(group);
  }
  if (selectedSessionIDs.size) {
    const del = el('button', 'bulk-delete');
    del.appendChild(icon('trash', 12));
    del.appendChild(el('span', null, '(' + selectedSessionIDs.size + ')'));
    del.title = 'Delete selected sessions';
    del.onclick = () => bulkDeleteSelected();
    bar.appendChild(del);
  }
  return bar;
}

async function bulkDeleteSelected() {
  const ids = [...selectedSessionIDs];
  if (!ids.length) return;
  if (!await confirmModal('Delete ' + ids.length + ' session' + (ids.length === 1 ? '' : 's')
    + '? This removes their worktrees and terminals.', { okLabel: 'Delete', danger: true })) return;
  let failed = 0;
  for (const id of ids) {
    try {
      await rpc('delete-session', { session_id: id });
      sessions = sessions.filter((x) => x.id !== id);
      selectedSessionIDs.delete(id);
    } catch (_) { failed++; }
  }
  if (selectedId && !sessions.some((x) => x.id === selectedId)) {
    // `replace` for the same reason as deleteSession — nothing to go back to.
    navigate({ view: 'home' }, { replace: true });
    showHome();
  }
  selectionMode = false;
  renderSidebar();
  if (failed) alertModal(failed + ' session(s) could not be deleted.');
}

// Small inline-SVG icons (monochrome, inherit currentColor so they take each
// button's/cell's color) — the web analog of the desktop's SF Symbols.
const ICONS = {
  eye: '<path d="M1.5 8S4 3.5 8 3.5 14.5 8 14.5 8 12 12.5 8 12.5 1.5 8 1.5 8Z"/><circle cx="8" cy="8" r="1.8"/>',
  check: '<path d="M3 8.5l3.2 3.2L13 4.5"/>',
  uturn: '<path d="M6.5 11H9.5a3 3 0 0 0 0-6H4"/><path d="M6 3 3.5 5.5 6 8"/>',
  trash: '<path d="M3 4.5h10"/><path d="M6.5 4.5V3h3v1.5"/><path d="M4.8 4.5l.6 8.5h5.2l.6-8.5"/>',
  merge: '<circle cx="5" cy="3.5" r="1.4"/><circle cx="5" cy="12.5" r="1.4"/><circle cx="11" cy="5.5" r="1.4"/><path d="M5 5v7"/><path d="M11 7a4 4 0 0 1-4 4H5"/>',
  tag: '<path d="M2.5 4H9L13.5 8 9 12H2.5z"/><circle cx="5" cy="8" r="1"/>',
  clock: '<circle cx="8" cy="8" r="5.5"/><path d="M8 5v3.2l2 1.3"/>',
  pencil: '<path d="M10.5 3 13 5.5l-7 7H3.5V10z"/>',
  warning: '<path d="M8 2.5l6 11H2z"/><path d="M8 6.5v3.2"/><path d="M8 11.6v.2"/>',
  tray: '<path d="M2.5 4.5h11v7h-11z"/><path d="M2.5 9h3l1 1.5h3L13.5 9"/>',
  flag: '<path d="M4 2.5v11"/><path d="M4 3.5h7.5L9.8 6 11.5 8.5H4"/>',
  bolt: '<path d="M9 2 3.5 9H7l-1 5 6.5-7.5H8.5z"/>',
  checkCircle: '<circle cx="8" cy="8" r="5.8"/><path d="M5.6 8.2 7.3 9.9 10.6 6.2"/>',
  checkSquare: '<rect x="2.5" y="2.5" width="11" height="11" rx="2"/><path d="M5.5 8.2 7.2 9.9 10.6 6"/>',
  close: '<path d="M4 4l8 8M12 4l-8 8"/>',
  wrench: '<path d="M11.8 2.4a2.8 2.8 0 0 0-3.3 3.7L2.9 11.7a1.3 1.3 0 0 0 1.8 1.8l5.6-5.6a2.8 2.8 0 0 0 3.7-3.3l-1.9 1.9-1.6-.4-.4-1.6z"/>',
  logout: '<path d="M6.5 3.5H3.5v9h3"/><path d="M12.5 8H6.5"/><path d="M10 5.5 12.5 8 10 10.5"/>',
  help: '<circle cx="8" cy="8" r="5.8"/><path d="M6.3 6.5a1.7 1.7 0 1 1 2.4 1.6c-.5.3-.7.6-.7 1.1v.3"/><path d="M8 11.3v.15"/>',
  code: '<path d="M6 5 2.5 8 6 11"/><path d="M10 5l3.5 3-3.5 3"/>',
  terminal: '<rect x="2" y="3" width="12" height="10" rx="1.5"/><path d="M4.5 6.5 6.5 8l-2 1.5"/><path d="M8 9.5h3"/>',
  comment: '<path d="M2.5 3.5h11v7h-6l-3 2.5v-2.5h-2z"/>',
  follow: '<path d="M2.5 8h7.5"/><path d="M7 4.5 10.5 8 7 11.5"/><path d="M13.5 3.5v9"/>',
  speaker: '<path d="M2.5 6.2h2.3L8 3.5v9L4.8 9.8H2.5z"/><path d="M10.6 6a2.8 2.8 0 0 1 0 4"/><path d="M12.4 4.3a5.3 5.3 0 0 1 0 7.4"/>',
  bell: '<path d="M4.5 7a3.5 3.5 0 0 1 7 0c0 3 1 4 1.5 4.5H3C3.5 11 4.5 10 4.5 7Z"/><path d="M6.6 13a1.6 1.6 0 0 0 2.8 0"/>',
  pin: '<path d="M8 2.2c.7 0 1.3.3 1.7.8.4.5.5 1.1.4 1.7-.2 1.1-1.1 2.1-2.1 3.6v3.2M8 2.2c-.7 0-1.3.3-1.7.8-.4.5-.5 1.1-.4 1.7.2 1.1 1.1 2.1 2.1 3.6"/><path d="M5.4 6.4h5.2"/>',
  paperclip: '<path d="M13 7.5 8.2 12.3a3 3 0 0 1-4.2-4.2l5.3-5.3a2 2 0 0 1 2.8 2.8L6.8 10.9a1 1 0 0 1-1.4-1.4L10 4.9"/>',
  tiles: '<rect x="2.5" y="2.5" width="4.6" height="4.6" rx=".8"/><rect x="8.9" y="2.5" width="4.6" height="4.6" rx=".8"/><rect x="2.5" y="8.9" width="4.6" height="4.6" rx=".8"/><rect x="8.9" y="8.9" width="4.6" height="4.6" rx=".8"/>',
  // Settle a session as done for now (crow#1827): a tray.
  settle: '<path d="M2.5 9.5h3l1 1.5h3l1-1.5h3"/><path d="M2.5 9.5v3a1 1 0 0 0 1 1h9a1 1 0 0 0 1-1v-3L11.7 4.3a1 1 0 0 0-.9-.8H5.2a1 1 0 0 0-.9.8z"/>',
  // Running subagents on an SDK session's row (#1627).
  bot:'<rect x="3" y="5.5" width="10" height="7.5" rx="2"/><path d="M8 5.5V3.2"/><circle cx="8" cy="2.4" r=".8"/><path d="M6.2 8.6v1.2M9.8 8.6v1.2"/><path d="M1.5 8.5v2M14.5 8.5v2"/>',
};
function icon(name, size) {
  const span = el('span', 'ico');
  const s = size || 13;
  span.innerHTML = '<svg width="' + s + '" height="' + s + '" viewBox="0 0 16 16" fill="none" '
    + 'stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">'
    + (ICONS[name] || '') + '</svg>';
  return span;
}

// ---------------------------------------------------------------------------
// Detail + terminal tabs
// ---------------------------------------------------------------------------

// Drop any session/board selection and show #detail-empty carrying `msg`.
// One implementation behind three callers that used to open-code it: the
// router's home and not-found states, and the post-delete cleanup that
// deleteSession and bulkDeleteSelected each had their own near-identical copy of.
//
// Removing `has-selection` is what reveals #detail-empty and hides the terminal
// (`#app:not(.has-selection) #terminal-wrap { visibility: hidden }`, app.css) —
// no separate hiding logic needed.
function showEmptyDetail(msg, opts) {
  const o = opts || {};
  selectedId = null;
  selectedBoard = null;
  if (typeof stopChatSpeech === 'function') stopChatSpeech(); // #1488
  if (typeof cancelChatFollow === 'function') cancelChatFollow(); // #1507
  if (typeof leaveAgentView === 'function') leaveAgentView(); // crow#1626
  terminals = [];
  activeTerminal = null;
  // CROW-979: the ↻ that was spinning belonged to the session we just dropped, and
  // its `onopen` may never come (the socket is being torn down with it). Clearing
  // after `selectedId` is already null makes the repaint a no-op — the header is
  // emptied below regardless — but leaves no stale flag for the next selection.
  clearTerminalReloadPending();
  const app = document.getElementById('app');
  app.classList.remove('has-selection', 'board-active', 'mobile-show-sidebar');
  // On narrow screens `#app:not(.has-selection) #detail` is display:none, which
  // would hide the not-found message entirely — this class re-shows it.
  app.classList.toggle('route-missing', !!o.missing);
  document.getElementById('detail-header').innerHTML = '';
  document.getElementById('tabbar').innerHTML = '';
  document.getElementById('board').innerHTML = '';

  const empty = document.getElementById('detail-empty');
  if (empty) {
    const label = empty.querySelector('.empty-msg');
    if (label) label.textContent = msg || 'Select a session';
    let sub = empty.querySelector('.empty-sub');
    if (o.detail) {
      if (!sub) { sub = el('div', 'empty-sub'); empty.appendChild(sub); }
      sub.textContent = o.detail;
    } else if (sub) { sub.remove(); }
    let back = empty.querySelector('.empty-back');
    if (o.missing) {
      if (!back) {
        back = el('button', 'empty-back', 'Back to sessions');
        back.type = 'button';
        // navigate() suppresses the hashchange for its own write, so drive the
        // view directly rather than waiting for a round-trip that won't come.
        back.onclick = () => { navigate({ view: 'home' }); showHome(); };
        empty.appendChild(back);
      }
    } else if (back) { back.remove(); }
  }
  renderSidebar();
}

function showHome() { showEmptyDetail('Select a session'); }

// A URL naming a session that isn't there. Crow's retention reaper deletes
// completed sessions (worktree and branch included), so a dead link is the
// normal case for any URL that's been sitting in a chat log — it gets a real
// message rather than the blank pane an unguarded selectedId used to leave.
//
// The id is echoed back only when it actually looks like one. It reaches here
// straight from the fragment, and this card is precisely what a *shared, stale*
// link lands on — the one place a reader is primed to believe an explanation. An
// unbounded echo let a crafted link render arbitrary prose inside Crow's own
// chrome (content spoofing, CWE-451) and, since `.empty-sub` caps width but not
// height, push the "Back to sessions" button — the card's only recovery
// affordance — off screen. Sessions are UUIDs, so requiring that shape costs
// nothing; anything else is simply not repeated, and is still visible in the
// address bar for diagnosis (review).
const SESSION_ID_SHAPE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function showSessionNotFound(id) {
  showEmptyDetail('Session not found', {
    missing: true,
    detail: 'It may have been deleted — Crow removes completed sessions automatically.'
      + (SESSION_ID_SHAPE.test(String(id || '')) ? ' (' + id + ')' : ''),
  });
}
