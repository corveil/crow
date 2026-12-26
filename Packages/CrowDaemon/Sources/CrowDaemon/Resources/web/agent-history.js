'use strict';
// Crow web UI — older pages of an SDK session's threads (crow#1732).
//
// The subscribe's snapshot (agent-stream.js) holds the main thread's newest
// items only: about 64 KB of them for a view that holds nothing yet, else
// 200 at most, under 1 MiB. A subagent's items never count against it, so a
// Manager that fanned out still opens at its first prompts. Everything older,
// and each subagent's thread, comes from
// `get-agent-snapshot {session_id, thread_id, before_ordinal?, max_bytes?}`:
//
//   - The main thread pages back when it is scrolled to within a screen of
//     its top and its last page said `has_more_before`. The rows go in above
//     what is on screen without moving it (agent-view.js keeps the scroll).
//     The same rule fills a window taller than the first page, one page
//     after another, without a scroll.
//   - A subagent's thread (`thread_id` = its task call's item id) fetches its
//     newest page when it opens, then pages back the same way. A thread none
//     of whose items are loaded waits for that page before the view decides
//     the session doesn't have it.
//   - Older pages start as small as the first and follow the link
//     (`agentPageTook`): each that comes quickly doubles the next, up to a
//     full page, so scrolling through a long session costs few round trips;
//     one that comes slowly halves it, and a failed one starts small again.
//   - One page request at a time. A failed one shows a Retry row, until the
//     button or a new subscribe (`agentPagesOnSync`) asks again: a page lost
//     with its connection comes once the connection is back.
//   - The top of a timeline says where it stands: "Loading earlier
//     messages…" while older items remain, and "Start of conversation" once
//     a page says there are none. A subagent's thread starts with its
//     prompt, so only the main thread gets the start marker.
//   - A later snapshot (a `too_large` reset, a reopened socket) keeps the
//     pages loaded (agent-view.js `agentOnSnapshot`). It joins them when it
//     holds an item the view has, or is the whole thread. Else it lies above
//     them all, and what the view missed lies between: when the view was at
//     most AGENT_GAP_EVENTS behind, it fetches that stretch at once, page by
//     page down from the snapshot until one meets what it holds. (After a
//     `too_large` reset the snapshot can be empty: the one newest item that
//     didn't fit is the stretch.) Further behind, the view starts over from
//     the snapshot. A subagent's thread fetches its newest page again the
//     next time it shows, for what changed while the stream was down, and
//     keeps or starts over the same way.
//
// Each thread's pager, in `view.pages`, keyed 'main' or by the task call's
// item id: { fetched, more, before, gap, loading, error, stale, behind }.
// `before` is where the pages loaded end, `gap` where the stretch missed
// above them starts (null: none), `loading` the kind of page on its way
// ('newest', 'older' or 'gap'), and `behind` how far behind the snapshot
// that made the thread stale found the view.

const AGENT_MAIN_THREAD = 'main';

// How many events behind a later snapshot may find the view and still keep
// the pages loaded: the stretch missed holds at most that many items, a few
// pages.
const AGENT_GAP_EVENTS = 1000;

// How large an older page may be asked for: crowd's own ceiling, 1 MiB.
const AGENT_MAX_PAGE_BYTES = 1024 * 1024;
// A page that took less than this makes the next one twice as large, and one
// that took more than the second half as large.
const AGENT_PAGE_FAST_MS = 1000;
const AGENT_PAGE_SLOW_MS = 4000;

AGENT_LAYOUT_ROWS.add('history');

// The size of the next older page, from how long the last one took. `ms`
// null: it failed.
function agentPageTook(view, ms) {
  if (ms == null) view.pageBytes = AGENT_FIRST_PAGE_BYTES;
  else if (ms < AGENT_PAGE_FAST_MS) view.pageBytes = Math.min(view.pageBytes * 2, AGENT_MAX_PAGE_BYTES);
  else if (ms > AGENT_PAGE_SLOW_MS) view.pageBytes = Math.max(view.pageBytes / 2, AGENT_FIRST_PAGE_BYTES);
}

function agentPager(view, thread) {
  const key = thread || AGENT_MAIN_THREAD;
  let pager = view.pages.get(key);
  if (!pager) {
    // Until a page answers, older items may exist.
    pager = {
      fetched: false, more: true, before: null, gap: null, loading: false, error: null, stale: false, behind: null,
    };
    view.pages.set(key, pager);
  }
  return pager;
}

// What a page says about older items: { more, before }. A page that says
// there are more but not where they start can't be paged on from.
function agentPageCursor(page) {
  const before = typeof page.before_ordinal === 'number' ? page.before_ordinal : null;
  const more = page.has_more_before === true && before != null;
  return { more, before: more ? before : null };
}

// Whether a page meets what the view holds of its thread: it is the whole
// thread, or holds an item the view has. One that only came beside a page
// (`view.carried`) may sit anywhere, so it doesn't count.
function agentPageMeets(view, rows, page) {
  if (!page.has_more_before) return true;
  return rows.some((r) => view.items.has(r.item.item_id) && !view.carried.has(r.item.item_id));
}

// Whether the view holds items of the thread from a page or live.
function agentThreadHolds(view, thread) {
  const want = thread || null;
  for (const item of view.items.values()) {
    if ((item.parent_item_id || null) === want && !view.carried.has(item.item_id)) return true;
  }
  return false;
}

// What a thread's newest page does with what the view holds of the thread:
// { meets, gap }. A page that doesn't meet it lies above it all (a thread's
// newest page holds every item of the thread from its oldest on), and the
// stretch between is missing. The view keeps its pages and fetches that
// stretch (`gap`) when it had pages of the thread, with no stretch already
// missing, and is at most AGENT_GAP_EVENTS behind (`behind`, in
// session_seq); else it starts the thread over from the page.
function agentNewestKeeps(view, thread, rows, page, behind) {
  if (agentPageMeets(view, rows, page)) return { meets: true, gap: false };
  const pager = view.pages.get(thread || AGENT_MAIN_THREAD);
  const gap = !!pager && pager.fetched && pager.gap == null && agentPageCursor(page).more
    && typeof behind === 'number' && behind <= AGENT_GAP_EVENTS && agentThreadHolds(view, thread);
  return { meets: false, gap };
}

// The subscribe's snapshot, as the main thread's newest page: how far behind
// it finds the view is how far past the last event the view took it reads.
function agentSnapshotKeeps(view, rows, snap) {
  const at = typeof snap.snapshot_session_seq === 'number' ? snap.snapshot_session_seq : null;
  const behind = at != null && typeof view.seenSeq === 'number' ? at - view.seenSeq : null;
  return agentNewestKeeps(view, null, rows, snap, behind);
}

// A thread's newest page came: it starts the pager; or it joins the pages
// loaded, and the cursor stays where they reached; or it lies above them,
// and the stretch between is fetched next, from its cursor down.
function agentPagerTakeNewest(pager, page, keeps) {
  const next = agentPageCursor(page);
  if (pager.fetched && keeps.gap) {
    pager.gap = next.before;
  } else if (pager.fetched && keeps.meets) {
    if (!next.more) {
      // The whole thread: nothing is missing or older.
      pager.more = false;
      pager.before = null;
      pager.gap = null;
    } else if (!pager.more) {
      pager.before = null;
    } else if (pager.before == null || next.before < pager.before) {
      pager.before = next.before;
    }
  } else {
    pager.more = next.more;
    pager.before = next.before;
    pager.gap = null;
  }
  pager.fetched = true;
  pager.stale = false;
  pager.behind = null;
}

// The subscribe's snapshot is the main thread's newest page (agent-view.js
// `agentOnSnapshot`, after it merged the rows). A subagent's thread loaded
// before it may have changed while the stream was down: it fetches its
// newest page again when it next shows, and remembers how far behind the
// view was (a second snapshot before then adds to it).
function agentPagesOnSnapshot(view, snap, keeps) {
  agentPagerTakeNewest(agentPager(view, AGENT_MAIN_THREAD), snap, keeps);
  const at = typeof snap.snapshot_session_seq === 'number' ? snap.snapshot_session_seq : null;
  const behind = at != null && typeof view.seenSeq === 'number' ? at - view.seenSeq : null;
  for (const [key, pager] of view.pages) {
    if (key === AGENT_MAIN_THREAD || !pager.fetched) continue;
    pager.behind = behind == null || (pager.stale && pager.behind == null) ? null
      : behind + (pager.stale ? pager.behind : 0);
    pager.stale = true;
  }
}

// Drops what the view holds of a thread from pages and live events, before
// it starts over from its newest page. Items that came beside a page stay.
function agentDropThread(view, thread) {
  const want = thread || null;
  const drop = new Set();
  for (const [id, item] of view.items) {
    if ((item.parent_item_id || null) === want && !view.carried.has(id)) drop.add(id);
  }
  if (!drop.size) return;
  for (const id of drop) {
    view.items.delete(id);
    view.ordinals.delete(id);
    view.itemSeq.delete(id);
  }
  view.order = view.order.filter((id) => !drop.has(id));
}

// A page `get-agent-snapshot` answered, into the model and its pager. The
// items go in by ordinal; a copy held from a later live event stays.
// `kind` is the page asked for: 'newest', 'older' or 'gap'.
function agentTakePage(view, thread, page, kind) {
  const rows = (page.items || []).filter((r) => r && r.item && r.item.item_id);
  const pager = agentPager(view, thread);
  const meets = agentPageMeets(view, rows, page);
  let keeps = null;
  if (kind === 'newest') {
    keeps = agentNewestKeeps(view, thread, rows, page, pager.stale ? pager.behind : null);
    // Too far behind to fetch what it missed: the thread starts over.
    if (pager.fetched && !keeps.meets && !keeps.gap) {
      agentDropThread(view, thread);
      pager.fetched = false;
    }
  }
  agentMergeRows(view, rows, true);
  // Turns and tasks the page needs and the view doesn't hold. Those it holds
  // came from the subscribe or live events, which are as new: an ended task
  // in a page also lacks the summary its event had. A turn a page adds is
  // older than the snapshot, so its usage is in the snapshot's total
  // (crow#1873).
  for (const t of page.turns || []) {
    if (!t || !t.turn_id || view.turns.has(t.turn_id)) continue;
    const turn = agentTurnFromRow(t);
    view.turns.set(t.turn_id, turn);
    view.usageCounted.set(t.turn_id, agentTurnTokens(turn));
  }
  const at = typeof page.snapshot_session_seq === 'number' ? page.snapshot_session_seq : 0;
  for (const t of page.tasks || []) {
    if (t && t.task_id && !view.tasks.has(t.task_id)) agentSetTask(view, t, at);
  }
  const next = agentPageCursor(page);
  if (kind === 'newest') {
    agentPagerTakeNewest(pager, page, keeps);
  } else if (kind === 'gap') {
    // Filled once a page meets what is held, or reaches where the pages
    // loaded end.
    const reached = pager.more && pager.before != null && next.before != null && next.before <= pager.before;
    pager.gap = meets || !next.more || reached ? null : next.before;
  } else {
    pager.more = next.more;
    pager.before = next.before;
  }
}

// Fetches one page of `thread` (null: the main one): its newest ('newest'),
// the one before the oldest loaded ('older'), or the next of a stretch a
// later snapshot found missing ('gap'). The answer renders with the scroll
// kept.
async function agentLoadPage(view, thread, kind) {
  if (!view || view.paging) return;
  const pager = agentPager(view, thread);
  if (pager.loading) return;
  const params = { session_id: view.sessionId, thread_id: thread || AGENT_MAIN_THREAD };
  if (kind === 'older') {
    if (!pager.more || pager.before == null) return;
    params.before_ordinal = pager.before;
    params.max_bytes = view.pageBytes;
  } else if (kind === 'gap') {
    if (pager.gap == null) return;
    params.before_ordinal = pager.gap;
  } else if (!pager.fetched && !agentThreadHolds(view, thread)) {
    // A thread the view holds nothing of opens small, like the session. One
    // it holds items of needs the full page: they may be out of date.
    params.max_bytes = AGENT_FIRST_PAGE_BYTES;
  }
  const generation = view.generation;
  const request = { thread: thread || AGENT_MAIN_THREAD };
  view.paging = request;
  pager.loading = kind;
  pager.error = null;
  scheduleAgentRender();
  let page = null;
  let failure = null;
  const askedAt = performance.now();
  try {
    page = await rpc('get-agent-snapshot', params);
  } catch (e) {
    failure = (e && e.message) || String(e || 'error');
  }
  // The view closed, or its model started over: the answer is for another.
  if (agentView !== view || view.generation !== generation || view.paging !== request) return;
  view.paging = null;
  pager.loading = false;
  if (kind === 'older') agentPageTook(view, failure ? null : performance.now() - askedAt);
  // What the log shows from beside a page, before this one may bring it.
  view.anchorBeside = new Set(view.carried);
  if (failure) pager.error = failure;
  else agentTakePage(view, thread, page || {}, kind);
  view.anchorTop = true;
  scheduleAgentRender();
}

// Called after every render and on every scroll: the shown thread's newest
// page if it has none (or what it holds may be stale), else the next page of
// a stretch a later snapshot found missing, else its next older one once
// the reader is within a screen of the top.
function agentMaybeLoadOlder(view) {
  if (!view || agentView !== view || !view.synced || view.paging) return;
  const log = document.getElementById('agent-log');
  if (!log) return;
  const thread = view.thread || null;
  // The main thread's first page is the subscribe's snapshot: until one
  // came (a stream that only replayed), nothing is known about older items.
  if (!thread && !view.pages.has(AGENT_MAIN_THREAD)) return;
  const pager = agentPager(view, thread);
  if (pager.loading || pager.error) return;
  if (thread && (!pager.fetched || pager.stale)) { agentLoadPage(view, thread, 'newest'); return; }
  // The stretch missed lies under the newest items, where the reader reads:
  // at once, wherever the scroll is.
  if (pager.gap != null) { agentLoadPage(view, thread, 'gap'); return; }
  if (!pager.more) return;
  if (log.scrollTop > log.clientHeight) return;
  agentLoadPage(view, thread, 'older');
}

// The stream is in sync, so the connection works: a page that failed is
// asked for again as if it had not been, after the render that follows.
function agentPagesOnSync(view) {
  for (const pager of view.pages.values()) pager.error = null;
}

// Retry after a failed page: the same page again.
function agentRetryPage(thread) {
  const view = agentView;
  if (!view) return;
  const pager = agentPager(view, thread);
  pager.error = null;
  const kind = thread && (!pager.fetched || pager.stale) ? 'newest' : pager.gap != null ? 'gap' : 'older';
  agentLoadPage(view, thread, kind);
}

// True while a thread none of whose items are loaded may still have some:
// its newest page hasn't answered yet, or failed (and shows Retry). The view
// waits instead of going back to the main thread. A loaded item that
// launches no subagent is no thread.
function agentThreadPending(view, thread) {
  if (view.items.has(thread)) return false;
  const pager = agentPager(view, thread);
  return !pager.fetched || pager.loading || !!pager.error;
}

// loading | error | start | null (nothing known: no row).
function agentHistoryState(view, thread) {
  const key = thread || AGENT_MAIN_THREAD;
  const pager = view.pages.get(key);
  if (!pager) return thread ? 'loading' : null;
  if (pager.error) return 'error';
  // A stretch missed further down loads under the newest items, not here.
  if ((pager.loading && pager.loading !== 'gap') || !pager.fetched || pager.more) return 'loading';
  return 'start';
}

// `rows` with the row that says where the top stands: first in the main
// thread, under the prompt in a subagent's.
function agentHistoryRows(view, rows) {
  const thread = view.thread || null;
  const state = agentHistoryState(view, thread);
  if (!state) return rows;
  const pager = view.pages.get(thread || AGENT_MAIN_THREAD);
  const row = { type: 'history', key: 'history', state, thread, error: (pager && pager.error) || null };
  if (!thread) {
    // An empty session needs no marker: its placeholder says so.
    if (state === 'start' && !rows.length) return rows;
    return [row].concat(rows);
  }
  if (state === 'start') return rows;
  if (!rows.length) return [row];
  return [rows[0], row].concat(rows.slice(1));
}

agentRowSigs.history = (row) => [row.state, row.thread || '', row.error || ''].join('|');

agentRowRenderers.history = (row) => {
  const node = el('div', 'agent-history ' + row.state);
  if (row.state === 'start') {
    node.appendChild(el('span', 'agent-history-label', 'Start of conversation'));
    return node;
  }
  if (row.state === 'error') {
    node.setAttribute('role', 'alert');
    node.appendChild(el('span', 'agent-history-label', 'Couldn’t load earlier messages: ' + row.error));
    const retry = el('button', 'agent-history-retry', 'Retry');
    retry.type = 'button';
    retry.addEventListener('click', () => agentRetryPage(row.thread));
    node.appendChild(retry);
    return node;
  }
  node.setAttribute('role', 'status');
  node.appendChild(el('span', 'agent-history-label', 'Loading earlier messages…'));
  return node;
};
