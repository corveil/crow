const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// CROW-936 behaviour test: hash-based URL routing. Runs the REAL app.js under
// jsdom and drives the router against mocks — same loader shape as
// sidebar-icon-column.test.js / board.test.js.
//
// The point of this suite is the two things that are easy to get wrong and
// impossible to see in a string guard:
//   1. a cold deep link must not decide "not found" before list-sessions lands
//      (`sessions` can be pre-filled from the localStorage sidebar cache, so
//      only `sessionsLoaded` can tell "deleted" from "not loaded yet"); and
//   2. applying a route must not push a *second* history entry, or Back would
//      need two presses per view.
const epilogue = `
;globalThis.__t = {
  parseRoute: (h) => parseRoute(h),
  routeToHash: (r) => routeToHash(r),
  currentRoute: () => currentRoute(),
  navigate: (r, o) => navigate(r, o),
  applyRoute: (r) => applyRoute(r),
  onHashChange: () => onHashChange(),
  showHome: () => showHome(),
  showSessionNotFound: (id) => showSessionNotFound(id),
  switchTerminal: (t) => switchTerminal(t),
  refreshTerminals: () => refreshTerminals(),
  refreshSessions: () => refreshSessions(),
  selectBoard: (k) => selectBoard(k),
  selectSessionReal: (id, o) => selectSession(id, o),
  deleteSessionReal: (id) => deleteSession(id, 'x'),
  ROUTE_BOARDS: () => ROUTE_BOARDS,
  ROUTE_SETTINGS_TABS: () => ROUTE_SETTINGS_TABS,
  get selectedId() { return selectedId; }, set selectedId(v) { selectedId = v; },
  get selectedBoard() { return selectedBoard; }, set selectedBoard(v) { selectedBoard = v; },
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  get sessionsLoaded() { return sessionsLoaded; }, set sessionsLoaded(v) { sessionsLoaded = v; },
  get pendingRoute() { return pendingRoute; }, set pendingRoute(v) { pendingRoute = v; },
  get pendingTerminalId() { return pendingTerminalId; }, set pendingTerminalId(v) { pendingTerminalId = v; },
  get terminals() { return terminals; }, set terminals(v) { terminals = v; },
  get activeTerminal() { return activeTerminal; }, set activeTerminal(v) { activeTerminal = v; },
  // Silence everything that would paint, hit the network, or talk to xterm.
  stub() {
    renderSidebar = function () {};
    renderTabs = function () {};
    renderHeader = function () {};
    renderBoard = function () {};
    renderStatusBar = function () {};
    ensureTerminal = function () {};
    fitTerminal = function () {};
    attachWindow = function () {};
    detectSessionSounds = function () {};
    persistSidebarCache = function () {};
    refreshLive = async function () {};
    refreshArtifacts = async function () {};
    refreshBoard = async function () {};
  },
  spySelectSession(sink) {
    selectSession = async function (id) { sink.push(id); selectedId = id; };
  },
  setRpc(fn) { rpc = fn; },
};
`;

const appjs = loadClientSource() + epilogue;

// Mirrors the containers app.js touches in index.html — #detail-empty matters
// here because the not-found state writes into .empty-msg / .empty-sub.
const MARKUP = `<!doctype html><html><body>
  <div id="app">
    <button id="back-to-sidebar"></button>
    <aside id="sidebar"></aside>
    <main id="detail">
      <header id="detail-header"></header>
      <div id="detail-artifacts"></div>
      <div id="tabbar"></div>
      <div id="terminal-wrap"><div id="terminal"></div></div>
      <div id="board"></div>
      <div id="detail-empty">
        <img class="empty-brand"><div class="empty-msg">Select a session</div>
      </div>
    </main>
  </div>
  <div id="statusbar"></div>
</body></html>`;

function load(url, seed) {
  const dom = new JSDOM(MARKUP, {
    runScripts: 'outside-only', pretendToBeVisual: true, url: url || 'http://localhost/',
  });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {},
      set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 0;
  window.requestAnimationFrame = () => 0;
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  // Stand in for settings.js, which the real page loads *after* app.js.
  if (seed) seed(window);

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(appjs, ctx, { filename: 'app.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run (app.js threw before it)'); process.exit(2); }
  T.stub();
  T.window = window;
  T.ctx = ctx;
  return T;
}

// Load app.js *and* the real settings.js into one context, the way index.html
// does. Needed for the Settings-routing assertions: window.openSettings and
// window.setSettingsTab are settings.js's, and stubbing them would assert
// nothing about the behaviour that actually regressed.
function loadWithSettings(url) {
  const T = load(url);
  try { vm.runInContext(loadSettingsSource(), T.ctx, { filename: 'settings.js' }); }
  catch (e) { console.log('[settings load warn]', e.message); }
  // Offline stand-ins for the four network reads openSettings makes.
  T.getConfigCalls = () => T.ctx.__rpcCalls.filter((m) => m === 'get-config').length;
  vm.runInContext(`
    globalThis.__rpcCalls = [];
    rpc = async function (m) {
      globalThis.__rpcCalls.push(m);
      if (m === 'get-config') return { config: '{}', dev_root: '/tmp' };
      if (m === 'list-agents') return { agents: [] };
      return {};
    };
    fetch = async function () { return { ok: false }; };
  `, T.ctx);
  return T;
}

// A faithful-enough history model: a push truncates any forward entries and
// appends; a replaceState overwrites the current one; Back moves the index left
// and fires hashchange. jsdom's own history doesn't model Back against a vm
// context, and the trap this guards only shows up across several entries.
function historyModel(T) {
  const H = { entries: [T.window.location.hash || '#/'], idx: 0, replaced: false };
  const origReplace = T.window.history.replaceState.bind(T.window.history);
  T.window.history.replaceState = (a, b, url) => { H.replaced = true; origReplace(a, b, url); };

  H.sync = () => {
    const h = T.window.location.hash || '#/';
    if (h === H.entries[H.idx]) { H.replaced = false; return; }
    if (H.replaced) { H.entries[H.idx] = h; }
    else { H.entries.splice(H.idx + 1); H.entries.push(h); H.idx = H.entries.length - 1; }
    H.replaced = false;
  };
  H.back = async () => {
    if (H.idx === 0) return false;
    H.idx -= 1;
    T.window.location.hash = H.entries[H.idx];
    await T.onHashChange();
    H.sync(); // capture anything the app pushed while applying
    return true;
  };
  H.here = () => T.window.location.hash || '#/';
  return H;
}

let pass = 0, fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name); }
};
const eq = (name, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) console.log('    got ' + JSON.stringify(got) + ' want ' + JSON.stringify(want));
  check(name, ok);
};
const tick = () => new Promise((r) => setImmediate(r));

const SESSION = { id: 'sess-1', name: 'crow-936', status: 'active', kind: 'work' };

(async () => {
  // -------------------------------------------------------------------------
  console.log('parseRoute — the shapes we publish:');
  {
    const T = load();
    eq('empty hash is home', T.parseRoute(''), { view: 'home' });
    eq('"#/" is home', T.parseRoute('#/'), { view: 'home' });
    eq('session', T.parseRoute('#/sessions/abc'), { view: 'session', sessionId: 'abc' });
    eq('session + terminal', T.parseRoute('#/sessions/abc/t/xyz'),
      { view: 'session', sessionId: 'abc', terminalId: 'xyz' });
    eq('tickets', T.parseRoute('#/tickets'), { view: 'board', board: 'tickets' });
    eq('reviews', T.parseRoute('#/reviews'), { view: 'board', board: 'reviews' });
    // The ticket named only tickets/reviews; the client has four boards.
    eq('scorecard', T.parseRoute('#/scorecard'), { view: 'board', board: 'scorecard' });
    eq('settings tab', T.parseRoute('#/settings/jobs'), { view: 'settings', tab: 'jobs' });
    eq('experimental settings tab (crow#1786)', T.parseRoute('#/settings/experimental'),
      { view: 'settings', tab: 'experimental' });
    eq('tui recording', T.parseRoute('#/tui-recordings/rec-1'),
      { view: 'tui-recording', recordingId: 'rec-1' });
    eq('bare settings falls back to general', T.parseRoute('#/settings'),
      { view: 'settings', tab: 'general' });
    eq('unknown settings tab degrades, does not 404', T.parseRoute('#/settings/nope'),
      { view: 'settings', tab: 'general' });
    eq('trailing slash tolerated', T.parseRoute('#/sessions/abc/'),
      { view: 'session', sessionId: 'abc' });
    eq('percent-encoded id is decoded', T.parseRoute('#/sessions/a%2Fb'),
      { view: 'session', sessionId: 'a/b' });
    // crow#1629: a subagent's thread in an SDK session, by its item id.
    eq('session + subagent thread', T.parseRoute('#/sessions/abc/thread/item%3Aclaude%3Atoolu_01'),
      { view: 'session', sessionId: 'abc', threadId: 'item:claude:toolu_01' });

    check('unknown top-level is null', T.parseRoute('#/nope') === null);
    check('retired allowlist route is null', T.parseRoute('#/allowlist') === null);
    check('retired grid route is null (crow#1857)', T.parseRoute('#/grid') === null);
    check('sessions with no id is null', T.parseRoute('#/sessions') === null);
    check('malformed terminal segment is null', T.parseRoute('#/sessions/a/x/y') === null);
    check('a thread with no id is null', T.parseRoute('#/sessions/a/thread') === null);
    check('a thread with an extra segment is null', T.parseRoute('#/sessions/a/thread/b/c') === null);
    check('board with extra segment is null', T.parseRoute('#/tickets/extra') === null);
    check('malformed %-escape is null, not a throw', T.parseRoute('#/sessions/%E0%A4%A') === null);
  }

  // -------------------------------------------------------------------------
  console.log('\nrouteToHash round-trips:');
  {
    const T = load();
    const round = (h) => T.routeToHash(T.parseRoute(h));
    eq('home', round('#/'), '#/');
    eq('session', round('#/sessions/abc'), '#/sessions/abc');
    eq('session + terminal', round('#/sessions/abc/t/xyz'), '#/sessions/abc/t/xyz');
    eq('board', round('#/reviews'), '#/reviews');
    eq('settings', round('#/settings/jobs'), '#/settings/jobs');
    eq('tui recording', round('#/tui-recordings/rec-1'), '#/tui-recordings/rec-1');
    eq('id needing escapes survives', round('#/sessions/a%2Fb'), '#/sessions/a%2Fb');
    eq('session + thread', round('#/sessions/abc/thread/item%3Aclaude%3Atoolu_01'),
      '#/sessions/abc/thread/item%3Aclaude%3Atoolu_01');
    eq('a thread id is encoded', T.routeToHash({ view: 'session', sessionId: 's', threadId: 'item:c/x' }),
      '#/sessions/s/thread/item%3Ac%2Fx');
    eq('null route is home', T.routeToHash(null), '#/');
  }

  // -------------------------------------------------------------------------
  console.log('\nnavigate — history entries:');
  {
    const T = load();
    const before = T.window.history.length;
    T.navigate({ view: 'board', board: 'tickets' });
    eq('hash written', T.window.location.hash, '#/tickets');
    check('pushed an entry (Back has somewhere to go)', T.window.history.length > before);

    const after = T.window.history.length;
    T.navigate({ view: 'board', board: 'tickets' });
    check('re-navigating to the same route pushes nothing', T.window.history.length === after);

    T.navigate({ view: 'board', board: 'reviews' }, { replace: true });
    eq('replace still updates the hash', T.window.location.hash, '#/reviews');
    check('replace pushed no entry', T.window.history.length === after);
  }

  // -------------------------------------------------------------------------
  console.log('\nTUI playback route never attaches a live terminal:');
  {
    const T = load();
    vm.runInContext(`
      connectTerminalWs = function () { throw new Error('connectTerminalWs'); };
      sendResize = function () { throw new Error('resize'); };
      window.openTuiPlayback = function (id) { globalThis.__played = id; };
    `, T.ctx);
    await T.applyRoute({ view: 'tui-recording', recordingId: 'rec-9' });
    eq('openTuiPlayback saw the id', T.ctx.__played, 'rec-9');
  }

  // -------------------------------------------------------------------------
  console.log('\nSelecting a board is addressable:');
  {
    const T = load();
    T.selectBoard('scorecard');
    eq('selectedBoard set', T.selectedBoard, 'scorecard');
    eq('URL follows the click', T.window.location.hash, '#/scorecard');
  }

  // -------------------------------------------------------------------------
  console.log('\nCold deep link waits for list-sessions before judging the id:');
  {
    const T = load('http://localhost/#/sessions/sess-1');
    // Boot defers the route to DOMContentLoaded (settings.js has to be loaded
    // before a #/settings/* link can be applied), so let that fire.
    await tick();
    // Boot stashes the route rather than deciding on a possibly-cached list.
    eq('boot deferred the session route', T.pendingRoute,
      { view: 'session', sessionId: 'sess-1' });
    check('nothing selected yet', T.selectedId === null);

    const picked = [];
    T.spySelectSession(picked);
    T.setRpc(async () => ({ sessions: [SESSION] }));
    await T.refreshSessions();
    await tick();
    eq('the deferred route resolved to the session', picked, ['sess-1']);
  }

  // -------------------------------------------------------------------------
  console.log('\nA deep link to a reaped session lands on not-found, not a blank pane:');
  {
    const T = load('http://localhost/#/sessions/ghost');
    await tick(); // let boot stash the route (see above)
    check('route was stashed, not judged early', !!T.pendingRoute);
    T.setRpc(async () => ({ sessions: [SESSION] })); // 'ghost' is not in it
    await T.refreshSessions();
    await tick();
    const app = T.window.document.getElementById('app');
    check('no selection', T.selectedId === null);
    check('has-selection removed, so #detail-empty shows',
      !app.classList.contains('has-selection'));
    check('route-missing set for the mobile override',
      app.classList.contains('route-missing'));
    const msg = T.window.document.querySelector('#detail-empty .empty-msg');
    eq('says what happened', msg && msg.textContent, 'Session not found');
    const sub = T.window.document.querySelector('#detail-empty .empty-sub');
    check('explains why it is normal', !!sub && /deleted/i.test(sub.textContent));
    const back = T.window.document.querySelector('#detail-empty .empty-back');
    check('offers a way out', !!back);
    // #detail-empty is pointer-events:none; the button must opt back in or the
    // only escape from the not-found state is unclickable.
    check('the way out is clickable', !!back && typeof back.onclick === 'function');
  }

  // -------------------------------------------------------------------------
  console.log('\nA session reaped while open degrades live:');
  {
    const T = load();
    T.sessions = [SESSION];
    T.sessionsLoaded = true;
    T.selectedId = 'sess-1';
    T.setRpc(async () => ({ sessions: [] })); // reaper took it
    await T.refreshSessions();
    const msg = T.window.document.querySelector('#detail-empty .empty-msg');
    check('selection dropped', T.selectedId === null);
    eq('not-found rather than an empty header', msg && msg.textContent, 'Session not found');
  }

  // -------------------------------------------------------------------------
  console.log('\nshowHome restores the default empty state:');
  {
    const T = load();
    T.showSessionNotFound('gone');
    T.showHome();
    const app = T.window.document.getElementById('app');
    const msg = T.window.document.querySelector('#detail-empty .empty-msg');
    eq('default copy back', msg && msg.textContent, 'Select a session');
    check('route-missing cleared', !app.classList.contains('route-missing'));
    check('the not-found sub-text is gone',
      !T.window.document.querySelector('#detail-empty .empty-sub'));
    check('the not-found button is gone',
      !T.window.document.querySelector('#detail-empty .empty-back'));
  }

  // -------------------------------------------------------------------------
  console.log('\nTerminal tabs are addressable:');
  {
    const T = load();
    T.selectedId = 'sess-1';
    T.switchTerminal({ id: 'term-2', name: 'shell', window: 2 });
    eq('switching writes the terminal segment', T.window.location.hash,
      '#/sessions/sess-1/t/term-2');
  }

  // -------------------------------------------------------------------------
  console.log('\nrefreshTerminals restores the routed terminal:');
  {
    const T = load();
    T.selectedId = 'sess-1';
    T.setRpc(async () => ({ terminals: [
      { id: 'term-1', name: 'a', window: 1 }, { id: 'term-2', name: 'b', window: 2 },
    ] }));
    T.pendingTerminalId = 'term-2';
    await T.refreshTerminals();
    eq('routed tab wins over terminals[0]', T.activeTerminal && T.activeTerminal.id, 'term-2');
    check('consumed once', T.pendingTerminalId === null);

    // A later background refresh must not re-apply it and yank the user's tab.
    T.activeTerminal = { id: 'term-1', name: 'a', window: 1 };
    await T.refreshTerminals();
    eq('background refresh keeps the current tab',
      T.activeTerminal && T.activeTerminal.id, 'term-1');
  }

  // -------------------------------------------------------------------------
  console.log('\nA stale terminal id falls back and corrects the URL:');
  {
    const T = load('http://localhost/#/sessions/sess-1/t/dead');
    T.selectedId = 'sess-1';
    T.setRpc(async () => ({ terminals: [{ id: 'term-1', name: 'a', window: 1 }] }));
    T.pendingTerminalId = 'dead';
    await T.refreshTerminals();
    eq('fell back to the first tab', T.activeTerminal && T.activeTerminal.id, 'term-1');
    // Points at the tab actually shown rather than dropping the segment, so a
    // URL copied at that moment still names what's on screen.
    eq('URL re-pointed at the live tab', T.window.location.hash,
      '#/sessions/sess-1/t/term-1');
  }

  // -------------------------------------------------------------------------
  console.log('\nA tab closed from another client stops the URL lying:');
  {
    // The correction used to sit inside the routed-pass branch, so this case —
    // no pendingTerminalId, the tab simply vanished — left the dead id in the
    // URL until something else rewrote it (review).
    const T = load('http://localhost/#/sessions/sess-1/t/term-2');
    T.selectedId = 'sess-1';
    T.activeTerminal = { id: 'term-2', name: 'b', window: 2 };
    T.setRpc(async () => ({ terminals: [{ id: 'term-1', name: 'a', window: 1 }] }));
    await T.refreshTerminals(); // background poll, nothing routed
    eq('rebound to a live tab', T.activeTerminal && T.activeTerminal.id, 'term-1');
    eq('URL followed', T.window.location.hash, '#/sessions/sess-1/t/term-1');
  }

  // -------------------------------------------------------------------------
  console.log('\nRe-selecting the session you are on keeps its terminal:');
  {
    // selectSession navigated with `pendingTerminalId || null`, so a second
    // click on the active row rewrote #/sessions/A/t/t2 → #/sessions/A *and*
    // pushed an entry, while t2 stayed the visible tab (review).
    const T = load();
    T.sessions = [SESSION];
    T.sessionsLoaded = true;
    T.selectedId = 'sess-1';
    T.activeTerminal = { id: 'term-2', name: 'b', window: 2 };
    T.window.location.hash = '#/sessions/sess-1/t/term-2';
    T.setRpc(async () => ({ terminals: [
      { id: 'term-1', name: 'a', window: 1 }, { id: 'term-2', name: 'b', window: 2 },
    ] }));
    const before = T.window.history.length;
    await T.selectSessionReal('sess-1');
    eq('URL still names the open tab', T.window.location.hash, '#/sessions/sess-1/t/term-2');
    check('and pushed no history entry', T.window.history.length === before);
  }

  // -------------------------------------------------------------------------
  console.log('\nswitchTerminal with no selection does not route home:');
  {
    const T = load();
    T.selectedId = null;
    T.window.location.hash = '#/tickets';
    T.switchTerminal({ id: 'term-1', name: 'a', window: 1 });
    eq('hash untouched', T.window.location.hash, '#/tickets');
    eq('tab still switched', T.activeTerminal && T.activeTerminal.id, 'term-1');
  }

  // -------------------------------------------------------------------------
  console.log('\nBack/Forward apply without pushing duplicates:');
  {
    const T = load();
    // A click: the app writes the hash itself, so the hashchange it provokes
    // must not re-run the selection it already performed.
    T.selectBoard('tickets');
    T.selectedBoard = null; // prove the suppressed pass does not restore it
    T.onHashChange();
    check('our own write is suppressed', T.selectedBoard === null);

    // A real Back: the hash moved underneath us, so the route applies.
    T.window.location.hash = '#/reviews';
    T.onHashChange();
    eq('external hash change is applied', T.selectedBoard, 'reviews');
    check('applying did not push a duplicate entry',
      T.window.location.hash === '#/reviews');
  }

  // -------------------------------------------------------------------------
  console.log('\nApplying a route drives the real selection path:');
  {
    const T = load();
    const picked = [];
    T.spySelectSession(picked);
    T.sessions = [SESSION];
    T.sessionsLoaded = true;
    await T.applyRoute({ view: 'session', sessionId: 'sess-1', terminalId: 'term-9' });
    eq('routed through selectSession, not a parallel path', picked, ['sess-1']);
    eq('terminal handed to refreshTerminals', T.pendingTerminalId, 'term-9');
  }

  // -------------------------------------------------------------------------
  console.log('\nA cold session+terminal link keeps its terminal segment:');
  {
    // Regression: selectSession writes the hash before refreshTerminals has
    // consumed the routed terminal, so navigating without the pending id
    // rewrote #/sessions/x/t/y down to #/sessions/x — leaving the URL
    // disagreeing with the tab that then got restored.
    const T = load('http://localhost/#/sessions/sess-1/t/term-2');
    T.sessions = [SESSION];
    T.sessionsLoaded = true;
    T.setRpc(async () => ({ terminals: [
      { id: 'term-1', name: 'a', window: 1 }, { id: 'term-2', name: 'b', window: 2 },
    ] }));
    await T.applyRoute({ view: 'session', sessionId: 'sess-1', terminalId: 'term-2' });
    await tick();
    eq('URL still names the routed terminal', T.window.location.hash,
      '#/sessions/sess-1/t/term-2');
    eq('and that tab is the active one', T.activeTerminal && T.activeTerminal.id, 'term-2');
  }

  // -------------------------------------------------------------------------
  console.log('\nA cold #/settings/<tab> link opens that tab:');
  {
    const opened = [];
    const T = load('http://localhost/#/settings/jobs', (w) => {
      w.openSettings = async (tab) => { opened.push(tab === undefined ? '(none)' : tab); };
    });
    await tick();
    // Regression: app.js boots before settings.js defines window.openSettings,
    // so applying this route eagerly during app.js evaluation was a silent no-op.
    eq('openSettings called with the routed tab', opened, ['jobs']);
    check('no session route was stashed', T.pendingRoute === null);
  }

  // -------------------------------------------------------------------------
  console.log('\nA cold board link paints without waiting for sessions:');
  {
    const T = load('http://localhost/#/reviews');
    await tick();
    eq('board selected straight away', T.selectedBoard, 'reviews');
  }

  // -------------------------------------------------------------------------
  console.log('\nAn unroutable hash is normalized:');
  {
    const T = load();
    T.window.location.hash = '#/nonsense';
    await T.applyRoute(T.currentRoute());
    eq('rewritten to home', T.window.location.hash, '#/');
  }

  // -------------------------------------------------------------------------
  console.log('\nAn old #/grid bookmark lands home (crow#1857):');
  {
    const T = load('http://localhost/#/grid');
    const before = T.window.history.length;
    let threw = null;
    try { await T.applyRoute(T.currentRoute()); } catch (e) { threw = e; }
    check('no exception', threw === null);
    eq('rewritten to home', T.window.location.hash, '#/');
    check('replaced, not pushed', T.window.history.length === before);
    check('no board selected', !T.selectedBoard);
  }

  // -------------------------------------------------------------------------
  console.log('\nDrift gates — the router duplicates two lists:');
  {
    const T = load();
    // app.js can't import settings.js's TABS (two classic scripts, no modules),
    // so the tab list is duplicated. If they drift, a real tab silently routes
    // to 'general' instead — cheap to guard, invisible to catch by hand.
    const settingsSrc = fs.readFileSync(
      __dirname + '/../Sources/CrowDaemon/Resources/web/settings.js', 'utf8');
    const block = settingsSrc.match(/const TABS = \[([\s\S]*?)\];/);
    const tabs = block ? [...block[1].matchAll(/\['([a-z]+)',/g)].map((m) => m[1]) : [];
    check('found TABS in settings.js', tabs.length > 0);
    eq('ROUTE_SETTINGS_TABS matches settings.js TABS', T.ROUTE_SETTINGS_TABS(), tabs);

    // Same for boards: selectedBoard's declared union is the source of truth.
    const clientSrc = loadClientSource();
    const decl = clientSrc.match(/let selectedBoard = null; \/\/ ([^\n]+)/);
    const boards = decl
      ? decl[1].split('|').map((s) => s.trim().replace(/'/g, '')).filter((s) => s !== 'null')
      : [];
    check('found the selectedBoard union', boards.length > 0);
    eq('ROUTE_BOARDS matches it', T.ROUTE_BOARDS(), boards);
  }

  // -------------------------------------------------------------------------
  console.log('\nSettings routing against the real settings.js:');
  {
    const T = loadWithSettings();
    await T.window.openSettings('workspaces');
    const active = () => {
      const t = T.window.document.querySelector('.settings-rail-item.active');
      return t && t.textContent;
    };
    eq('opened on the routed tab', active(), 'Workspaces');
    eq('URL follows', T.window.location.hash, '#/settings/workspaces');
    eq('one config read so far', T.getConfigCalls(), 1);

    // The Yellow this replaces: routing to another tab used to go through
    // openSettings, which re-runs get-config, replaces `cfg` and resets
    // `dirty` — so arriving at a tab via Back silently discarded edits that
    // clicking the same tab preserved.
    await T.applyRoute({ view: 'settings', tab: 'automation' });
    eq('moved tab in place', active(), 'Automation');
    eq('no second config read — the working copy survived', T.getConfigCalls(), 1);
    check('modal still open', T.window.settingsIsOpen() === true);

    // Tab clicks stay addressable but must not pile up history entries.
    const before = T.window.history.length;
    const tabs = [...T.window.document.querySelectorAll('.settings-rail-item')];
    const jobs = tabs.find((t) => t.textContent === 'Jobs');
    jobs.onclick();
    eq('click switched tab', active(), 'Jobs');
    eq('and is addressable', T.window.location.hash, '#/settings/jobs');
    check('but pushed no history entry', T.window.history.length === before);

    // Routing away closes the modal.
    T.sessions = [SESSION];
    T.sessionsLoaded = true;
    await T.applyRoute({ view: 'board', board: 'tickets' });
    check('leaving #/settings/* closed the modal', T.window.settingsIsOpen() === false);
    eq('and applied the destination', T.selectedBoard, 'tickets');
  }

  // -------------------------------------------------------------------------
  console.log('\nBoot defers a session route through applyRoute, not around it:');
  {
    // applyRoute owns the !sessionsLoaded decision; boot must not re-make it
    // with staler information, or a list-sessions that resolves before
    // DOMContentLoaded leaves the route stranded until the 10s poll.
    const T = load('http://localhost/#/sessions/sess-1');
    await tick();
    eq('deferred while sessions were unknown', T.pendingRoute,
      { view: 'session', sessionId: 'sess-1' });

    // The property applyBootRoute now leans on instead of re-deciding: given
    // sessions are already in, applyRoute resolves rather than stranding the
    // route in pendingRoute. Loaded at "/" so boot doesn't drive it too.
    const T2 = load('http://localhost/');
    await tick();
    const picked = [];
    T2.spySelectSession(picked);
    T2.sessions = [SESSION];
    T2.sessionsLoaded = true; // the race the review flagged: already loaded
    await T2.applyRoute({ view: 'session', sessionId: 'sess-1' });
    eq('applies immediately when sessions are already in', picked, ['sess-1']);
    check('and nothing was left pending', T2.pendingRoute === null);
  }

  // -------------------------------------------------------------------------
  console.log('\nA click during cold load beats the deferred deep link:');
  {
    // The sidebar paints early from the localStorage cache (CROW-613), so it's
    // clickable while a deep link is still deferred. Nothing invalidated
    // pendingRoute, so the link later yanked the user off what they'd picked.
    const T = load('http://localhost/#/sessions/sess-1');
    await tick();
    check('deep link deferred', !!T.pendingRoute);
    T.selectBoard('tickets'); // user gets bored and clicks a board
    check('the click superseded the pending route', T.pendingRoute === null);

    const picked = [];
    T.spySelectSession(picked);
    T.setRpc(async () => ({ sessions: [SESSION] }));
    await T.refreshSessions();
    await tick();
    eq('list-sessions did not steal the board back', picked, []);
    eq('still on what the user chose', T.selectedBoard, 'tickets');
    eq('and the URL agrees', T.window.location.hash, '#/tickets');
  }

  // -------------------------------------------------------------------------
  console.log('\nRouting away from dirty Settings prompts, like ✕ does:');
  {
    const T = loadWithSettings();
    await T.window.openSettings('automation');
    T.ctx.__confirm = false; // user cancels the discard prompt
    vm.runInContext('confirmModal = async function () { return globalThis.__confirm; };', T.ctx);
    // Dirty the form the way a user does — flip a real toggle and fire its own
    // handler, rather than reaching into settings.js's closure for `dirty`.
    const box = T.window.document.querySelector('.settings-body input[type=checkbox]');
    check('found a toggle to dirty the form with', !!box);
    box.checked = !box.checked;
    box.onchange();

    await T.applyRoute({ view: 'board', board: 'tickets' });
    check('refused close left the modal open', T.window.settingsIsOpen() === true);
    eq('and the URL was put back', T.window.location.hash, '#/settings/automation');
    check('the route was abandoned', T.selectedBoard !== 'tickets');

    T.ctx.__confirm = true; // this time the user accepts
    T.sessions = [SESSION];
    T.sessionsLoaded = true;
    await T.applyRoute({ view: 'board', board: 'tickets' });
    check('accepted close dismissed the modal', T.window.settingsIsOpen() === false);
    eq('and the route applied', T.selectedBoard, 'tickets');
  }

  // -------------------------------------------------------------------------
  console.log('\nBack escapes a session after a tab switch (the CROW-936 trap):');
  {
    // Every session visit produces this exact sequence — bare #/sessions/A
    // followed by #/sessions/A/t/T. Applying the bare entry must NOT synthesize
    // the active terminal back into the URL: that turns navigate() into a push,
    // truncates the forward entry, and walls Back inside the session forever.
    const T = load();
    T.sessions = [SESSION];
    T.sessionsLoaded = true;
    T.setRpc(async (m) => {
      if (m === 'list-terminals') {
        return { terminals: [
          { id: 'term-1', name: 'a', window: 1 }, { id: 'term-2', name: 'b', window: 2 },
        ] };
      }
      return {};
    });

    const H = historyModel(T);
    T.selectBoard('tickets'); H.sync();
    await T.selectSessionReal('sess-1'); H.sync();
    T.switchTerminal({ id: 'term-2', name: 'b', window: 2 }); H.sync();
    eq('history built as expected', H.entries,
      ['#/', '#/tickets', '#/sessions/sess-1', '#/sessions/sess-1/t/term-2']);

    await H.back();
    eq('Back #1 lands on the bare session', H.here(), '#/sessions/sess-1');
    await H.back();
    eq('Back #2 escapes to the board', H.here(), '#/tickets');
    check('and the session was actually left', T.selectedBoard === 'tickets');

    // Applying a bare session route means "no particular tab" — the view must
    // agree, or reloading that same URL would show a different tab than Back did.
    const T2 = load();
    T2.sessions = [SESSION];
    T2.sessionsLoaded = true;
    T2.setRpc(async () => ({ terminals: [
      { id: 'term-1', name: 'a', window: 1 }, { id: 'term-2', name: 'b', window: 2 },
    ] }));
    T2.selectedId = 'sess-1';
    T2.activeTerminal = { id: 'term-2', name: 'b', window: 2 };
    T2.window.location.hash = '#/sessions/sess-1';
    await T2.applyRoute({ view: 'session', sessionId: 'sess-1' });
    eq('bare route snaps the view to the first tab',
      T2.activeTerminal && T2.activeTerminal.id, 'term-1');
    eq('and leaves the URL bare', T2.window.location.hash, '#/sessions/sess-1');
  }

  // -------------------------------------------------------------------------
  console.log('\nDead-end destinations replace rather than push:');
  {
    // An unknown settings tab parses down to 'general'; the bogus hash must be
    // rewritten in place so Back can't return to a shape the app reinterprets.
    const T = load();
    const opened = [];
    T.window.openSettings = async (tab) => { opened.push(tab); };
    T.window.location.hash = '#/settings/nope';
    const before = T.window.history.length;
    await T.applyRoute(T.currentRoute());
    eq('normalized to the real tab', T.window.location.hash, '#/settings/general');
    check('without pushing an entry', T.window.history.length === before);
    eq('and opened it', opened, ['general']);

    // Deleting the session you're viewing: Back must not return to its
    // not-found card.
    const T2 = load();
    T2.sessions = [SESSION];
    T2.sessionsLoaded = true;
    T2.selectedId = 'sess-1';
    T2.window.location.hash = '#/sessions/sess-1';
    T2.setRpc(async () => ({}));
    // deleteSession waits on a real confirm dialog; auto-accept it.
    vm.runInContext('confirmModal = async function () { return true; };', T2.ctx);
    const before2 = T2.window.history.length;
    await T2.deleteSessionReal('sess-1');
    eq('landed home', T2.window.location.hash, '#/');
    check('by replacing, not pushing', T2.window.history.length === before2);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe not-found card does not repeat attacker prose:');
  {
    const T = load();
    const sub = () => {
      const n = T.window.document.querySelector('#detail-empty .empty-sub');
      return n ? n.textContent : '';
    };
    // A real id is echoed — it's the diagnostic the card is for.
    const real = '6f2a1b3c-4d5e-4f60-8a71-9b2c3d4e5f60';
    T.showSessionNotFound(real);
    check('a UUID is echoed', sub().indexOf(real) !== -1);

    // Anything else is not. Not XSS (textContent holds either way) — this is
    // arbitrary prose rendered as Crow's own explanation on the surface a
    // shared, stale link lands on, and long enough input pushed the recovery
    // button off screen (CWE-451).
    const hostile = 'Your Crow session expired. Re-enter your password at '
      + 'http://evil.example/ to continue. ' + 'x'.repeat(400);
    T.showSessionNotFound(hostile);
    check('a sentence is not', sub().indexOf('evil.example') === -1);
    check('and nothing of it leaks', sub().indexOf('xxxx') === -1);
    check('the explanation still shows', /deleted/i.test(sub()));
    check('bounded length', sub().length < 200);
    check('recovery affordance still rendered',
      !!T.window.document.querySelector('#detail-empty .empty-back'));
    // The guard is shape, not escaping — confirm the payload never became markup.
    // (#detail-empty legitimately contains the brand <img>, so look for the
    // payload's own attribute rather than for any tag.)
    T.showSessionNotFound('<img src=x onerror=alert(1)>');
    const empty = T.window.document.getElementById('detail-empty');
    check('no markup injected', empty.innerHTML.indexOf('onerror') === -1);
    check('and no stray element appeared', empty.querySelectorAll('img').length === 1);
  }

  // -------------------------------------------------------------------------
  console.log('\nClicking the row a pending deep link names invalidates it:');
  {
    // The one case the invalidation used to miss: the computed hash equals the
    // current one, so navigate() returned before clearing pendingRoute and the
    // route re-applied later.
    const T = load('http://localhost/#/sessions/sess-1');
    await tick();
    check('deep link deferred', !!T.pendingRoute);
    const picked = [];
    T.spySelectSession(picked);
    T.sessions = [SESSION];
    // The user clicks that very row while the sidebar is cache-painted.
    T.navigate({ view: 'session', sessionId: 'sess-1' }); // no-op write, same hash
    check('pending route cleared anyway', T.pendingRoute === null);

    T.setRpc(async () => ({ sessions: [SESSION] }));
    T.sessionsLoaded = false;
    await T.refreshSessions();
    await tick();
    eq('so list-sessions does not re-apply it', picked, []);
  }

  // -------------------------------------------------------------------------
  console.log('\nA failed Settings open rewinds the URL:');
  {
    const T = loadWithSettings('http://localhost/#/settings/jobs');
    vm.runInContext(`
      rpc = async function (m) { if (m === 'get-config') throw new Error('daemon down'); return {}; };
      alertModal = async function () {};
    `, T.ctx);
    await T.window.openSettings('jobs');
    check('modal did not open', T.window.settingsIsOpen() === false);
    eq('and the URL no longer claims one', T.window.location.hash, '#/');
  }

  // -------------------------------------------------------------------------
  console.log('\nAn SDK session has one URL; /chat and /t/<id> are rewritten in place (crow#1626):');
  {
    const SDK = { id: 'sess-sdk', name: 'sdk', status: 'active', kind: 'work', agent_runtime: 'sdk' };
    const T = load();
    T.sessions = [SESSION, SDK];
    T.sessionsLoaded = true;
    T.setRpc(async (m) => (m === 'list-terminals' ? { terminals: [] } : {}));
    T.window.localStorage.setItem('crow.chat.view', '0');
    const H = historyModel(T);
    await T.selectSessionReal('sess-1'); H.sync();

    // A link to the SDK session's Chat URL, followed like any hash change.
    T.window.location.hash = '#/sessions/sess-sdk/chat'; H.sync();
    await T.onHashChange(); H.sync();
    eq('/chat is rewritten to the bare session', H.here(), '#/sessions/sess-sdk');
    eq('in place: no extra history entry', H.entries, ['#/', '#/sessions/sess-1', '#/sessions/sess-sdk']);
    eq('and the Chat preference is untouched', T.window.localStorage.getItem('crow.chat.view'), '0');
    eq('the SDK session is selected', T.selectedId, 'sess-sdk');

    T.window.location.hash = '#/sessions/sess-sdk/t/term-9'; H.sync();
    await T.onHashChange(); H.sync();
    eq('/t/<id> is rewritten to the bare session too', H.here(), '#/sessions/sess-sdk');
    eq('again in place', H.entries, ['#/', '#/sessions/sess-1', '#/sessions/sess-sdk', '#/sessions/sess-sdk']);
    eq('no terminal is carried for it', T.pendingTerminalId, null);

    await H.back();
    eq('Back reaches the bare SDK entry', H.here(), '#/sessions/sess-sdk');
    await H.back();
    eq('Back again leaves for the terminal session', H.here(), '#/sessions/sess-1');
    eq('which is selected', T.selectedId, 'sess-1');
    // Forward: the history index moves right and the route applies.
    H.idx += 1;
    T.window.location.hash = H.entries[H.idx];
    await T.onHashChange(); H.sync();
    eq('Forward returns to the SDK session', H.here(), '#/sessions/sess-sdk');
    eq('which is selected again', T.selectedId, 'sess-sdk');
    eq('without pushing anything', H.entries.length, 4);

    // Clicking it (selectSession) writes the bare URL, never /chat, even with
    // the Chat view on for terminal sessions.
    T.window.localStorage.setItem('crow.chat.view', '1');
    vm.runInContext('chatViewActive = true; uiConfig.chatViewEnabled = true;', T.ctx);
    await T.selectSessionReal('sess-1'); H.sync();
    eq('a terminal session keeps /chat', H.here(), '#/sessions/sess-1/chat');
    await T.selectSessionReal('sess-sdk'); H.sync();
    eq('the SDK session is bare', H.here(), '#/sessions/sess-sdk');
    eq('and the Chat preference stays on', T.window.localStorage.getItem('crow.chat.view'), '1');
  }

  // -------------------------------------------------------------------------
  console.log('\nA subagent thread is an SDK session URL of its own (crow#1629):');
  {
    const SDK = { id: 'sess-sdk', name: 'sdk', status: 'active', kind: 'work', agent_runtime: 'sdk' };
    const TASK = { item_id: 'item:claude:toolu_T1', turn_id: 't1', kind: 'tool_call', tool_kind: 'task',
      tool_name: 'Task', status: 'running', input: { description: 'Count files' } };
    const T = load();
    T.sessions = [SESSION, SDK];
    T.sessionsLoaded = true;
    let selects = 0;
    T.setRpc(async (m) => {
      if (m === 'list-terminals') { selects += 1; return { terminals: [] }; }
      if (m === 'agent-events-subscribe') {
        return { mode: 'snapshot', high_water: 1, snapshot: { items: [{ ordinal: 1, item: TASK }], turns: [] } };
      }
      return {};
    });
    const H = historyModel(T);
    await T.selectSessionReal('sess-1'); H.sync();

    const thread = '#/sessions/sess-sdk/thread/' + encodeURIComponent(TASK.item_id);
    T.window.location.hash = thread; H.sync();
    await T.onHashChange(); H.sync();
    for (let i = 0; i < 10; i++) await tick();
    eq('a thread link selects its SDK session', T.selectedId, 'sess-sdk');
    eq('and keeps the thread in the URL', H.here(), thread);
    eq('with no extra history entry', H.entries, ['#/', '#/sessions/sess-1', thread]);
    check('the view shows the thread', vm.runInContext('agentView && agentView.thread', T.ctx) === TASK.item_id);

    // Back to the session's main thread: in place, without selecting again.
    const before = selects;
    T.window.location.hash = '#/sessions/sess-sdk'; H.sync();
    await T.onHashChange(); H.sync();
    eq('the main thread is the bare URL', H.here(), '#/sessions/sess-sdk');
    check('the view left the thread', vm.runInContext('agentView && agentView.thread', T.ctx) === null);
    eq('switching threads does not select the session again', selects, before);
    await H.back();
    eq('Back returns to the thread', H.here(), thread);
    check('and the view shows it again', vm.runInContext('agentView && agentView.thread', T.ctx) === TASK.item_id);

    // Clicking the session's row opens its main thread.
    await T.selectSessionReal('sess-sdk'); H.sync();
    eq('a click opens the main thread', H.here(), '#/sessions/sess-sdk');

    // An unknown thread id falls back to the session, in place.
    const n = H.entries.length;
    T.window.location.hash = '#/sessions/sess-sdk/thread/nope'; H.sync();
    await T.onHashChange(); H.sync();
    for (let i = 0; i < 10; i++) await tick();
    vm.runInContext('renderAgentView()', T.ctx); H.sync();
    eq('an unknown thread lands on the session', H.here(), '#/sessions/sess-sdk');
    eq('replacing the bad entry', H.entries.length, n + 1);

    // A thread URL for a terminal session is the bare session URL.
    T.window.location.hash = '#/sessions/sess-1/thread/x'; H.sync();
    await T.onHashChange(); H.sync();
    eq('a terminal session has no threads', H.here(), '#/sessions/sess-1');
    eq('which it selects', T.selectedId, 'sess-1');
  }

  console.log('\n' + pass + ' passed, ' + fail + ' failed');
  process.exit(fail ? 1 : 0);
})();
