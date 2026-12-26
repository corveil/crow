const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// crow#1805: while deterministic dispatch is on, the primary Manager is
// locked. Its pill (and any selectSession of it) opens the read-only dispatch
// log from `list-dispatch-log`, newest first, never its terminal. With the
// flag off it opens the terminal as before.

const PRIMARY = '00000000-0000-0000-0000-000000000000';

const epilogue = `
;globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  setSessions(list) { sessions = list; },
  loadUIConfig: () => loadUIConfig(),
  selectSession: (id) => selectSession(id),
  locked: (id) => primaryManagerLocked(id),
  renderSidebar: () => renderSidebar(),
  get selectedBoard() { return selectedBoard; },
  get selectedId() { return selectedId; },
  set selectedId(v) { selectedId = v; },
};
`;

const MARKUP = `<!doctype html><html><body>
  <div id="app">
    <aside id="sidebar"></aside>
    <main id="detail">
      <header id="detail-header"></header>
      <div id="tabbar"></div>
      <div id="terminal-wrap"><div id="terminal"></div></div>
      <div id="board"></div>
      <div id="detail-empty"><div class="empty-msg"></div></div>
    </main>
  </div>
  <div id="statusbar"></div>
</body></html>`;

let pass = 0;
let fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name); }
};

const ENTRIES = [
  {
    id: 'e2', at: '2026-12-20T18:00:00Z', url: 'https://github.com/corveil/crow/issues/2', origin: 'crow:auto',
    explore: false, status: 'error', session_id: null, session_name: null, step: 'resolve_workspace',
    message: 'No workspace claims corveil/crow', fallback_session_id: '11111111-1111-1111-1111-111111111111',
    fallback_session_name: 'crow #2 fallback', no_fallback_reason: null,
  },
  {
    id: 'e1', at: '2026-12-20T17:00:00Z', url: 'https://github.com/corveil/crow/issues/1', origin: 'board',
    explore: true, status: 'ok', session_id: '22222222-2222-2222-2222-222222222222', session_name: 'crow-1-fix',
    step: null, message: null, fallback_session_id: null, cloned_path: '/dev/Corveil/crow',
  },
];

function load(flag) {
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 0;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.fetch = () => Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) });
  window.HTMLElement.prototype.scrollIntoView = function () {};
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  const ctx = dom.getInternalVMContext();
  try {
    vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' });
  } catch (e) {
    console.log('[load warn]', e.message);
  }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  const calls = [];
  T.setRpc((method) => {
    calls.push(method);
    if (method === 'get-config') {
      return Promise.resolve({ config: JSON.stringify({ deterministicDispatch: { enabled: flag } }), dev_root: '/dev' });
    }
    if (method === 'list-dispatch-log') {
      return Promise.resolve({
        entries: ENTRIES, locked: flag, capacity: 200, flag: 'deterministicDispatch.enabled',
        turn_off: 'crow automation set --deterministic-dispatch false, or Settings → Experimental',
      });
    }
    if (method === 'list-terminals') return Promise.resolve({ terminals: [] });
    return Promise.resolve({});
  });
  T.setSessions([
    { id: PRIMARY, name: 'Manager', kind: 'manager', status: 'active', is_primary_manager: true },
    { id: '22222222-2222-2222-2222-222222222222', name: 'crow-1-fix', kind: 'work', status: 'active' },
  ]);
  return { T, doc: window.document, window, calls };
}

const settle = async () => { for (let i = 0; i < 5; i++) await new Promise((r) => setImmediate(r)); };

(async () => {
  console.log('Flag on: the primary Manager opens the dispatch log');
  {
    const { T, doc, window, calls } = load(true);
    await T.loadUIConfig();
    check('the primary reads as locked', T.locked(PRIMARY) === true);
    check('another session does not', T.locked('22222222-2222-2222-2222-222222222222') === false);
    try { await T.selectSession(PRIMARY); } catch (e) { console.log('[select warn]', e.message); }
    await settle();
    check('selecting the primary opens the dispatch-log board', T.selectedBoard === 'dispatch-log');
    check('the primary is not the selected session', T.selectedId !== PRIMARY);
    check('the route is #/dispatch-log', window.location.hash === '#/dispatch-log');
    check('it reads list-dispatch-log', calls.includes('list-dispatch-log'));
    check('it never lists the primary terminals', !calls.includes('list-terminals'));
    const board = doc.getElementById('board');
    const text = board.textContent;
    check('the note says the flag is on and names it', /Deterministic dispatch is on \(deterministicDispatch\.enabled\)/.test(text));
    check('the note says where to turn it off', /crow automation set --deterministic-dispatch false/.test(text) && /Settings → Experimental/.test(text));
    const rows = board.querySelectorAll('.dispatch-entry');
    check('one row per entry', rows.length === 2);
    check('newest first, as served', rows[0] && rows[0].dataset.entryId === 'e2');
    check('the failure shows its step', rows[0] && /Step: resolve_workspace/.test(rows[0].textContent));
    check('the failure shows its origin', rows[0] && /crow:auto/.test(rows[0].textContent));
    const fb = rows[0] && rows[0].querySelector('.dispatch-fallback a');
    check('the failure links its fallback Manager by name', !!fb && fb.getAttribute('href') === '#/sessions/11111111-1111-1111-1111-111111111111' && fb.textContent === 'crow #2 fallback');
    const link = rows[1] && rows[1].querySelector('.dispatch-session-link');
    check('the success links its session', !!link && link.getAttribute('href') === '#/sessions/22222222-2222-2222-2222-222222222222' && link.textContent === 'crow-1-fix');
    check('the success shows origin and explore', rows[1] && /Board · explore/.test(rows[1].textContent));
    check('a clone it made is shown', rows[1] && /Cloned the repo into \/dev\/Corveil\/crow/.test(rows[1].textContent));
    check('no clone line without one', rows[0] && !/Cloned the repo/.test(rows[0].textContent));
    const url = rows[1] && rows[1].querySelector('a.dispatch-url');
    check('the URL is a link', !!url && url.getAttribute('href') === 'https://github.com/corveil/crow/issues/1');
    T.renderSidebar();
    const pill = Array.from(doc.querySelectorAll('.nav-pill')).find((p) => /Manager/.test(p.textContent));
    check('the Manager pill is active on the dispatch log', !!pill && pill.classList.contains('active'));
  }

  console.log('Flag off: the primary Manager opens its terminal');
  {
    const { T, window, calls } = load(false);
    await T.loadUIConfig();
    check('the primary is not locked', T.locked(PRIMARY) === false);
    try { await T.selectSession(PRIMARY); } catch (e) { console.log('[select warn]', e.message); }
    await settle();
    check('selecting the primary selects it', T.selectedId === PRIMARY);
    check('no dispatch-log board', T.selectedBoard !== 'dispatch-log');
    // jsdom has no xterm FitAddon, so the terminal itself never mounts here;
    // the session route is what selectSession sets before it.
    check('the route is the primary session', window.location.hash.startsWith('#/sessions/' + PRIMARY));
    check('the dispatch log is not read', !calls.includes('list-dispatch-log'));
  }

  console.log('The flag turns on while the primary is open');
  {
    const { T } = load(true);
    T.selectedId = PRIMARY;
    await T.loadUIConfig();
    await settle();
    check('the view moves to the dispatch log', T.selectedBoard === 'dispatch-log');
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
