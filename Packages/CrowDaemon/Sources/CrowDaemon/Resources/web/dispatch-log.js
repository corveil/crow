// The dispatch log (crow#1805, crow#1988): what crowd did with each ticket
// link, one row per finished start, newest first, from `list-dispatch-log`.
//
// Every ticket link (New, the Ticket board, Scratch, MCP, the crow:auto and
// crow:explore labels) goes through crowd's `start-work`. A row says which
// session it made, or the step that failed and the Manager finishing it. New
// and the Ticket board link here.
//
// Routed as a board, #/dispatch-log, so it reuses the board pane and polling.

const DISPATCH_ORIGIN_LABELS = {
  board: 'New or board',
  'crow:auto': 'crow:auto',
  'crow:explore': 'crow:explore',
  scratch: 'Scratch',
  mcp: 'MCP',
};

// A session link inside the app: the hash route, so it opens in this tab.
function dispatchSessionLink(id, text) {
  const a = el('a', 'dispatch-session-link', text);
  a.href = '#/sessions/' + encodeURIComponent(id);
  a.onclick = (e) => { e.preventDefault(); selectSession(id); };
  return a;
}

// The ticket URL, as a link when it is http(s). Anything else (a Jira key)
// is plain text, so an injected `javascript:` URL never becomes a link.
function dispatchURLNode(url) {
  const text = String(url || '');
  if (/^https?:\/\//i.test(text)) {
    const a = el('a', 'dispatch-url', text);
    a.href = text;
    a.target = '_blank';
    a.rel = 'noopener noreferrer';
    return a;
  }
  return el('span', 'dispatch-url', text);
}

function dispatchEntryRow(entry) {
  const ok = entry.status === 'ok';
  const row = el('div', 'dispatch-entry ' + (ok ? 'ok' : 'error'));
  row.dataset.entryId = entry.id || '';

  const head = el('div', 'dispatch-entry-head');
  head.appendChild(el('span', 'dispatch-status', ok ? 'Started' : 'Failed'));
  head.appendChild(dispatchURLNode(entry.url));
  row.appendChild(head);

  const meta = el('div', 'dispatch-entry-meta');
  const when = el('span', 'dispatch-time', relTime(entry.at) || '');
  if (entry.at) when.title = entry.at;
  meta.appendChild(when);
  const origin = DISPATCH_ORIGIN_LABELS[entry.origin] || String(entry.origin || '');
  meta.appendChild(el('span', 'dispatch-origin', origin + (entry.explore ? ' · explore' : '')));
  row.appendChild(meta);

  const detail = el('div', 'dispatch-entry-detail');
  if (ok) {
    if (entry.session_id) {
      detail.appendChild(document.createTextNode('Session: '));
      detail.appendChild(dispatchSessionLink(entry.session_id, entry.session_name || entry.session_id));
    }
  } else {
    detail.appendChild(el('span', 'dispatch-step', 'Step: ' + (entry.step || '?')));
    if (entry.message) detail.appendChild(el('div', 'dispatch-message', entry.message));
    // crow#1806: the Manager the failure was handed to, or why there is none.
    if (entry.fallback_session_id) {
      const fb = el('div', 'dispatch-fallback');
      fb.appendChild(document.createTextNode('Fallback Manager: '));
      fb.appendChild(dispatchSessionLink(entry.fallback_session_id, entry.fallback_session_name || 'open'));
      detail.appendChild(fb);
    } else if (entry.no_fallback_reason) {
      detail.appendChild(el('div', 'dispatch-fallback', 'No fallback Manager: ' + entry.no_fallback_reason));
    }
  }
  // The repo had no clone here, so the dispatch made one first.
  if (entry.cloned_path) detail.appendChild(el('div', 'dispatch-message', 'Cloned the repo into ' + entry.cloned_path));
  row.appendChild(detail);
  return row;
}

function renderDispatchLogBoard(root) {
  const head = el('div', 'board-head');
  head.appendChild(el('div', 'board-title', 'Dispatch log'));
  const refresh = el('button', 'action-btn', 'Refresh');
  refresh.onclick = () => refreshBoard('dispatch-log');
  head.appendChild(refresh);
  root.appendChild(head);

  const data = boardData['dispatch-log'];
  if (!data) {
    root.appendChild(el('div', 'board-empty', 'Loading…'));
    return;
  }
  const entries = Array.isArray(data.entries) ? data.entries : [];
  if (!entries.length) {
    root.appendChild(el('div', 'board-empty', 'Nothing started from a ticket link yet.'));
    return;
  }
  const list = el('div', 'dispatch-log');
  for (const entry of entries) list.appendChild(dispatchEntryRow(entry));
  root.appendChild(list);
}
