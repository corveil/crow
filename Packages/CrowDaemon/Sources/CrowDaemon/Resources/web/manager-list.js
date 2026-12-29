'use strict';
// Crow web UI — The Manager as a list of what is open (trial flag
// `manager.openList`; its first version was the locked Manager's view,
// crow#1805).
//
// While the flag is on, the sidebar's Manager pill opens this page, #/manager,
// instead of the primary Manager's conversation: the starts that failed, each
// with the session crowd opened to finish it (ADR 0041), then every open
// session under the sidebar's own headings. It only reads. Nothing is locked:
// **Open conversation** and #/sessions/<primary> open the conversation.
//
// Drawn from the rows the sidebar has and `list-dispatch-log`.

const MANAGER_LIST_FLAG_KEY = 'manager.openList';
let managerListOn = false;

// `list-sessions` sends each trial flag's state (sidebar.js).
function managerListOnFlags(flags) {
  managerListOn = !!(flags && flags[MANAGER_LIST_FLAG_KEY] === true);
}

// What the Manager pill opens. The flag is read at the click: the pill's node
// outlives a change of the flag.
function openPrimaryManager(id) {
  if (managerListOn) selectBoard('manager'); else selectSession(id);
}

// How long a failed start that no session took on stays listed. Nothing else
// ends it, and the dispatch log keeps it.
const FAILED_START_SHOWN_MS = 7 * 24 * 3600 * 1000;

// The failed starts still to be dealt with, newest first. Only a link's newest
// start counts, so one that worked later clears it. A failure crowd handed to a
// fallback Manager is open as long as that Manager is. `resolve_names` means
// the ticket already has a session or worktree: with a session here, nothing
// failed.
function openFailedStarts(entries, list, now) {
  const seen = new Set();
  const open = list.filter((s) => !isTerminal(s));
  return (entries || []).filter((e) => {
    const key = JSON.stringify([e.url, !!e.explore]);
    if (seen.has(key)) return false;
    seen.add(key);
    if (e.status === 'ok') return false;
    if (e.fallback_session_id) {
      return open.some((s) => s.id.toLowerCase() === String(e.fallback_session_id).toLowerCase());
    }
    if (e.step === 'resolve_names' && open.some((s) => s.ticket_url && s.ticket_url === e.url)) return false;
    return !(now - Date.parse(e.at) > FAILED_START_SHOWN_MS);
  });
}

// Every open session by the sidebar's heading for it: Needs you, Working (the
// running ones first), Later. The primary Manager is listed only while it needs
// you, as in the sidebar.
function openSessionSections(list, now) {
  const unique = [...new Map(list.map((s) => [s.id, s])).values()]
    .filter((s) => !isPrimaryManager(s) || needsYou(s));
  return [NEEDS_TITLE, WORKING_TITLE, LATER_TITLE].map((title) => {
    const rows = byInboxNewest(unique.filter((s) => sessionSection(s) === title));
    return { title, rows: title !== WORKING_TITLE ? rows
      : rows.filter((s) => isRunning(s, now)).concat(rows.filter((s) => !isRunning(s, now))) };
  }).filter((g) => g.rows.length);
}

function managerListRow(s) {
  const row = el('div', 'manager-list-row');
  row.dataset.sessionId = s.id;
  const head = el('div', 'manager-list-row-head');
  head.appendChild(dispatchSessionLink(s.id, s.name));
  head.appendChild(sessionStateBadge(s));
  const pr = (s.links || []).find((l) => l.type === 'pr') || liveFor(s.id).pr_link;
  if (pr) head.appendChild(linkChip(pr.label || 'PR', pr.url, 'pr'));
  if (s.ticket_badge) head.appendChild(linkChip(s.ticket_badge, s.ticket_url, 'ticket'));
  row.appendChild(head);
  const about = [s.repo, s.ticket_title].filter(Boolean).join(' · ');
  if (about) row.appendChild(el('div', 'manager-list-about', about));
  for (const need of sessionNeeds(s)) {
    if (need.message) row.appendChild(el('div', 'manager-list-need', need.message));
  }
  return row;
}

function managerListSection(root, title, rows) {
  const head = el('div', 'group-head');
  head.appendChild(el('span', 'group-title', title));
  head.appendChild(el('span', 'group-count', String(rows.length)));
  root.appendChild(head);
  const list = el('div', 'manager-list');
  for (const row of rows) list.appendChild(row);
  root.appendChild(list);
}

function buildManagerList(root) {
  const head = el('div', 'board-head');
  head.appendChild(el('div', 'board-title', 'Manager'));
  const log = el('button', 'action-btn', 'Log');
  log.title = 'Every start from a ticket link, and what came of it';
  log.onclick = () => selectBoard('dispatch-log');
  head.appendChild(log);
  const primary = sessions.find(isPrimaryManager);
  if (primary) {
    const id = primary.id;
    const open = el('button', 'action-btn', 'Open conversation');
    open.onclick = () => selectSession(id);
    head.appendChild(open);
  }
  root.appendChild(head);

  const data = boardData.manager;
  if (!sessionsLoaded && !sessions.length) {
    root.appendChild(el('div', 'board-empty', 'Loading…'));
    return;
  }
  const now = Date.now();
  const failed = openFailedStarts(data && data.entries, sessions, now);
  if (failed.length) managerListSection(root, 'Failed starts', failed.map(dispatchEntryRow));
  const sections = openSessionSections(sessions, now);
  for (const { title, rows } of sections) managerListSection(root, title, rows.map(managerListRow));
  if (!failed.length && !sections.length) root.appendChild(el('div', 'board-empty', 'Nothing is open.'));
}

// Redrawn on every poll, so it leaves the page alone when nothing it shows
// changed, and keeps the scroll position when something did.
function renderManagerList(root) {
  const fresh = el('div');
  buildManagerList(fresh);
  if (root.innerHTML === fresh.innerHTML) return;
  const top = root.scrollTop;
  root.replaceChildren(...fresh.childNodes);
  root.scrollTop = top;
}

// The sessions or their live state may have moved (sidebar.js).
function managerListOnSessions() {
  if (selectedBoard === 'manager') renderBoard();
}
