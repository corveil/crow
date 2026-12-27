'use strict';
// Crow web UI — Sessions nested under the session that started them
// (crow#1984), Managers included (crow#2032).
//
// `list-sessions` gives each row the session that started it
// (`parent_session_id`) and, once that one is deleted, the nearest session
// above it that still exists (`family_parent_id`). A session with an open one
// above it draws indented under that one's row, and nowhere else: a family sits
// in one place, under Needs you while any of it needs you, else in its first
// session's section, or at the top when that is an extra Manager. A line under
// the parent counts the sessions and folds them; this browser remembers the
// folded ones, and a folded line shows its most urgent session's pill. The
// session you have open stays visible under it.
//
// Families are worked out from the rows on every render. A session with nothing
// left above it is its own row again.

const NESTED_COLLAPSED_KEY = 'crow.sidebar.childrenCollapsed';
// The folded parents, by session id.
const nestedCollapsed = (() => {
  try {
    // What the sidebar's groups and Settled section kept (removed in crow#1984).
    localStorage.removeItem('crow.sidebar.groupsCollapsed');
    localStorage.removeItem('crow.sidebar.settledExpanded');
    const raw = JSON.parse(localStorage.getItem(NESTED_COLLAPSED_KEY) || '[]');
    return new Set(Array.isArray(raw) ? raw.filter((id) => typeof id === 'string') : []);
  } catch (_) { return new Set(); }
})();

function saveNestedCollapsed() {
  try {
    if (nestedCollapsed.size) localStorage.setItem(NESTED_COLLAPSED_KEY, JSON.stringify([...nestedCollapsed]));
    else localStorage.removeItem(NESTED_COLLAPSED_KEY);
  } catch (_) { /* private mode: it holds for this page */ }
}

function setNestedCollapsed(parentId, collapsed) {
  if (collapsed) nestedCollapsed.add(parentId); else nestedCollapsed.delete(parentId);
  saveNestedCollapsed();
  renderSidebar();
}

// Forget the folds of parents that are gone.
function pruneNestedCollapsed(list) {
  const ids = new Set(list.map((s) => s.id));
  let pruned = false;
  for (const id of [...nestedCollapsed]) if (!ids.has(id)) { nestedCollapsed.delete(id); pruned = true; }
  if (pruned) saveNestedCollapsed();
}

// Sessions nest only among their own kind of row, so none is hidden with a
// parent that is finished or set aside: open sessions under an open parent,
// snoozed ones under a snoozed parent, finished ones under a finished parent. A
// review that failed is finished and still needs you, so it nests as an open
// one.
function nestingShelf(s) {
  switch (sessionSection(s)) {
    case LATER_TITLE: return 'later';
    case DONE_TITLE: return 'done';
    default: return 'open';
  }
}

// The next session up from `s`.
function nestingParentId(s) {
  return s.family_parent_id || s.parent_session_id || null;
}

// `list` without a session this page just deleted. Those below it go on from
// the next one up, as crowd keeps them (`SessionLineage.remove`), so a family
// doesn't come apart until the next poll.
function withoutSession(list, id) {
  const gone = list.find((s) => s.id === id);
  const next = gone ? nestingParentId(gone) : null;
  return list.filter((s) => s.id !== id)
    .map((s) => (nestingParentId(s) === id ? Object.assign({}, s, { family_parent_id: next }) : s));
}

// The session each nested session draws under, by id: the topmost one above
// it on its shelf, so a child's own children sit in the same family. A Manager
// nests like any other session (crow#2032): one a session started to run part
// of its work belongs with that work. The primary Manager is no one's parent
// here: most work starts there, and it has no row. So a Manager it started, or
// that you opened, has nothing above it, stays at the top and keeps the order
// it was dragged into. Parents that loop nest nothing. `folded` holds the ids
// drawn as another row of the same PR (collapsePRDuplicates): none is a root,
// and its children go to the next session up.
function nestedRoots(list, folded = new Set()) {
  const byId = new Map(list.map((s) => [s.id, s]));
  const roots = new Map();
  for (const s of byId.values()) {
    const shelf = nestingShelf(s);
    const seen = new Set([s.id]);
    let root = null;
    let p = byId.get(nestingParentId(s));
    while (p && !isPrimaryManager(p)) {
      if (seen.has(p.id)) { root = null; break; }
      seen.add(p.id);
      if (nestingShelf(p) === shelf && !folded.has(p.id)) root = p;
      p = byId.get(nestingParentId(p));
    }
    if (root) roots.set(s.id, root.id);
  }
  return roots;
}

// The sessions that draw under each parent, by its id, in the order they draw:
// the ones that need you first, then newest `inbox_at` first.
function nestedByRoot(list, roots) {
  const out = new Map();
  const seen = new Set();
  for (const s of list) {
    const root = roots.get(s.id);
    if (!root || seen.has(s.id)) continue;
    seen.add(s.id);
    if (!out.has(root)) out.set(root, []);
    out.get(root).push(s);
  }
  for (const [id, rows] of out) {
    const sorted = byInboxNewest(rows);
    out.set(id, sorted.filter(needsYou).concat(sorted.filter((s) => !needsYou(s))));
  }
  return out;
}

// ---- A folded line's pill -------------------------------------------------

// The order sdkStatusPill decides in: a request (an approval or a plan, then
// a question), Working, then the red states, then a parent waiting on its
// children (crow#1830), then an unseen completion. A child that needs you
// outranks its parent's Waiting on N, so a folded parent says so.
const GROUP_PILL_RANK = {
  plan: 0, approval: 0, question: 1, working: 2, exited: 3, usage_limit: 4, failed: 5, review_failed: 5,
  waiting_children: 6, completed: 7,
};
// A folded section's order: the red states come ahead of Working, so a
// section with one session failed and another working says Failed.
const SECTION_PILL_RANK = Object.assign({}, GROUP_PILL_RANK, { working: 5.5 });

// The pill for a row's `attention`, or null. An exited agent's is stale.
function attentionPill(s) {
  const attention = attentionOf(s);
  if (!attention || agentExited(s)) return null;
  if (attention === 'question') {
    return { kind: 'question', label: 'Needs you', color: 'var(--orange)', pulse: true, title: 'Needs you: the agent asked you a question' };
  }
  return { kind: 'approval', label: 'Needs you', color: 'var(--orange)', pulse: true,
    title: 'Waiting for you to approve a tool' };
}

// A member's state as sdkStatusPill names it, for a terminal row too. One that
// is over says only that its review failed: a request it left behind is stale.
// What its PR needs you for comes after what its agent does.
function groupMemberPill(s) {
  if (!s) return null;
  if (isTerminal(s)) {
    return s.review_failure && needsYou(s)
      ? { kind: 'review_failed', label: 'Review failed', color: 'var(--red)',
        title: s.review_failure + '.\nNo verdict was posted. Start the review again.' }
      : null;
  }
  const pill = s.agent_runtime === 'sdk' ? sdkStatusPill(s) : terminalMemberPill(s);
  if (pill && ['plan', 'approval', 'question', 'exited', 'failed'].includes(pill.kind)) return pill;
  const need = sessionNeeds(s)[0];
  if (need) return { kind: 'question', label: 'Needs you', color: 'var(--orange)', pulse: true, title: need.message };
  return pill;
}

function terminalMemberPill(s) {
  if (agentExited(s)) return { kind: 'exited', label: 'Agent exited', color: 'var(--red)', title: 'The agent is not running' };
  if (attentionOf(s)) return attentionPill(s);
  if (hasNeed(s, 'run_failed')) return { kind: 'failed', label: 'Failed', color: 'var(--red)', title: 'The last turn failed' };
  if (s.usage_limit) return { kind: 'usage_limit', label: usageLimitLabel(s.usage_limit), color: 'var(--red)' };
  if (readsWorking(s, Date.now())) return { kind: 'working', label: 'Working', color: 'var(--green)', pulse: true, title: 'Working' };
  return null;
}

// The most urgent member's pill, or null when none has one. Ties go to the
// first in the section's order. The heading draws no Working timer.
function groupPill(rows, ranks = GROUP_PILL_RANK) {
  let best = null;
  let bestRank = Infinity;
  for (const s of rows) {
    const pill = groupMemberPill(s);
    if (!pill) continue;
    const rank = pill.kind in ranks ? ranks[pill.kind] : 99;
    if (rank < bestRank) { best = pill; bestRank = rank; }
  }
  return best && Object.assign({}, best, { since: null });
}

// ---- Headings -------------------------------------------------------------

// What a folded heading's pill draws, for its node's signature. Not its
// tooltip, which is `doing_now` for a working SDK session: patchHeading sets
// that on the kept node, as patchSessionRow does a row's (crow#1858).
function pillSignature(pill) {
  return pill ? [pill.kind, pill.label, pill.color, !!pill.pulse] : null;
}

function patchHeading(head, pill) {
  const node = head.querySelector('.sdk-pill');
  const title = (pill && pill.title) || '';
  if (node && node.title !== title) node.title = title;
}

// A heading whose shape is unchanged is updated in place (domMorph), so its
// toggle keeps its focus and a press on it when a count or a pill changes.
// Its handlers stay the ones it was built with: they read the folded state
// when clicked. Select-all closes over its ids, so those are in the shape.
function headingShape(selection) {
  return selection ? 'select' + JSON.stringify(selection) : 'open';
}

// The line under a parent's row: how many sessions it started, and the toggle
// that folds them.
function nestedHeadingSignature(rows, collapsed, pill, selection) {
  return JSON.stringify([rows.length, collapsed, pillSignature(pill), selection]);
}

function nestedHeading(parent, rows, collapsed, pill) {
  const head = el('div', 'nested-heading' + (collapsed ? ' collapsed' : ''));
  head.dataset.parentId = parent.id;
  const toggle = el('button', 'nested-toggle');
  toggle.type = 'button';
  toggle.setAttribute('aria-expanded', String(!collapsed));
  toggle.title = (collapsed ? 'Show' : 'Hide') + ' the sessions this one started';
  toggle.appendChild(el('span', 'shelf-chevron', collapsed ? '▸' : '▾'));
  toggle.appendChild(el('span', 'nested-count', rows.length + (rows.length === 1 ? ' child session' : ' child sessions')));
  if (collapsed && pill) toggle.appendChild(sdkPillNode(pill));
  toggle.onclick = (e) => {
    e.stopPropagation();
    setNestedCollapsed(parent.id, !nestedCollapsed.has(parent.id));
  };
  head.appendChild(toggle);
  if (selectionMode) head.appendChild(selectAllButton(rows.map((s) => s.id)));
  return head;
}
