const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// The Manager as a list of what is open (manager-list.js), while the
// `manager.openList` trial flag is on. Off, the pill opens the conversation.

const PRIMARY = '00000000-0000-0000-0000-000000000000';
const FALLBACK = '11111111-1111-1111-1111-111111111111';
const id = (n) => String(n).repeat(8) + '-0000-0000-0000-000000000000';
const issue = (n) => 'https://github.com/acme/api/issues/' + n;
const ago = (days) => new Date(Date.now() - days * 86400000).toISOString();

const epilogue = `
;ensureTerminal = () => {}; // no xterm in jsdom
globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  refreshSessions: () => refreshSessions(),
  refreshLive: () => refreshLive(),
  refreshBoard: (key) => refreshBoard(key),
  selectBoard: (key) => selectBoard(key),
  failed: (entries, list) => openFailedStarts(entries, list, Date.now()),
  get selectedBoard() { return selectedBoard; },
  get selectedId() { return selectedId; },
};
`;

const MARKUP = `<!doctype html><html><body>
  <div id="app"><aside id="sidebar"></aside><main id="detail">
    <header id="detail-header"></header><div id="tabbar"></div>
    <div id="terminal-wrap"><div id="terminal"></div></div>
    <div id="board"></div><div id="detail-empty"><div class="empty-msg"></div></div>
  </main></div><div id="statusbar"></div>
</body></html>`;

let pass = 0;
let fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name); }
};

const SESSIONS = [
  { id: PRIMARY, name: 'Manager', kind: 'manager', status: 'active', is_primary_manager: true },
  { id: id(2), name: 'api-2-idle', kind: 'work', status: 'active', repo: 'acme/api', ticket_title: 'Fix it',
    ticket_badge: '#2', ticket_url: issue(2), links: [{ type: 'pr', label: 'PR #20', url: 'https://github.com/acme/api/pull/20' }] },
  { id: id(3), name: 'api-3-asks', kind: 'work', status: 'active',
    needs_you: [{ kind: 'merge_blocked', message: 'The merge is blocked' }] },
  { id: id(4), name: 'api-4-later', kind: 'work', status: 'active', snoozed_until: '2099-01-01T00:00:00Z' },
  { id: id(5), name: 'api-5-done', kind: 'work', status: 'completed' },
  { id: FALLBACK, name: 'setup api-6', kind: 'manager', status: 'active' },
];
const failure = (n, more) => Object.assign({
  id: 'e' + n, at: ago(1), url: issue(n), origin: 'board', explore: false, status: 'error',
  step: 'create_worktree', message: 'git said no', fallback_session_id: null, no_fallback_reason: null,
}, more);
const ENTRIES = [failure(6, { fallback_session_id: FALLBACK, fallback_session_name: 'setup api-6' })];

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
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (x) => realGet(x) || window.document.createElement('div');
  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  const state = { sessions: SESSIONS, entries: ENTRIES, flag };
  T.setRpc((method) => Promise.resolve(
    method === 'list-sessions' ? { sessions: state.sessions, flags: { 'manager.openList': state.flag } }
      : method === 'list-sessions-live' ? { sessions: {} }
      : method === 'list-dispatch-log' ? { entries: state.entries, capacity: 200 }
      : method === 'list-terminals' ? { terminals: [] }
      : method === 'get-config' ? { config: '{}', dev_root: '/dev' } : {}));
  return { T, window, state, doc: window.document };
}
const settle = async () => { for (let i = 0; i < 8; i++) await new Promise((r) => setImmediate(r)); };
const pill = (doc) => [...doc.querySelectorAll('.nav-pill')].find((p) => p.textContent.includes('Manager'));
const titles = (doc) => [...doc.querySelectorAll('#board .group-head')].map((h) => h.textContent).join(' | ');
const button = (doc, text) => [...doc.querySelectorAll('#board .action-btn')].find((b) => b.textContent === text);

(async () => {
  console.log('Flag off: the pill opens the conversation');
  {
    const { T, doc } = load(false);
    await T.refreshSessions();
    pill(doc).click();
    await settle();
    check('the primary Manager is open', T.selectedId === PRIMARY && T.selectedBoard === null);
  }

  console.log('Flag on: the pill opens the list');
  {
    const { T, doc, window, state } = load(true);
    await T.refreshSessions();
    pill(doc).click();
    await settle();
    const board = doc.getElementById('board');
    check('it is a page of its own', T.selectedBoard === 'manager' && window.location.hash === '#/manager');
    check('the pill reads as selected', pill(doc).classList.contains('active'));
    check('failures first, then the open sessions by heading',
      titles(doc) === 'Failed starts1 | Needs you1 | Working2 | Later1');
    check('a finished session is not listed', !board.textContent.includes('api-5-done'));
    check('nor is the primary itself', !board.querySelector('.manager-list-row[data-session-id="' + PRIMARY + '"]'));
    check('the failure links the session finishing it',
      board.querySelector('.dispatch-fallback a').getAttribute('href') === '#/sessions/' + FALLBACK);
    check('a row says what it needs', board.textContent.includes('The merge is blocked'));
    check('a row links its PR and ticket', !!board.querySelector('a[href$="/pull/20"]')
      && !!board.querySelector('a[href="' + issue(2) + '"]'));

    const kept = board.querySelector('.manager-list-row');
    await T.refreshSessions();
    check('an unchanged poll leaves the page alone', board.querySelector('.manager-list-row') === kept);
    board.scrollTop = 40;
    state.sessions = SESSIONS.filter((s) => s.id !== id(3));
    await T.refreshSessions();
    check('a session that went leaves the list', titles(doc) === 'Failed starts1 | Working2 | Later1');
    check('and the scroll position stays', board.scrollTop === 40);
    state.sessions = state.sessions.map((s) => (s.id === FALLBACK ? Object.assign({}, s, { status: 'completed' }) : s));
    await T.refreshSessions();
    check('a failure goes when its session is finished', titles(doc) === 'Working1 | Later1');

    button(doc, 'Open conversation').click();
    await settle();
    check('the conversation is one click away', T.selectedId === PRIMARY && T.selectedBoard === null);
  }

  console.log('An empty list');
  {
    const { T, doc, state } = load(true);
    state.sessions = SESSIONS.slice(0, 1);
    state.entries = [];
    await T.refreshSessions();
    T.selectBoard('manager');
    await settle();
    check('it says so', doc.getElementById('board').textContent.includes('Nothing is open.'));
  }

  console.log('Which failures are open');
  {
    const { T } = load(true);
    const count = (entries) => T.failed(entries, SESSIONS).length;
    check('a later start that worked clears it', count([failure(9, { status: 'ok' }), failure(9)]) === 0);
    check('an explore start does not clear a work start',
      count([failure(9, { status: 'ok', explore: true }), failure(9)]) === 1);
    check('a link that failed twice is listed once', count([failure(9), failure(9)]) === 1);
    check('one whose Manager was deleted is not listed', count([failure(9, { fallback_session_id: id(9) })]) === 0);
    check('one no session took on is listed', count([failure(9)]) === 1);
    check('for a week', count([failure(9, { at: ago(8) })]) === 0);
    check('a ticket that already has its session did not fail', count([failure(2, { step: 'resolve_names' })]) === 0);
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
