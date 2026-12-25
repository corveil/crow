'use strict';
// Crow web UI — Tickets card, Scratch/Reviews nav pills, status bar, icon column,
// New Manager, notification panel. Extracted from sidebar.js (CROW-1238).

function scratchPill() {
  const pill = navPill('Scratch', selectedBoard === 'scratch', () => selectBoard('scratch'));
  const count = scratchOpenCount();
  if (count) {
    const badge = el('span', 'pill-badge', String(count));
    badge.title = count + ' open item' + (count === 1 ? '' : 's');
    pill.appendChild(badge);
  }
  return pill;
}

function scratchOpenCount() {
  const todos = (boardData.scratch && boardData.scratch.todos) || [];
  return todos.filter((t) => t.state !== 'done' && t.state !== 'dropped').length;
}

// Tickets summary card: title + refresh + 5 status mini-counts. Click opens the
// Ticket Board (TicketBoardSidebarRow).
function ticketsCard() {
  const card = el('div', 'tickets-card' + (selectedBoard === 'tickets' ? ' selected' : ''));
  card.onclick = () => selectBoard('tickets');
  const head = el('div', 'tickets-head');
  head.appendChild(el('span', 'tickets-title', 'Tickets'));
  const busy = ticketsRefreshing();
  // While refreshing, swap the ↻ glyph for the shared `.action-spinner` ring so
  // the spinner turns inside a stationary button, not the button itself (CROW-797).
  const refresh = el('button', 'tickets-refresh' + (busy ? ' spinning' : ''), busy ? '' : '↻');
  if (busy) refresh.appendChild(el('span', 'action-spinner'));
  refresh.title = busy ? 'Refreshing tickets…' : 'Refresh tickets';
  refresh.disabled = busy;
  refresh.onclick = (e) => { e.stopPropagation(); refreshTickets(); };
  head.appendChild(refresh);
  card.appendChild(head);

  const counts = (boardData.tickets && boardData.tickets.counts) || {};
  const done = (boardData.tickets && boardData.tickets.done_last_24h) || 0;
  // [label, count, statusKey] — color + icon derive from the shared TICKET_STATUS_*
  // maps keyed by statusKey, so the sidebar counts can't drift from the pipeline
  // headings (web reland of #732). Done shows the last-24h count under its own label.
  const mini = [
    ['Backlog', counts.Backlog || 0, 'Backlog'],
    ['Ready', counts.Ready || 0, 'Ready'],
    ['In Progress', counts['In Progress'] || 0, 'In Progress'],
    ['In Review', counts['In Review'] || 0, 'In Review'],
    ['Done · 24h', done, 'Done'],
  ];
  const row = el('div', 'tickets-counts');
  for (const [label, n, statusKey] of mini) {
    const cell = el('span', 'tk-count');
    cell.title = label;
    cell.style.color = TICKET_STATUS_COLOR[statusKey] || 'var(--text-muted)';
    cell.appendChild(icon(TICKET_STATUS_ICON[statusKey], 12));
    cell.appendChild(el('span', 'tk-n', String(n)));
    row.appendChild(cell);
  }
  card.appendChild(row);
  return card;
}

// Whether this is a signed-in *remote* web session: a web password is set and
// we're reached via a non-loopback host — i.e. through the https proxy, which
// required a login. Localhost is always trusted without a session, so no logout
// affordance is shown there (CROW-593).
function signedInOverWeb() {
  return uiConfig.webPasswordSet && !onLoopbackHost();
}

function onLoopbackHost() {
  const h = (location.hostname || '').toLowerCase();
  return h === 'localhost' || h === '::1' || h === '' || h.startsWith('127.');
}

// Whether crowd has definitively shut this remote page out, and why. Probes
// /auth/check, which the auth middleware answers 204 when authorized, 401 when the
// session cookie is invalid, and 403 when no web password is set (remote access is
// off). Returns 'expired', 'off' or null. Null means keep reconnecting: a thrown
// fetch is crowd being down, not an auth failure (CROW-593), and a 403 without
// crowd's own `remote_access_off` body is the proxy's. Loopback is always
// authorized, so it never probes. It doesn't ask uiConfig.webPasswordSet: that
// turns false in an open tab when the password is removed, the case 'off' is for.
async function webAccessLost() {
  if (onLoopbackHost()) return null;
  try {
    const res = await fetch('/auth/check', { cache: 'no-store', headers: { Accept: 'application/json' } });
    if (res.status === 401) return 'expired';
    if (res.status !== 403) return null;
    return (await res.json()).error === 'remote_access_off' ? 'off' : null;
  } catch (_) {
    return null;
  }
}

// Disconnected cover (CROW-1460). While /rpc is down the page's content is
// stale and nobody may be watching it — a laptop left open, a shared browser
// whose gateway dropped — so after a short grace an opaque card covers the
// whole app. The grace keeps a brief blip from flashing the screen (the #687
// lesson). Boot counts too: until the first connect lands, wsConnected is false,
// so a CROW-613 cache paint stays readable for at most the grace period.
const DISCONNECT_COVER_GRACE_MS = 3000;
let disconnectCoverTimer = null;
let disconnectCoverShown = false;
function syncDisconnectCover() {
  if (wsConnected || sessionDead) {
    // Connected, or the #679 expired scrim owns the screen instead.
    if (disconnectCoverTimer) { clearTimeout(disconnectCoverTimer); disconnectCoverTimer = null; }
    disconnectCoverShown = false;
  } else if (!disconnectCoverShown && !disconnectCoverTimer) {
    disconnectCoverTimer = setTimeout(() => {
      disconnectCoverTimer = null;
      if (wsConnected || sessionDead) return;
      disconnectCoverShown = true;
      renderStatusBar(); // re-runs this sync, and drops the logout button
    }, DISCONNECT_COVER_GRACE_MS);
  }
  const cover = document.getElementById('conn-cover');
  if (cover) {
    const appearing = cover.hidden && disconnectCoverShown;
    const leaving = !cover.hidden && !disconnectCoverShown;
    cover.hidden = !disconnectCoverShown;
    if ((appearing || leaving) && window.crowDiag) window.crowDiag.coverChanged(appearing);
    // CROW-1471/1517: each appearance restarts the pulsing particle ball. It
    // never forms the crow: a finished crow reads as "all fine".
    if (appearing && window.crowBrand) window.crowBrand.pulse(document.getElementById('conn-cover-brand'));
  }
  const covered = disconnectCoverShown || sessionDead;
  // inert: no focus, typing or clicks reach the hidden content (a focused
  // composer or xterm textarea would otherwise still take keystrokes).
  const app = document.getElementById('app');
  if (app) app.inert = covered;
  // Lifts #statusbar above the cover so the connection state stays readable.
  if (document.body) document.body.classList.toggle('app-covered', covered);
}

let authProbeInFlight = false;
// On a /rpc disconnect, check once whether the session cookie is still valid; if it's
// gone, mark the session dead so the status bar shows "Log in" and reconnects stop.
// The same when remote access was turned off, with a message in place of "Log in".
async function handleAuthOnDisconnect() {
  if (sessionDead || authProbeInFlight) return;
  authProbeInFlight = true;
  try {
    const lost = await webAccessLost();
    if (lost) {
      sessionDead = true;
      remoteAccessOff = lost === 'off';
      // Parity with explicit logout: drop cached session/ticket payloads AND the
      // notification history when the remote web cookie dies (crowd restart) so
      // they don't linger in a shared browser (CROW-613 review / CROW-909).
      purgeSharedBrowserCaches();
      // CROW-1460: the in-page copies too — the scrim hides them, but the data
      // has no business staying in memory once the session is gone.
      clearPageDataOnExpiry();
      renderStatusBar();
    }
  } finally {
    authProbeInFlight = false;
  }
}

// Bottom-left status bar: a connection light (the /rpc socket state) plus — on a
// signed-in remote session only — a logout button. Rebuilt on connect/disconnect
// and after config loads (CROW-593).
//
// Two copies share one painter (CROW-1584): the fixed #statusbar on desktop,
// and on phones (<=720px) a sticky footer at the bottom of #sidebar, so it is
// only on screen while the sidebar is and never covers an open session's
// terminal or chat composer. CSS shows exactly one of them per width.
function renderStatusBar() {
  // Full-app scrim (#679): block interaction with #app once the session is
  // definitively dead. Opaque since CROW-1460, so nothing behind it is readable.
  const scrim = document.getElementById('session-scrim');
  if (scrim) {
    if (remoteAccessOff) paintRemoteOffScrim(scrim);
    scrim.hidden = !sessionDead;
  }
  syncDisconnectCover();
  const bar = document.getElementById('statusbar');
  if (bar) paintStatusBar(bar);
  // renderSidebar() keeps this footer across repaints (crow#1858) and builds
  // it again only on a forced rebuild; a connect/disconnect lands here.
  const foot = document.getElementById('sidebar-status');
  if (foot) paintStatusBar(foot);
}

// The expired scrim, reworded for remote access being off: no password is set, so
// the login page can't help. Same words as remote-off.html, which the reload shows
// until a password is set. Never reverted, because sessionDead is final.
function paintRemoteOffScrim(scrim) {
  const card = scrim.querySelector('.scrim-card');
  if (card) card.setAttribute('aria-label', 'Remote access is off');
  const title = scrim.querySelector('.scrim-title');
  if (title) title.textContent = 'Remote access is off';
  const msg = scrim.querySelector('.scrim-msg');
  if (msg) {
    msg.textContent = 'This Crow has no web password. On the machine that runs crowd, run '
      + 'crow web-password set (or open Settings → Web access in a browser on that machine). '
      + 'Then, if this page’s address starts with https://, reload it. If it starts with http://, a password '
      + 'won’t help here: remote access works only through an HTTPS proxy on that machine, such as tailscale serve.';
  }
  const btn = scrim.querySelector('.scrim-login');
  if (btn) { btn.textContent = 'Reload'; btn.onclick = () => location.reload(); }
}

// The sidebar's copy of the status bar (CROW-1584), appended last by
// renderSidebar(). Built once and kept (a forced rebuild builds it again),
// painted from shared state by renderStatusBar().
function sidebarStatusFooter() {
  const foot = el('div', 'statusbar sidebar-status');
  foot.id = 'sidebar-status';
  foot.appendChild(el('span', 'conn-dot')).setAttribute('aria-hidden', 'true');
  foot.appendChild(el('span', 'conn-label'));
  foot.appendChild(el('span', 'statusbar-actions'));
  paintStatusBar(foot);
  return foot;
}

function paintStatusBar(bar) {
  bar.classList.toggle('connected', wsConnected && !sessionDead);
  bar.classList.toggle('disconnected', !wsConnected && !sessionDead);
  bar.classList.toggle('session-expired', sessionDead);
  const label = bar.querySelector('.conn-label');
  const deadLabel = remoteAccessOff ? 'Remote access is off' : 'Session expired';
  if (label) label.textContent = sessionDead ? deadLabel : (wsConnected ? 'Connected' : 'Connecting…');
  const actions = bar.querySelector('.statusbar-actions');
  if (!actions) return;
  actions.textContent = '';
  // Session died (a crowd restart wiped the cookie's token): offer an explicit login
  // instead of looping on "Connecting…" (CROW-593).
  if (sessionDead) {
    if (remoteAccessOff) {
      const reload = el('button', 'sb-login', 'Reload');
      reload.type = 'button';
      reload.title = 'Reload once a web password is set on the machine that runs crowd';
      reload.onclick = () => location.reload();
      actions.appendChild(reload);
      return;
    }
    const login = el('button', 'sb-login', 'Log in');
    login.type = 'button';
    login.title = 'Your web session expired — log in again';
    // Carry the current view across the login hop (CROW-936) — login.html
    // hands the fragment back once the password is accepted.
    login.onclick = () => { location.href = '/login' + (location.hash || ''); };
    actions.appendChild(login);
    return;
  }
  // Not while the disconnected cover is up: /logout is unreachable then, and its
  // confirm modal would open underneath the cover (CROW-1460).
  if (signedInOverWeb() && !disconnectCoverShown) {
    const out = el('button', 'sb-logout');
    out.type = 'button';
    out.title = 'Log out';
    out.setAttribute('aria-label', 'Log out');
    out.appendChild(icon('logout', 15));
    out.onclick = logOutOfWebSession;
    actions.appendChild(out);
  }
}

async function logOutOfWebSession() {
  if (!await confirmModal('Log out of this web session? You’ll need the web password to sign back in.', { title: 'Log out', okLabel: 'Log out' })) return;
  try { await fetch('/logout', { method: 'POST' }); } catch (_) {}
  // Drop cached session/ticket payloads AND the notification history so a
  // shared browser can't read them after logout of a password-protected
  // remote session (CROW-613 review / CROW-909).
  purgeSharedBrowserCaches();
  location.reload();  // now unauthenticated → the auth gate serves the login page
}

// Far-right sidebar column (CROW-917): the four global icon buttons stacked
// vertically — Notifications bell, Settings gear, "+" new-manager, and the
// Select-sessions toggle. Fixed-size and centered as a block in the column
// (CROW-922), not stretched to divide its height.
function sidebarIconColumn() {
  const col = el('div', 'sidebar-right');
  // Notification center (CROW-909): bell + unread badge, first so it's the most
  // prominent global affordance. Visible in every view (sessions and boards).
  const bell = el('button', 'tk-tool tk-bell');
  const unread = notifUnreadCount();
  bell.title = unread ? unread + ' unread notification' + (unread === 1 ? '' : 's') : 'Notifications';
  bell.setAttribute('aria-label', bell.title);
  bell.appendChild(icon('bell', 14));
  if (unread) bell.appendChild(el('span', 'notif-badge', unread > 99 ? '99+' : String(unread)));
  bell.onclick = () => openNotificationPanel(bell);
  col.appendChild(bell);

  const gear = el('button', 'tk-tool');
  gear.title = 'Settings';
  gear.setAttribute('aria-label', 'Settings');
  gear.appendChild(icon('wrench', 14));
  gear.onclick = () => { if (window.openSettings) window.openSettings(); };
  col.appendChild(gear);

  const plus = el('button', 'nav-plus', '+');
  // With the `threads.quickSpawn` trial on (crow#1834), a plain click opens
  // the new-session draft (quick-spawn.js): a coding session with no ticket
  // and no Manager turn.
  const quick = typeof quickSpawnOffered === 'function' && quickSpawnOffered();
  plus.title = quick ? 'New session (⌥-click or right-click: New Manager)' : 'New Manager session';
  plus.setAttribute('aria-label', quick ? 'New session' : 'New Manager session');
  // Otherwise a plain click creates a Manager straight away when a default
  // workspace is set, and opens the Agent + Workspace dialog when not
  // (CROW-1386). ⌥-click, right-click or a long press always opens the dialog
  // (CROW-1382) — the long press because a phone has neither ⌥ nor a right
  // button.
  plus.onclick = async (ev) => {
    if (plus.__longPressed) { plus.__longPressed = false; return; }
    if (ev.altKey) { openNewManagerDialog(); return; }
    // Before crowd or the sidebar cache has said whether the trial is on (a
    // first visit, before the first poll answers), ask crowd rather than
    // guess: guessing off would make a Manager the operator didn't want.
    if (typeof quickSpawnFlagKnown !== 'undefined' && !quickSpawnFlagKnown) {
      if (plus.__asking) return;
      plus.__asking = true;
      // A refresh that a newer one overtakes (a poll, a `changed` nudge)
      // sets nothing; asking again waits for an answer that is applied.
      try {
        for (let tries = 0; tries < 3 && !quickSpawnFlagKnown; tries++) await refreshSessions();
      } finally { plus.__asking = false; }
      if (!quickSpawnFlagKnown) {
        alertModal('Crow couldn’t reach crowd to start a session. Try again in a moment.', { title: 'New session' });
        return;
      }
    }
    if (typeof quickSpawnOffered === 'function' && quickSpawnOffered()) { openQuickSpawnDraft(); return; }
    newManagerFastPath();
  };
  plus.oncontextmenu = (ev) => { ev.preventDefault(); openNewManagerDialog(); };
  attachLongPress(plus, () => { plus.__longPressed = true; openNewManagerDialog(); });
  col.appendChild(plus);

  // Select-sessions toggle (CROW-913 → moved into this column, CROW-917): toggles
  // selectionMode, clears the selection on cancel, reads red (.nav-selecting) active.
  const sel = el('button', 'nav-select' + (selectionMode ? ' nav-selecting' : ''));
  sel.title = selectionMode ? 'Cancel selection' : 'Select sessions';
  sel.setAttribute('aria-label', sel.title);
  sel.appendChild(icon(selectionMode ? 'close' : 'checkSquare', 14));
  sel.onclick = () => { selectionMode = !selectionMode; if (!selectionMode) selectedSessionIDs.clear(); renderSidebar(); };
  col.appendChild(sel);

  return col;
}

// Left sidebar-top stack (CROW-917 / CROW-1237 / CROW-1241): the Tickets card over
// the nav pills, two to a row: Scorecard · Reviews, Scratch · Inbox, then
// Manager (crow#1857). The Inbox and the Manager may be
// absent, and the pills after them close up, so Scorecard never sits alone on a
// row. Four pills on one row ellipsize at the default sidebar width.
// Equal-size rows are CSS (`.nav-pills-row > .nav-pill`); badges append here
// without a layout branch.
function sidebarLeftStack() {
  const wrap = el('div', 'sidebar-left');
  wrap.appendChild(ticketsCard());

  const pills = [];
  pills.push(navPill('Scorecard', selectedBoard === 'scorecard', () => selectBoard('scorecard')));
  // Open-count badge stays on Scratch, unseen count on Reviews (CROW-1237).
  const rev = navPill('Reviews', selectedBoard === 'reviews', () => selectBoard('reviews'));
  const unseen = (boardData.reviews && boardData.reviews.unseen) || 0;
  if (unseen) rev.appendChild(el('span', 'pill-badge', String(unseen)));
  pills.push(rev);
  pills.push(scratchPill());

  // The Inbox (crow#1714), with its count of open questions and approvals,
  // shows only where the SDK runtime is (inboxOffered).
  if (inboxOffered()) pills.push(inboxPill());

  // The primary Manager pill shows only when a primary Manager exists. It is
  // the primary Manager (`is_primary_manager` / the well-known id), not
  // whichever Manager happens to be first in the array. A sidebar reorder of
  // the extra rows must not move this pill (CROW-1294).
  const primaryManager = sessions.find(isPrimaryManager);
  if (primaryManager) {
    // While deterministic dispatch locks it (crow#1805), the pill opens the
    // dispatch log (selectSession sends it there) and is active on it.
    const mgr = navPill('Manager',
      selectedId === primaryManager.id || selectedBoard === 'dispatch-log',
      () => selectSession(primaryManager.id));
    mgr.dataset.sessionId = primaryManager.id;
    const ind = activityIndicator(primaryManager);
    const dot = el('span', 'pill-dot' + (ind.pulse ? ' pulse' : ''));
    dot.style.background = ind.color;
    dot.style.setProperty('--dot-color', ind.color); // the still ring (app.css, crow#1922)
    mgr.insertBefore(dot, mgr.firstChild);
    if (liveFor(primaryManager.id).remote_control_active) mgr.appendChild(rcGlyph());
    // The primary never uploads transcripts (by design), so only its
    // gateway glyph is worth the pill's space.
    const recG = recordingGlyphs(primaryManager, { gatewayOnly: true });
    if (recG) mgr.appendChild(recG);
    pills.push(mgr);
  }

  // Two per row; a lone last pill spans its row. Each .nav-pills-row is its
  // own non-wrapping flex line, and no row is ever empty: an empty one would
  // still take a flex-gap slot and leave a stray 6px gap.
  for (let i = 0; i < pills.length; i += 2) {
    const row = el('div', 'nav-pills-row');
    pills.slice(i, i + 2).forEach((p) => row.appendChild(p));
    wrap.appendChild(row);
  }

  return wrap;
}

function navPill(label, active, onClick) {
  const p = el('div', 'nav-pill' + (active ? ' active' : ''));
  p.appendChild(el('span', 'pill-label', label));
  p.onclick = onClick;
  return p;
}

// Accent antenna glyph = this session's agent was launched with remote control
// enabled, so it's driveable from claude.ai. (The underlying flag tracks
// terminals started with `--rc`, i.e. RC-enabled — not a live claude.ai drive,
// so the badge means "enabled", not "currently being driven" — CROW-863.)
function rcGlyph() {
  const span = el('span', 'rc-glyph');
  span.title = 'Remote control enabled — driveable from claude.ai';
  span.innerHTML = '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M5 8a8 8 0 0 0 0 8M8 10.5a4 4 0 0 0 0 3M19 8a8 8 0 0 1 0 8M16 10.5a4 4 0 0 1 0 3"/><circle cx="12" cy="12" r="1.4" fill="currentColor" stroke="none"/></svg>';
  return span;
}

// `workspace` is omitted to let the daemon apply `defaults.managerWorkspace`.
// Every extra Manager needs a workspace (CROW-1386), so the daemon refuses
// when neither resolves; the fast path below only omits it once the default
// is known to resolve. `extra` carries `name` / `prompt` for a Manager started
// on a job, like the board's Cascade (CROW-1609). Resolves to the RPC result,
// or null when it failed (already reported).
async function createManager(agentKind, workspace, extra) {
  const params = Object.assign({}, extra || {});
  if (agentKind) params.agent_kind = agentKind;
  if (workspace) params.workspace = workspace;
  try { return await rpc('create-manager', Object.keys(params).length ? params : undefined); }
  catch (e) { alertModal('New manager failed: ' + (e.message || e)); return null; }
}

// The workspace `defaults.managerWorkspace` names, or null when it is unset
// or names no workspace any more — matched like the daemon matches it.
function resolveDefaultWorkspace(defaultName, workspaces) {
  if (!defaultName) return null;
  const want = String(defaultName).trim().toLowerCase();
  return workspaces.find((ws) => ws.name.toLowerCase() === want || ws.id === defaultName) || null;
}

// "+" plain click (CROW-1386): with a default Manager workspace that still
// resolves, create straight away with the default agent and that workspace.
// Otherwise — no default, a stale one, or no workspaces at all — open the
// dialog, which says what is missing.
async function newManagerFastPath() {
  let known = null;
  try {
    const [d, w] = await Promise.all([rpc('defaults-get'), rpc('workspace-list')]);
    known = resolveDefaultWorkspace(d && d.defaults && d.defaults.manager_workspace, (w && w.workspaces) || []);
  } catch (_) { /* app down — the dialog reports it */ }
  if (known) { createManager(); return; }
  openNewManagerDialog();
}

// Fire `onLongPress` after a held touch, for the touch screens that have no
// right-click or ⌥ to reach the dialog with. Moving or lifting early cancels.
function attachLongPress(target, onLongPress, ms = 550) {
  let timer = null;
  const cancel = () => { if (timer) { clearTimeout(timer); timer = null; } };
  target.addEventListener('touchstart', () => {
    cancel();
    timer = setTimeout(() => { timer = null; onLongPress(); }, ms);
  }, { passive: true });
  target.addEventListener('touchend', cancel);
  target.addEventListener('touchmove', cancel, { passive: true });
  target.addEventListener('touchcancel', cancel);
}

// New-Manager dialog (CROW-1382): Agent and Workspace pickers, both seeded from
// the configured defaults, plus "Make default" to write the choice back. The
// workspace tag is permanent for that Manager, which the hint says. A
// workspace is required (CROW-1386): there is no "none" choice, nothing is
// preselected without a resolving default, and with no workspaces configured
// the dialog points at Settings → Workspaces instead of offering Create.
// Android fires both `contextmenu` and the long press for one hold, so a
// second open while the first is still loading is dropped.
let newManagerDialogPending = false;
// `opts` (CROW-1609) turns the dialog into "start a Manager on a job": `title`
// and `okLabel` relabel it, `hint` says what the Manager will do, `params`
// (`name`, `prompt`) ride the `create-manager` call, `workspace` names the
// workspace to preselect, and `onCreated(result)` runs once it succeeds. With
// no `opts` it is the plain New Manager dialog.
async function openNewManagerDialog(opts) {
  opts = opts || {};
  closeContextMenu();
  if (newManagerDialogPending || document.querySelector('.new-manager-card')) return;
  newManagerDialogPending = true;
  let agents = [], workspaces = [], defaultAgent = null, defaultWorkspace = null;
  try {
    const [a, w, g, d] = await Promise.all([
      rpc('list-agents'), rpc('workspace-list'), rpc('agents-get'), rpc('defaults-get'),
    ]);
    agents = (a && a.agents) || [];
    workspaces = (w && w.workspaces) || [];
    defaultAgent = g && g.agents && g.agents.effective && g.agents.effective.manager;
    defaultWorkspace = d && d.defaults && d.defaults.manager_workspace;
  } catch (e) {
    alertModal('Could not load agents and workspaces: ' + (e.message || e));
    return;
  } finally { newManagerDialogPending = false; }
  if (!defaultAgent) { const d = agents.find((x) => x.default); defaultAgent = d && d.kind; }
  const known = resolveDefaultWorkspace(defaultWorkspace, workspaces);

  const backdrop = el('div', 'text-prompt-backdrop modal-dialog-backdrop');
  const card = el('div', 'text-prompt-card new-manager-card');
  card.appendChild(el('div', 'text-prompt-title', opts.title || 'New Manager'));
  if (opts.hint) card.appendChild(el('div', 'new-manager-hint new-manager-job', opts.hint));

  let done = false;
  function close() {
    if (done) return;
    done = true;
    document.removeEventListener('keydown', onKey, true);
    backdrop.remove();
  }
  function show(focusEl) {
    // `.modal-dialog-backdrop` so a later modalDialog supersedes this one.
    backdrop.__finish = close;
    document.querySelectorAll('.modal-dialog-backdrop')
      .forEach((b) => (b.__finish ? b.__finish(false) : b.remove()));
    document.addEventListener('keydown', onKey, true);
    backdrop.addEventListener('mousedown', (e) => { if (e.target === backdrop) close(); });
    document.body.appendChild(backdrop);
    focusEl.focus();
  }
  let submit = close;
  // The Host field (crow#1832), when the dialog has one: ⌘⇧H cycles it.
  let host = null;
  function onKey(e) {
    if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); close(); }
    else if (host && (e.metaKey || e.ctrlKey) && e.shiftKey && (e.key === 'h' || e.key === 'H' || e.code === 'KeyH')) {
      e.preventDefault(); e.stopPropagation(); host.cycle();
    } else if (e.key === 'Enter') {
      // Enter in the first message is a new line; ⌘↩ still creates.
      if (e.target && e.target.tagName === 'TEXTAREA' && !(e.metaKey || e.ctrlKey)) return;
      e.preventDefault(); e.stopPropagation(); submit();
    }
  }

  if (!workspaces.length) {
    card.appendChild(el('div', 'new-manager-hint',
      'Every extra Manager needs a workspace, and none are configured yet. Add one in Settings → Workspaces, then try again.'));
    const actions = el('div', 'text-prompt-actions');
    const cancel = el('button', 'text-prompt-btn', 'Cancel');
    const go = el('button', 'text-prompt-btn primary', 'Open Settings → Workspaces');
    actions.append(cancel, go);
    card.appendChild(actions);
    backdrop.appendChild(card);
    cancel.onclick = close;
    go.onclick = () => { close(); if (window.openSettings) window.openSettings('workspaces'); };
    submit = go.onclick;
    show(go);
    return;
  }

  const agentSel = el('select', 'text-prompt-input');
  for (const a of agents) {
    const enabled = a.available !== false;
    const opt = el('option', null, (a.name || a.kind) + (enabled ? '' : ' (not installed)'));
    opt.value = a.kind;
    opt.disabled = !enabled;
    if (!enabled) opt.title = agentUnavailableHint(a);
    if (a.kind === defaultAgent) opt.selected = true;
    agentSel.appendChild(opt);
  }
  const wsSel = el('select', 'text-prompt-input');
  // A placeholder, not a guess: without a resolving default the operator
  // picks, and Create stays disabled until they do.
  const placeholder = el('option', null, 'Choose a workspace…');
  placeholder.value = '';
  placeholder.disabled = true;
  wsSel.appendChild(placeholder);
  for (const ws of workspaces) {
    const opt = el('option', null, ws.name);
    opt.value = ws.name;
    wsSel.appendChild(opt);
  }
  // `opts.workspace` (crow#1829: Catch up passes the session's own) is
  // preselected when it names a configured workspace; else the default.
  const preferred = opts.workspace ? resolveDefaultWorkspace(opts.workspace, workspaces) : null;
  wsSel.value = preferred ? preferred.name : (known ? known.name : '');

  const field = (label, control) => {
    const row = el('label', 'new-manager-field');
    row.appendChild(el('span', 'new-manager-label', label));
    row.appendChild(control);
    return row;
  };
  card.appendChild(field('Agent', agentSel));
  card.appendChild(field('Workspace', wsSel));
  card.appendChild(el('div', 'new-manager-hint',
    'A workspace sets this Manager’s AI gateway, transcript upload and starting context. It can’t be changed later.'));
  // Which machine it runs on (crow#1832): the plain dialog only, while the
  // machines.picker trial is on. A dialog for a job keeps its own params.
  if (typeof machinesPickerOn !== 'undefined' && machinesPickerOn && !opts.params && !opts.onCreated) {
    host = machineHostField(() => ({ workspace: wsSel.value, agent: agentSel.value }));
    card.appendChild(field('Host', host.select));
    card.appendChild(host.note);
    card.appendChild(field('First message', host.prompt));
  }
  const makeDefault = el('input');
  makeDefault.type = 'checkbox';
  const check = el('label', 'new-manager-check');
  check.append(makeDefault, el('span', null, 'Make default'));
  card.appendChild(check);

  const actions = el('div', 'text-prompt-actions');
  const cancel = el('button', 'text-prompt-btn', 'Cancel');
  const ok = el('button', 'text-prompt-btn primary', opts.okLabel || 'Create');
  actions.append(cancel, ok);
  card.appendChild(actions);
  backdrop.appendChild(card);

  const syncOk = () => { ok.disabled = !wsSel.value; };
  wsSel.onchange = () => { syncOk(); if (host) host.refresh(); };
  agentSel.onchange = () => { if (host) host.refresh(); };
  syncOk();
  if (host) host.refresh();
  async function saveDefaults(agent, workspace) {
    if (!makeDefault.checked) return;
    try {
      await rpc('defaults-set', { manager_workspace: workspace });
      if (agent && agent !== defaultAgent) await rpc('agents-set', { by_kind: { manager: agent } });
    } catch (e) { alertModal('Could not save the defaults: ' + (e.message || e)); }
  }
  let creating = false;
  submit = async function () {
    if (done || creating) return;
    const agent = agentSel.value || undefined;
    const workspace = wsSel.value;
    if (!workspace) { wsSel.focus(); return; }
    if (host) {
      // With a Host, the dialog stays open until the Manager is made, so a
      // machine that can't take it says why where the choice is, and the
      // first message typed isn't lost.
      const problem = host.problem();
      if (problem) { host.showProblem(problem); return; }
      creating = true;
      ok.disabled = true;
      const params = Object.assign({ workspace }, host.params());
      if (agent) params.agent_kind = agent;
      let result = null;
      try { result = await rpc('create-manager', params, { timeoutMs: machineHostCreateTimeoutMs(params) }); }
      catch (e) {
        creating = false;
        syncOk();
        const message = machineCreateFailureText(e, params);
        // Closed while it was being made: say so the way the plain path does.
        if (done) alertModal(message); else host.showProblem(message);
        return;
      }
      creating = false;
      close();
      await saveDefaults(agent, workspace);
      showMachinePickToast(result);
      return;
    }
    close();
    await saveDefaults(agent, workspace);
    const result = await createManager(agent, workspace, opts.params);
    if (result && opts.onCreated) opts.onCreated(result);
  };
  cancel.onclick = close;
  ok.onclick = () => submit();
  show(ok.disabled ? wsSel : ok);
}

// Help copy for an agent whose binary wasn't found on the daemon's PATH at
// boot. Shared by the new-Manager dialog and the Settings agent selectors so the
// "why is this disabled" hint reads identically (#879). Availability is a
// boot-time snapshot, hence "restart Crow".
function agentUnavailableHint(a) {
  const bin = a.binary ? ' (' + a.binary + ')' : '';
  return (a.name || a.kind) + bin + ' not found on PATH — install it and restart Crow to enable.';
}

// Notification center panel (CROW-909): an anchored popover that reuses the .ctx-menu shell (so closeContextMenu closes
// it) with a .notif-panel modifier for the wider, scrollable, two-line layout.
// Opening marks every entry seen (clears the unread badge). Clicking a row
// navigates to its origin; a "Clear all" empties the history.
function openNotificationPanel(anchorEl) {
  // Toggle: a second click on the bell dismisses the open panel.
  if (document.querySelector('.notif-panel')) { closeContextMenu(); return; }
  closeContextMenu();

  // Measure the anchor BEFORE the seen-marking repaint below: renderSidebar
  // rebuilds the tools stack from scratch (root.innerHTML = ''), detaching this
  // very `bell`. A detached node has no layout box, so a later
  // getBoundingClientRect() would read all-zeros and the panel would clamp to
  // the viewport corner instead of under the bell (review).
  const rect = anchorEl.getBoundingClientRect();

  // Opening is "reading" — mark all seen and drop the unread badge. Re-read
  // first so a concurrent tab's newer entries aren't clobbered by writing back
  // our stale in-memory copy (review).
  if (notifUnreadCount()) {
    restoreNotifHistory();
    for (const e of notifHistory) e.seen = true;
    persistNotifHistory();
    renderSidebar();
  }

  const menu = el('div', 'ctx-menu notif-panel');
  const header = el('div', 'notif-header');
  header.appendChild(el('span', 'notif-title', 'Notifications'));
  if (notifHistory.length) {
    const clear = el('button', 'notif-clear', 'Clear all');
    clear.onclick = (ev) => {
      ev.stopPropagation();
      notifHistory = [];
      persistNotifHistory();
      closeContextMenu();
      renderSidebar();
    };
    header.appendChild(clear);
  }
  menu.appendChild(header);

  if (!notifHistory.length) {
    menu.appendChild(el('div', 'notif-empty', 'No notifications yet'));
  } else {
    const list = el('div', 'notif-list');
    // Newest first.
    for (let i = notifHistory.length - 1; i >= 0; i--) {
      const entry = notifHistory[i];
      const navigable = entry.kind === 'session' || entry.kind === 'review' || entry.kind === 'url';
      const item = el('div', 'notif-item' + (navigable ? '' : ' notif-static'));
      const line1 = el('div', 'notif-row1');
      line1.appendChild(el('span', 'notif-item-title', entry.title || EVENT_LABEL[entry.event] || entry.event));
      line1.appendChild(el('span', 'notif-time', notifRelTime(entry.ts)));
      item.appendChild(line1);
      if (entry.body) item.appendChild(el('div', 'notif-item-body', entry.body));
      // Buttons (crow#1787): each answers the notification once. After a
      // click the row keeps the answer instead of the buttons.
      const actions = typeof notifActions === 'function' ? notifActions(entry.actions) : [];
      if (entry.answer) {
        item.appendChild(el('div', 'notif-item-answer', entry.answer));
      } else if (actions.length) {
        item.classList.add('notif-has-actions');
        const row = el('div', 'notif-actions');
        for (const a of actions) {
          row.appendChild(notifActionButton(a, (summary) => {
            restoreNotifHistory();
            const stored = notifHistory.find((e) => e.ts === entry.ts && e.key === entry.key);
            if (stored) { stored.answer = summary; persistNotifHistory(); }
            row.replaceWith(el('div', 'notif-item-answer', summary));
          }));
        }
        item.appendChild(row);
      }
      if (navigable) {
        item.onclick = (ev) => { ev.stopPropagation(); closeContextMenu(); navigateToNotification(entry); };
      } else {
        item.onclick = (ev) => ev.stopPropagation();
      }
      list.appendChild(item);
    }
    menu.appendChild(list);
  }

  document.body.appendChild(menu);
  const x = Math.min(rect.left, window.innerWidth - menu.offsetWidth - 8);
  const y = Math.min(rect.bottom + 4, window.innerHeight - menu.offsetHeight - 8);
  menu.style.left = Math.max(4, x) + 'px';
  menu.style.top = Math.max(4, y) + 'px';
  armContextMenuClose();
}
