// The primary Manager's locked view (crow#1805, epic #1802).
//
// While deterministic dispatch is on (`deterministicDispatch.enabled`, `crow
// automation set --deterministic-dispatch`), new work goes through crowd's
// `start-work` and never through the primary Manager. Clicking the Manager
// pill (or opening #/sessions/<primary>) shows this read-only dispatch log
// instead of its terminal: one row per finished dispatch, newest first, from
// `list-dispatch-log`. The agent keeps running untouched; turning the flag off
// opens its terminal again with the conversation intact.
//
// Routed as a board, #/dispatch-log, so it reuses the board pane and polling.

// Whether opening `id` shows the locked view: it is the primary Manager and
// the flag is on (`uiConfig.deterministicDispatch`, loaded with the config).
function primaryManagerLocked(id) {
  return !!(typeof uiConfig !== 'undefined' && uiConfig.deterministicDispatch)
    && String(id || '').toLowerCase() === PRIMARY_MANAGER_ID;
}

const DISPATCH_ORIGIN_LABELS = {
  board: 'Board',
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
  head.appendChild(el('div', 'board-title', 'Manager (locked)'));
  const refresh = el('button', 'action-btn', 'Refresh');
  refresh.onclick = () => refreshBoard('dispatch-log');
  head.appendChild(refresh);
  root.appendChild(head);

  const data = boardData['dispatch-log'];
  const flag = (data && data.flag) || 'deterministicDispatch.enabled';
  const turnOff = (data && data.turn_off)
    || 'crow automation set --deterministic-dispatch false, or Settings → Experimental';
  const note = el('div', 'score-banner dispatch-lock-note',
    'Deterministic dispatch is on (' + flag + '), so the primary Manager is locked: new work goes through '
    + 'start-work, and nothing automated types into the Manager. Its agent keeps running. '
    + 'To open its terminal again, turn the flag off: ' + turnOff + '.');
  root.appendChild(note);

  if (!data) {
    root.appendChild(el('div', 'board-empty', 'Loading…'));
    return;
  }
  const entries = Array.isArray(data.entries) ? data.entries : [];
  if (!entries.length) {
    root.appendChild(el('div', 'board-empty', 'No dispatches yet.'));
    return;
  }
  const list = el('div', 'dispatch-log');
  for (const entry of entries) list.appendChild(dispatchEntryRow(entry));
  root.appendChild(list);
}
