'use strict';
// Crow web UI — Ticket Board: sort/filter/select/start. Extracted from boards.js (CROW-1242).

// #751: apply the active sort. Dates are ISO-8601, so a string compare orders
// them; title is case-insensitive; status uses the PIPELINE index (Backlog→Done)
// with updated-desc as a tiebreak.
function sortIssues(issues) {
  const arr = issues.slice();
  const s = (a, b) => a.localeCompare(b);
  switch (ticketSort) {
    case 'updated_asc': arr.sort((a, b) => s(a.updated_at || '', b.updated_at || '')); break;
    case 'created_desc': arr.sort((a, b) => s(b.created_at || '', a.created_at || '')); break;
    case 'created_asc': arr.sort((a, b) => s(a.created_at || '', b.created_at || '')); break;
    case 'title_asc': arr.sort((a, b) => s((a.title || '').toLowerCase(), (b.title || '').toLowerCase())); break;
    case 'status': arr.sort((a, b) =>
      (PIPELINE.indexOf(a.project_status) - PIPELINE.indexOf(b.project_status))
      || s(b.updated_at || '', a.updated_at || '')); break;
    case 'updated_desc':
    default: arr.sort((a, b) => s(b.updated_at || '', a.updated_at || '')); break;
  }
  return arr;
}

function renderTicketBoard(root) {
  const d = boardData.tickets;
  const allIssues = (d && d.issues) || [];
  // Compose the status pipeline filter (#660) with the #714 search up front so the
  // Select button, selection pruning, and the list all operate on the same visible
  // set — no hidden ticket can be started.
  // Distinct repos for the repo filter (#751). Reset a stale selection so a
  // repo that dropped out of the payload doesn't hide the whole board.
  const repos = [...new Set(allIssues.map((i) => i.repo))].sort();
  if (ticketRepoFilter !== 'All' && !repos.includes(ticketRepoFilter)) ticketRepoFilter = 'All';

  // Epics (CROW-1609) come from the repo-scoped board, not the status/search
  // view, so an epic's progress and PRs don't change as you filter tickets.
  // Which epics show follows the status tab, by each epic's own state
  // (CROW-1721): the section and the Epic select list the same ones. The epic
  // filter is checked against the repo's epics, not the tab's, so it keeps
  // narrowing across status tabs: a closed epic's leftover Backlog tickets, an
  // open epic's Done ones.
  const repoIssues = ticketRepoFilter === 'All'
    ? allIssues : allIssues.filter((i) => i.repo === ticketRepoFilter);
  const repoEpics = collectEpics(repoIssues);
  if (ticketEpicFilter !== 'All' && !repoEpics.some((e) => e.id === ticketEpicFilter)) ticketEpicFilter = 'All';
  const epics = epicsForTab(repoEpics, ticketFilter, ticketEpicFilter);

  let issues = repoIssues.slice();
  if (ticketFilter !== 'All') issues = issues.filter((i) => i.project_status === ticketFilter);
  if (ticketEpicFilter !== 'All') issues = issues.filter((i) => ticketEpicId(i) === ticketEpicFilter);
  const q = ticketSearch.trim().toLowerCase();
  if (q) issues = issues.filter((i) => ticketHaystack(i).includes(q));
  issues = sortIssues(issues);
  // Only tickets without a linked session are startable, so only those are
  // selectable. Prune any stale selections against the *visible* set (refresh,
  // status filter, or search may have removed/hidden/linked issues).
  const selectableUrls = new Set(issues.filter((i) => !i.linked_session_id).map((i) => i.url));
  for (const url of [...selectedIssueIDs]) if (!selectableUrls.has(url)) selectedIssueIDs.delete(url);

  const head = el('div', 'board-head');
  // Spinner nests *inside* the title, where native's `ProgressView()` sat:
  // `.board-title` carries `margin-right: auto`, so a sibling would be shoved
  // to the right edge with the buttons instead (CROW-771).
  const title = el('div', 'board-title', 'Ticket Board');
  if (ticketsRefreshing()) title.appendChild(el('span', 'action-spinner'));
  head.appendChild(title);
  if (d && d.done_last_24h) head.appendChild(el('span', 'done-chip', d.done_last_24h + ' done · 24h'));
  const refresh = el('button', 'action-btn', 'Refresh');
  refresh.disabled = ticketsRefreshing();
  refresh.onclick = () => refreshTickets();
  head.appendChild(refresh);
  const log = el('button', 'action-btn', 'Log');
  log.title = 'Every start from a ticket link, and what came of it';
  log.onclick = () => selectBoard('dispatch-log');
  head.appendChild(log);
  // Select / Cancel toggle (mirrors the native selectToggleButton). Hidden when
  // there is nothing selectable to start work on.
  if (selectableUrls.size) {
    const sel = el('button', 'action-btn' + (ticketSelectionMode ? ' nav-selecting' : ''),
      ticketSelectionMode ? 'Cancel' : 'Select');
    sel.onclick = () => {
      ticketSelectionMode = !ticketSelectionMode;
      if (!ticketSelectionMode) selectedIssueIDs.clear();
      renderBoard();
    };
    head.appendChild(sel);
  } else if (ticketSelectionMode) {
    ticketSelectionMode = false;
  }
  root.appendChild(head);

  // Batch action bar (mirrors the native batchActionBar): shown while selecting
  // with at least one ticket ticked.
  if (ticketSelectionMode && selectedIssueIDs.size) {
    const bar = el('div', 'bulk-bar');
    const n = selectedIssueIDs.size;
    bar.appendChild(el('span', 'bulk-count', n + ' ticket' + (n === 1 ? '' : 's') + ' selected'));
    bar.appendChild(el('div', 'bulk-spacer'));
    bar.appendChild(startActionsSplit(
      'Start Working (' + n + ')',
      (btn) => startSelected(btn, false),
      [
        { label: 'Start Working (' + n + ')', title: 'Worktree + implement/build prompt',
          onClick: (btn) => startSelected(btn, false) },
        { label: 'Start Exploring (' + n + ')', title: 'Same setup, read/explain-only prompt',
          onClick: (btn) => startSelected(btn, true) },
      ]));
    root.appendChild(bar);
  }

  const counts = (d && d.counts) || {};
  const bar = el('div', 'pipeline');
  for (const seg of PIPELINE) {
    const n = seg === 'All' ? (counts.All || 0) : (counts[seg] || 0);
    const cell = el('div', 'pipe-seg' + (ticketFilter === seg ? ' active' : ''));
    // Category icon + color from the shared maps, so each heading matches the sidebar
    // count for the same status (web reland of #732). 'All' stays label-only.
    if (seg !== 'All' && TICKET_STATUS_ICON[seg]) {
      const ic = icon(TICKET_STATUS_ICON[seg], 14);
      ic.style.color = TICKET_STATUS_COLOR[seg] || 'var(--text-muted)';
      cell.appendChild(ic);
    }
    cell.appendChild(el('span', 'pipe-label', seg));
    cell.appendChild(el('span', 'pipe-count', String(n)));
    cell.onclick = () => { ticketFilter = seg; renderBoard(); };
    bar.appendChild(cell);
  }
  root.appendChild(bar);

  // #751: repo filter + sort controls, composed with the status pipeline above
  // and the search below. Repo selector only appears when multiple repos exist.
  const controls = el('div', 'board-controls');
  if (repos.length > 1) {
    const repoWrap = el('label', 'board-control');
    repoWrap.appendChild(el('span', 'board-control-label', 'Repo'));
    repoWrap.appendChild(boardSelect('ticket-repo',
      [['All', 'All repos'], ...repos.map((r) => [r, r])],
      ticketRepoFilter, (v) => { ticketRepoFilter = v; }));
    controls.appendChild(repoWrap);
  }
  if (epics.length) {
    const epicWrap = el('label', 'board-control');
    epicWrap.appendChild(el('span', 'board-control-label', 'Epic'));
    epicWrap.appendChild(boardSelect('ticket-epic',
      [['All', 'All epics'], ...epics.map((e) => [e.id, epicRef(e) + ' · ' + (e.title || '')])],
      ticketEpicFilter, (v) => setTicketEpicFilter(v)));
    controls.appendChild(epicWrap);
  }
  const sortWrap = el('label', 'board-control');
  sortWrap.appendChild(el('span', 'board-control-label', 'Sort'));
  sortWrap.appendChild(boardSelect('ticket-sort', TICKET_SORT_OPTIONS, ticketSort, (v) => { ticketSort = v; }));
  controls.appendChild(sortWrap);
  root.appendChild(controls);

  // #714: search bar below the pipeline (both act as filters). Composed with the
  // status segment above; clearing restores the full status-filtered list.
  root.appendChild(boardFilterInput('ticket-filter', ticketSearch, 'Filter tickets…', (v) => { ticketSearch = v; }));

  if (epics.length) root.appendChild(epicsSection(epics));

  if (!issues.length) { root.appendChild(boardEmpty(q ? 'No matching tickets' : 'No tickets in this view')); return; }
  const list = el('div', 'card-list');
  for (const i of issues) list.appendChild(ticketCard(i));
  root.appendChild(list);
}

// #714: lowercased searchable text for a ticket — title, repo, #number, labels,
// author. Labels are {name,color} objects, so map to names (#751 fixes the old
// bug that spread the raw objects and searched "[object Object]").
function ticketHaystack(i) {
  return [i.title, i.repo, '#' + i.number, i.author || '', ...(i.labels || []).map((l) => l.name)]
    .join(' ').toLowerCase();
}

function ticketCard(i) {
  const selectable = !i.linked_session_id;
  const selecting = ticketSelectionMode && selectable;
  const isSel = selectedIssueIDs.has(i.url);
  const card = el('div', 'board-card status-accent'
    + (selecting ? ' selecting' : '') + (isSel ? ' selected' : ''));
  card.oncontextmenu = (e) => showCardMenu(e, [
    { label: 'Copy issue link', url: i.url },
    i.pr_url ? { label: 'Copy PR link', url: i.pr_url } : null,
  ]);
  const sc = TICKET_STATUS_COLOR[i.project_status] || 'var(--text-muted)';
  card.style.borderLeftColor = sc;
  // In selection mode a checkbox leads a selectable card and the whole card
  // toggles selection (mirrors the native TicketCard tap-to-select).
  if (selecting) {
    const cb = el('input', 'row-check');
    cb.type = 'checkbox';
    cb.checked = isSel;
    cb.onclick = (e) => { e.stopPropagation(); toggleIssueSelect(i.url); };
    card.appendChild(cb);
    // A link on the card opens and leaves the selection alone (CROW-1721).
    card.onclick = (e) => { if (!clickOnLink(e)) toggleIssueSelect(i.url); };
  }
  const meta = el('div', 'card-meta');
  meta.appendChild(el('span', 'repo-tag', i.repo));
  meta.appendChild(linkChip('Issue #' + i.number, i.url, 'ticket'));
  if (i.pr_number && i.pr_url) meta.appendChild(linkChip('PR #' + i.pr_number, i.pr_url, 'pr'));
  if (i.is_epic && i.sub_issues) {
    meta.appendChild(el('span', 'epic-badge',
      'Epic · ' + i.sub_issues.done + '/' + i.sub_issues.total));
  }
  const epicId = ticketEpicId(i);
  if (epicId) meta.appendChild(ticketEpicChip(i, epicId));
  const t = relTime(i.updated_at);
  if (t) meta.appendChild(el('span', 'card-time', t));
  card.appendChild(meta);
  card.appendChild(el('div', 'card-title', i.title));

  // #751: author + created date + comment count sub-line. All fields optional
  // (older payloads / providers omit them), so render only what's present.
  const ct = relTime(i.created_at);
  if (i.author || ct || (i.comments_count != null && i.comments_count > 0)) {
    const byline = el('div', 'card-byline');
    if (i.author) byline.appendChild(el('span', 'byline-author', i.author));
    if (ct) byline.appendChild(el('span', 'byline-created',
      ct === 'just now' ? 'opened just now' : 'opened ' + ct + ' ago'));
    if (i.comments_count != null && i.comments_count > 0) {
      const c = el('span', 'byline-comments');
      c.appendChild(icon('comment', 12));
      c.appendChild(el('span', null, String(i.comments_count)));
      c.title = i.comments_count + ' comment' + (i.comments_count === 1 ? '' : 's');
      byline.appendChild(c);
    }
    card.appendChild(byline);
  }

  // #751: description excerpt (line-clamped) with an expand toggle. The full
  // (server-capped) body is present; CSS clamps it until expanded.
  if (i.body) {
    const expanded = expandedIssueURLs.has(i.url);
    card.appendChild(el('div', 'card-desc' + (expanded ? ' expanded' : ''), i.body));
    if (i.body.length > 140) {
      const toggle = el('button', 'card-desc-toggle', expanded ? 'Show less' : 'Show more');
      toggle.onclick = (e) => {
        e.stopPropagation();
        if (expanded) expandedIssueURLs.delete(i.url); else expandedIssueURLs.add(i.url);
        renderBoard();
      };
      card.appendChild(toggle);
    }
  }

  if (i.labels && i.labels.length) card.appendChild(labelPills(i.labels));
  if (i.dispatch_error && !i.linked_session_id) card.appendChild(dispatchErrorNote(i.dispatch_error));
  const foot = el('div', 'card-foot');
  const statusPill = el('span', 'status-pill', i.project_status);
  statusPill.style.color = sc;
  statusPill.style.borderColor = sc;
  foot.appendChild(statusPill);
  // #751: inline PR state + CI checks (present only when a PR is linked).
  if (i.pr_state) foot.appendChild(prStateBadge(i.pr_state));
  if (i.checks && i.checks.state) foot.appendChild(checksBadge(i.checks));

  // #751: right-aligned action cluster — View Issue / View PR always, plus the
  // existing Go to Session / Start Working affordance.
  const actions = el('div', 'card-actions');
  actions.appendChild(openLinkButton('View Issue', i.url));
  if (i.pr_url) actions.appendChild(openLinkButton('View PR', i.pr_url));
  if (i.linked_session_id) {
    if (i.linked_session_is_explore) {
      actions.appendChild(el('span', 'explore-badge', 'Exploring'));
    }
    const go = el('button', 'action-btn', 'Go to Session');
    go.onclick = () => selectSession(i.linked_session_id);
    actions.appendChild(go);
  } else if (!selecting) {
    actions.appendChild(startActionsSplit(
      'Start Working',
      (btn) => spawnAction(btn, 'work-on-issue', { url: i.url }, 'Start Working'),
      [
        { label: 'Start Working', title: 'Worktree + implement/build prompt',
          onClick: (btn) => spawnAction(btn, 'work-on-issue', { url: i.url }, 'Start Working') },
        { label: 'Start Exploring', title: 'Same setup, read/explain-only prompt — no edits, no PR',
          onClick: (btn) => spawnAction(btn, 'work-on-issue', { url: i.url, explore: true }, 'Start Exploring') },
      ]));
  }
  foot.appendChild(actions);
  card.appendChild(foot);
  return card;
}

// crow#1806: a deterministic dispatch of this ticket failed after its Start
// Working click was answered. Says where setup stopped and, when crowd opened
// a fallback Manager to finish it, links that Manager. Start Working stays
// available below, so a retry is one click.
function dispatchErrorNote(d) {
  const note = el('div', 'card-dispatch-error');
  note.appendChild(el('span', 'card-dispatch-error-text',
    'Setup failed at ' + (d.step || '?') + ': ' + (d.message || '')));
  if (d.fallback_manager_id) {
    const go = el('button', 'action-btn', 'Go to ' + (d.fallback_manager_name || 'Manager'));
    go.type = 'button';
    go.title = 'Crow opened this Manager to finish the setup';
    go.onclick = (e) => { e.stopPropagation(); selectSession(d.fallback_manager_id); };
    note.appendChild(go);
  } else if (d.no_fallback_reason) {
    note.appendChild(el('span', 'card-dispatch-error-why', 'No session was created: ' + d.no_fallback_reason + '.'));
  }
  return note;
}

// #751: an anchor styled as an action button that opens a URL in a new tab
// (same safe-href handling as linkChip). Falls back to a disabled-looking span
// for non-http(s) urls.
//
// The link lets its click bubble, as linkChip does (CROW-1721): the desktop app
// opens `_blank` links from a click listener on `window`, and a stopped click
// opened nothing there. A selectable card skips link clicks itself
// (`clickOnLink`). Only the inert span stops its click, so it can't toggle one.
function openLinkButton(text, url) {
  const safe = /^https?:\/\//i.test(url || '');
  const a = document.createElement(safe ? 'a' : 'span');
  a.className = 'action-btn open-link-btn';
  if (safe) { a.href = url; a.target = '_blank'; a.rel = 'noopener'; }
  else a.onclick = (e) => e.stopPropagation();
  a.textContent = text;
  return a;
}

// #751: PR state badge — draft / open / merged / closed, colored to match.
function prStateBadge(state) {
  const map = {
    draft: ['Draft PR', 'var(--text-muted)'],
    open: ['PR Open', 'var(--blue)'],
    merged: ['PR Merged', 'var(--purple)'],
    closed: ['PR Closed', 'var(--red)'],
  };
  const [label, color] = map[state] || ['PR ' + state, 'var(--text-muted)'];
  const b = el('span', 'pr-state-badge', label);
  b.style.color = color;
  b.style.borderColor = color;
  return b;
}

// #751: CI checks rollup badge (pass/fail/pending), with failing check names in
// the tooltip. `checks` is { state, failed:[...] }.
function checksBadge(checks) {
  let label, color;
  switch (checks.state) {
    case 'SUCCESS': label = 'CI passing'; color = 'var(--green)'; break;
    case 'FAILURE':
    case 'ERROR': label = 'CI failing'; color = 'var(--red)'; break;
    case 'PENDING':
    case 'EXPECTED': label = 'CI pending'; color = 'var(--orange)'; break;
    default: label = 'CI ' + String(checks.state).toLowerCase(); color = 'var(--text-muted)';
  }
  const b = el('span', 'checks-badge', label);
  b.style.color = color;
  b.style.borderColor = color;
  const failed = checks.failed || [];
  if (failed.length) b.title = 'Failing: ' + failed.join(', ');
  return b;
}

function toggleIssueSelect(url) {
  if (selectedIssueIDs.has(url)) selectedIssueIDs.delete(url);
  else selectedIssueIDs.add(url);
  renderBoard();
}

// Batch "Start Working (N)" / "Start Exploring (N)": ONE batch-work-on-issues
// call with every selected ticket. Explore mode passes `explore: true` so the
// Manager runs `/crow-workspace --explore …` (CROW-1149). Then clear
// selection and exit selection mode.
async function startSelected(btn, explore) {
  const urls = ((boardData.tickets && boardData.tickets.issues) || [])
    .filter((i) => !i.linked_session_id && selectedIssueIDs.has(i.url))
    .map((i) => i.url);
  if (!urls.length) return;
  const { buttons } = startActionHost(btn);
  buttons.forEach((b) => { b.disabled = true; });
  btn.textContent = 'Starting…';
  const label = explore ? 'Start Exploring' : 'Start Working';
  let problem = '';
  try {
    const params = { urls };
    if (explore) params.explore = true;
    const res = await rpc('batch-work-on-issues', params);
    const rejected = (res && res.rejected) || [];
    if (rejected.length) problem = rejected.length + ' ticket(s) could not be started.';
  } catch (e) {
    problem = label + ' failed: ' + (e.message || e);
  }
  selectedIssueIDs.clear();
  ticketSelectionMode = false;
  refreshTickets();
  renderBoard();
  if (problem) alertModal(problem);
}

// ---------------------------------------------------------------------------
// Epics (CROW-1609)
// ---------------------------------------------------------------------------

// An epic's id on the board: its URL when the tracker gave one — a GitHub
// sub-issue's `parent_url` is the epic issue's own `url`, so a ticket and its
// epic's card meet on it — else provider + key. null for a ticket with no epic.
function ticketEpicId(i) {
  if (i.parent_url) return i.parent_url;
  if (i.parent_key) return (i.provider || '') + ':' + i.parent_key;
  return null;
}

// Group the board's tickets into epics: every parent some ticket names, plus
// every ticket that is an epic itself (`is_epic`: labelled `epic`, with
// sub-issues). `progress` is the tracker's count over all the epic's
// sub-issues when it gave one; otherwise it is counted from the tickets on this
// board, and `countedOnBoard` says so. `openPRs` are the open (or draft) PRs
// linked to its tickets on this board. `closed` is the epic's own state
// (CROW-1721): an epic ticket's `state`, else the `parent_state` its tickets
// carry; a tracker that gives neither (Jira, GitLab) leaves the epic open.
// Open epics sort first, then unfinished ones, then the ones with the most
// tickets here.
function collectEpics(issues) {
  const byId = new Map();
  const epicFor = (id) => {
    let e = byId.get(id);
    if (!e) {
      e = { id, key: null, title: null, url: null, repo: null, provider: null, state: null,
        closed: false, progress: null, countedOnBoard: false, issue: null, children: [], openPRs: [] };
      byId.set(id, e);
    }
    return e;
  };
  for (const i of issues) {
    const id = ticketEpicId(i);
    if (!id) continue;
    const e = epicFor(id);
    e.children.push(i);
    e.key = e.key || i.parent_key || null;
    e.title = e.title || i.parent_summary || null;
    e.url = e.url || i.parent_url || null;
    e.provider = e.provider || i.provider || null;
    e.state = e.state || i.parent_state || null;
    if (!e.repo && i.parent_key) {
      const hash = i.parent_key.lastIndexOf('#');
      e.repo = hash > 0 ? i.parent_key.slice(0, hash) : i.repo;
    }
    if (!e.progress && i.parent_progress) e.progress = i.parent_progress;
  }
  for (const i of issues) {
    if (!i.is_epic) continue;
    const e = epicFor(i.url);
    e.issue = i;
    e.title = i.title;
    e.url = i.url;
    e.repo = i.repo;
    e.provider = i.provider;
    e.state = i.state || null;
    e.key = e.key || (i.repo + '#' + i.number);
    if (i.sub_issues) e.progress = i.sub_issues;
  }
  const epics = [...byId.values()];
  for (const e of epics) {
    e.closed = String(e.state || '').toLowerCase() === 'closed';
    if (!e.progress) {
      e.countedOnBoard = true;
      e.progress = {
        done: e.children.filter((c) => c.project_status === 'Done' || c.state === 'closed').length,
        total: e.children.length,
      };
    }
    e.openPRs = e.children
      .filter((c) => c.pr_url && c.pr_state !== 'merged' && c.pr_state !== 'closed')
      .map((c) => ({ number: c.pr_number, url: c.pr_url, state: c.pr_state }));
  }
  const finished = (e) => (e.progress.total > 0 && e.progress.done >= e.progress.total ? 1 : 0);
  const closed = (e) => (e.closed ? 1 : 0);
  epics.sort((a, b) => (closed(a) - closed(b))
    || (finished(a) - finished(b))
    || (b.children.length - a.children.length)
    || (a.title || a.key || '').localeCompare(b.title || b.key || ''));
  return epics;
}

// The epics a status tab shows (CROW-1721): Done shows the closed ones, the
// working tabs (Backlog through In Review) the open ones, All both, open first.
// An open epic whose sub-tickets are all done is still open, so it stays on the
// working tabs. The epic the board is filtered to (`activeId`) shows on every
// tab, so the select can show it and its card can clear it.
function epicsForTab(epics, status, activeId) {
  if (status === 'All') return epics;
  const done = status === 'Done';
  return epics.filter((e) => e.closed === done || e.id === activeId);
}

// Short reference for an epic: `Epic #12` for a GitHub/GitLab `org/repo#12`
// key, the Jira key as-is (`PROJ-100`), `Epic` when there's neither.
function epicRef(e) {
  const key = e.key || '';
  const hash = key.lastIndexOf('#');
  if (hash >= 0) return 'Epic #' + key.slice(hash + 1);
  return key || 'Epic';
}

// Choosing an epic also clears the status segment: the board opens on Backlog,
// and an epic whose sub-tickets are all In Progress would otherwise filter to
// an empty board. The status pipeline still narrows the epic afterwards.
function setTicketEpicFilter(id) {
  ticketEpicFilter = id || 'All';
  if (ticketEpicFilter !== 'All') ticketFilter = 'All';
}

// The epic a ticket belongs to, on its card. Clicking it filters the board to
// that epic's sub-tickets (clicking again clears it).
function ticketEpicChip(i, epicId) {
  const name = i.parent_summary || i.parent_key || 'Epic';
  const chip = el('button', 'epic-chip' + (ticketEpicFilter === epicId ? ' active' : ''));
  chip.type = 'button';
  chip.appendChild(el('span', 'epic-chip-glyph', '◆'));
  chip.appendChild(el('span', 'epic-chip-name', name));
  chip.title = 'Epic: ' + (i.parent_key ? i.parent_key + ' — ' : '') + name
    + (ticketEpicFilter === epicId ? ' (click to show all tickets)' : ' (click to show only its tickets)');
  chip.onclick = (e) => {
    e.stopPropagation();
    setTicketEpicFilter(ticketEpicFilter === epicId ? 'All' : epicId);
    renderBoard();
  };
  return chip;
}

// The board's Epics section: a heading that folds it, then one card per epic.
function epicsSection(epics) {
  const section = el('div', 'epics-section' + (epicsCollapsed ? ' collapsed' : ''));
  const head = el('button', 'epics-head');
  head.type = 'button';
  head.setAttribute('aria-expanded', String(!epicsCollapsed));
  head.appendChild(el('span', 'epics-caret', epicsCollapsed ? '▸' : '▾'));
  head.appendChild(el('span', 'epics-title', 'Epics'));
  head.appendChild(el('span', 'epics-count', String(epics.length)));
  head.onclick = () => { epicsCollapsed = !epicsCollapsed; renderBoard(); };
  section.appendChild(head);
  if (epicsCollapsed) return section;
  const list = el('div', 'epic-list');
  for (const e of epics) list.appendChild(epicCard(e));
  section.appendChild(list);
  return section;
}

// A URL that may ride a typed prompt: http(s), no whitespace or control
// characters — the rule `work-on-issue` applies daemon-side.
function isSafeEpicURL(url) {
  return /^https?:\/\/[^\s\x00-\x1f\x7f]+$/i.test(url || '');
}

// The Manager name a Cascade uses, so the card can find one already running.
function cascadeManagerName(e) {
  return 'cascade ' + (e.key || e.url || '');
}

function epicCard(e) {
  const active = ticketEpicFilter === e.id;
  const card = el('div', 'board-card epic-card' + (active ? ' active' : ''));
  const meta = el('div', 'card-meta');
  if (e.repo) meta.appendChild(el('span', 'repo-tag', e.repo));
  if (e.url) meta.appendChild(linkChip(epicRef(e), e.url, 'ticket'));
  else meta.appendChild(el('span', 'epic-ref', epicRef(e)));
  if (e.closed) meta.appendChild(el('span', 'epic-closed-badge', 'Closed'));
  card.appendChild(meta);
  card.appendChild(el('div', 'card-title', e.title || e.key || 'Untitled epic'));

  const { done, total } = e.progress;
  const pct = total > 0 ? Math.round((done / total) * 100) : 0;
  const progress = el('div', 'epic-progress');
  const bar = el('div', 'epic-bar');
  bar.setAttribute('role', 'progressbar');
  bar.setAttribute('aria-valuemin', '0');
  bar.setAttribute('aria-valuemax', String(total));
  bar.setAttribute('aria-valuenow', String(done));
  const fill = el('div', 'epic-bar-fill');
  fill.style.width = pct + '%';
  bar.appendChild(fill);
  progress.appendChild(bar);
  const count = el('span', 'epic-count', done + '/' + total + ' done');
  if (e.countedOnBoard) count.title = 'Counted from the tickets on your board';
  else count.title = done + ' of ' + total + ' sub-issues done';
  progress.appendChild(count);
  card.appendChild(progress);

  const prs = el('div', 'epic-prs');
  const n = e.openPRs.length;
  prs.appendChild(el('span', 'epic-prs-label', n ? n + ' open PR' + (n === 1 ? '' : 's') : 'No open PRs'));
  for (const pr of e.openPRs) prs.appendChild(linkChip('PR #' + pr.number, pr.url, 'pr'));
  card.appendChild(prs);

  const foot = el('div', 'card-foot');
  const actions = el('div', 'card-actions');
  if (e.children.length) {
    const show = el('button', 'action-btn epic-filter-btn' + (active ? ' nav-selecting' : ''),
      active ? 'Show all tickets' : 'Show tickets (' + e.children.length + ')');
    show.type = 'button';
    show.onclick = () => { setTicketEpicFilter(active ? 'All' : e.id); renderBoard(); };
    actions.appendChild(show);
  }
  if (e.url) actions.appendChild(openLinkButton('View Epic', e.url));
  actions.appendChild(cascadeButton(e));
  foot.appendChild(actions);
  card.appendChild(foot);
  return card;
}

// Cascade (CROW-1609): start a new Manager that runs `/crow-cascade-epic <url>`.
// A cascade runs for days — wave after wave, waiting on merges — so it gets a
// Manager of its own rather than taking over the primary one. New opens on it,
// where you pick the agent and workspace and press Start. When a Manager by that
// name already exists, the button goes to it instead of starting a second one.
function cascadeButton(e) {
  const name = cascadeManagerName(e);
  const running = sessions.find((s) => s.kind === 'manager' && s.name === name);
  if (running) {
    const go = el('button', 'action-btn epic-cascade-btn', 'Go to Cascade');
    go.type = 'button';
    go.title = 'This epic’s cascade runs in the Manager “' + name + '”';
    go.onclick = () => selectSession(running.id);
    return go;
  }
  const btn = el('button', 'action-btn action-primary epic-cascade-btn', 'Cascade');
  btn.type = 'button';
  const { done, total } = e.progress;
  if (!isSafeEpicURL(e.url)) {
    btn.disabled = true;
    btn.title = 'This epic has no link to cascade from';
  } else if (e.closed) {
    btn.disabled = true;
    btn.title = 'This epic is closed';
  } else if (!e.countedOnBoard && total > 0 && done >= total) {
    btn.disabled = true;
    btn.title = 'Every sub-issue is done';
  } else {
    btn.title = 'Run /crow-cascade-epic on this epic in a new Manager';
  }
  btn.onclick = () => openNewBox({
    manager: true,
    text: '/crow-cascade-epic ' + e.url,
    name,
    hint: 'Cascade ' + epicRef(e) + ': a new Manager, “' + name + '”, that orders the sub-tickets into waves, starts a work session per ticket, and starts the next'
      + ' wave once the current wave’s PRs merge.',
    onStarted: () => {
      btn.disabled = true;
      btn.textContent = 'Started ✓';
    },
  });
  return btn;
}
