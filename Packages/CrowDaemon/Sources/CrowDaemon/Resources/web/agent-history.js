'use strict';
// Crow web UI — older pages of an SDK session's threads (crow#1732).
//
// The subscribe's snapshot (agent-stream.js) holds the main thread's newest
// items only: 200 at most, under 1 MiB. A subagent's items never count
// against it, so a Manager that fanned out still opens at its first prompts.
// Everything older, and each subagent's thread, comes from
// `get-agent-snapshot {session_id, thread_id, before_ordinal?}`:
//
//   - The main thread pages back when it is scrolled to within a screen of
//     its top and its last page said `has_more_before`. The rows go in above
//     what is on screen without moving it (agent-view.js keeps the scroll).
//   - A subagent's thread (`thread_id` = its task call's item id) fetches its
//     newest page when it opens, then pages back the same way. A thread none
//     of whose items are loaded waits for that page before the view decides
//     the session doesn't have it.
//   - One page request at a time. A failed one shows a Retry row.
//   - The top of a timeline says where it stands: "Loading earlier
//     messages…" while older items remain, and "Start of conversation" once
//     a page says there are none. A subagent's thread starts with its
//     prompt, so only the main thread gets the start marker.
//   - A later snapshot (a reset, a reopened socket) keeps the pages loaded
//     when it joins them (agent-view.js `agentOnSnapshot`); a subagent's
//     thread then fetches its newest page again the next time it shows, for
//     what changed while the stream was down.
//
// Each thread's pager, in `view.pages`, keyed 'main' or by the task call's
// item id: { fetched, more, before, loading, error, stale }.

const AGENT_MAIN_THREAD = 'main';

AGENT_LAYOUT_ROWS.add('history');

function agentPager(view, thread) {
  const key = thread || AGENT_MAIN_THREAD;
  let pager = view.pages.get(key);
  if (!pager) {
    // Until a page answers, older items may exist.
    pager = { fetched: false, more: true, before: null, loading: false, error: null, stale: false };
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

// A thread's newest page came: it starts the pager, or, when it joins the
// pages already loaded, leaves the cursor where they reached.
function agentPagerTakeNewest(pager, page, joins) {
  const next = agentPageCursor(page);
  if (pager.fetched && joins) {
    if (!pager.more || !next.more) {
      pager.more = false;
      pager.before = null;
    } else if (pager.before == null || next.before < pager.before) {
      pager.before = next.before;
    }
  } else {
    pager.more = next.more;
    pager.before = next.before;
  }
  pager.fetched = true;
  pager.stale = false;
}

// The subscribe's snapshot is the main thread's newest page (agent-view.js
// `agentOnSnapshot`, after it merged the rows). A subagent's thread loaded
// before it may have changed while the stream was down: it fetches its
// newest page again when it next shows.
function agentPagesOnSnapshot(view, snap, joins) {
  agentPagerTakeNewest(agentPager(view, AGENT_MAIN_THREAD), snap, joins);
  for (const [key, pager] of view.pages) if (key !== AGENT_MAIN_THREAD && pager.fetched) pager.stale = true;
}

// A page `get-agent-snapshot` answered, into the model and its pager. The
// items go in by ordinal; a copy held from a later live event stays.
function agentTakePage(view, thread, page, newest) {
  const rows = (page.items || []).filter((r) => r && r.item && r.item.item_id);
  const joins = !page.has_more_before || rows.some((r) => view.items.has(r.item.item_id));
  agentMergeRows(view, rows, true);
  // Turns and tasks the page needs and the view doesn't hold. Those it holds
  // came from the subscribe or live events, which are as new: an ended task
  // in a page also lacks the summary its event had.
  for (const t of page.turns || []) {
    if (t && t.turn_id && !view.turns.has(t.turn_id)) view.turns.set(t.turn_id, agentTurnFromRow(t));
  }
  const at = typeof page.snapshot_session_seq === 'number' ? page.snapshot_session_seq : 0;
  for (const t of page.tasks || []) {
    if (t && t.task_id && !view.tasks.has(t.task_id)) agentSetTask(view, t, at);
  }
  const pager = agentPager(view, thread);
  if (newest) {
    agentPagerTakeNewest(pager, page, joins);
  } else {
    const next = agentPageCursor(page);
    pager.more = next.more;
    pager.before = next.before;
  }
}

// Fetches one page of `thread` (null: the main one): its newest, or the one
// before the oldest loaded. The answer renders with the scroll kept.
async function agentLoadPage(view, thread, newest) {
  if (!view || view.paging) return;
  const pager = agentPager(view, thread);
  if (pager.loading) return;
  const params = { session_id: view.sessionId, thread_id: thread || AGENT_MAIN_THREAD };
  if (!newest) {
    if (!pager.more || pager.before == null) return;
    params.before_ordinal = pager.before;
  }
  const generation = view.generation;
  const request = { thread: thread || AGENT_MAIN_THREAD };
  view.paging = request;
  pager.loading = true;
  pager.error = null;
  scheduleAgentRender();
  let page = null;
  let failure = null;
  try {
    page = await rpc('get-agent-snapshot', params);
  } catch (e) {
    failure = (e && e.message) || String(e || 'error');
  }
  // The view closed, or its model started over: the answer is for another.
  if (agentView !== view || view.generation !== generation || view.paging !== request) return;
  view.paging = null;
  pager.loading = false;
  if (failure) pager.error = failure;
  else agentTakePage(view, thread, page || {}, newest);
  view.anchorTop = true;
  scheduleAgentRender();
}

// Called after every render and on every scroll: the shown thread's newest
// page if it has none (or what it holds may be stale), else its next older
// one once the reader is within a screen of the top.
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
  if (thread && (!pager.fetched || pager.stale)) { agentLoadPage(view, thread, true); return; }
  if (!pager.more) return;
  if (log.scrollTop > log.clientHeight) return;
  agentLoadPage(view, thread, false);
}

// Retry after a failed page: the same page again.
function agentRetryPage(thread) {
  const view = agentView;
  if (!view) return;
  const pager = agentPager(view, thread);
  pager.error = null;
  agentLoadPage(view, thread, !!thread && (!pager.fetched || pager.stale));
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
  if (pager.loading || !pager.fetched || pager.more) return 'loading';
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
