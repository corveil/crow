const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');
const { withNeeds } = require('./needs-fixture');

// crow#1987: one way to finish a session and one to set it aside, the same two
// in the row's menu and the header (session-menu.js, session-header.js).
//   - the menu's items for each kind and state, Rename on every one;
//   - Copy session ID on every one, after the links;
//   - Finish asks whether to close the issue too only when there is an open one;
//   - Reopen, Unsnooze and Delete show where they apply;
//   - the header's buttons are the menu's first items.
const epilogue = `
;globalThis.__t = {
  menu(s){ return sessionMenuItems(s); },
  header(s){ sessions = [s]; selectedId = s.id; renderHeader(s);
    return [...document.querySelectorAll('#detail-header button')]; },
  set rpc(v){ rpc = v; },
  set sessions(v){ sessions = v; },
  stub(){ refreshSessions = async () => {}; refreshLive = async () => {}; },
};
`;
const dom = new JSDOM(`<!doctype html><html><body><div id="app"></div><div id="sidebar"></div>
  <header id="detail-header"></header><div id="tabbar"></div><div id="board"></div></body></html>`,
{ runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.requestAnimationFrame = () => 0;
window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
function eq(name, got, want) {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) console.log('    got ' + JSON.stringify(got) + ' want ' + JSON.stringify(want));
  check(name, ok);
}
async function settle() { for (let i = 0; i < 12; i++) await new Promise((r) => setImmediate(r)); }

const ISSUE = { ticket_url: 'https://github.com/acme/api/issues/9', ticket_badge: 'Issue #9', provider: 'github',
  ticket_state: 'open' };
function session(extra) {
  return withNeeds(Object.assign({ id: 'S', name: 'retry-backoff', status: 'active', kind: 'work',
    agent_kind: 'claude-code', agent_runtime: 'terminal', worktree_path: '/wt', links: [] }, extra || {}));
}
const labels = (s) => T.menu(s).filter((i) => !i.sep).map((i) => i.label);
const item = (s, label) => T.menu(s).find((i) => i.label === label);
const ACTIONS = ['Finish', 'Reopen', 'Snooze…', 'Unsnooze', 'Rename…', 'Rename', 'Delete…', 'Delete'];
const state = (s) => labels(s).filter((l) => ACTIONS.includes(l)).map((l) => l.replace('…', ''));

(async () => {
  T.stub();
  const calls = [];
  T.rpc = async (method, params) => { calls.push([method, params.session_id]); return {}; };

  console.log('The menu: one way to finish, one to set aside');
  const FAR = '9999-12-31T23:59:59.000Z';
  const cases = [
    ['an open session', session(), ['Finish', 'Snooze', 'Rename']],
    ['one in review', session({ status: 'inReview' }), ['Finish', 'Snooze', 'Rename']],
    ['a job', session({ kind: 'job' }), ['Finish', 'Snooze', 'Rename']],
    ['a review', session({ kind: 'review' }), ['Finish', 'Snooze', 'Rename']],
    ['a snoozed one', session({ snoozed_until: FAR }), ['Finish', 'Unsnooze', 'Rename']],
    ['a finished one', session({ status: 'completed' }), ['Reopen', 'Rename', 'Delete']],
    ['a review with no verdict', session({ kind: 'review', status: 'completed', review_failure: 'it stopped' }),
      ['Finish', 'Rename', 'Delete']],
    ['an extra Manager', session({ kind: 'manager' }), ['Snooze', 'Rename', 'Delete']],
  ];
  for (const [what, s, want] of cases) eq(what, [...state(s)].sort(), [...want].sort());
  for (const [what, s] of cases) {
    check(what + ' has no older word for it', !labels(s).some((l) => /mark (as )?(completed|done|issue)|move to active|pause/i.test(l)));
  }

  console.log('\nCopy session ID');
  const copied = [];
  Object.defineProperty(window.navigator, 'clipboard',
    { configurable: true, value: { writeText: async (text) => { copied.push(text); } } });
  for (const [what, row] of cases) {
    const it = item(row, 'Copy session ID');
    check(what + ' has it', !!it);
    if (it) it.action();
    eq('…and it copies the id', copied.splice(0), ['S']);
  }
  eq('it follows the links', labels(session(Object.assign({}, ISSUE,
    { links: [{ type: 'pr', url: 'https://github.com/acme/api/pull/10' }] }))).slice(0, 3),
  ['Copy issue link', 'Copy PR link', 'Copy session ID']);

  console.log('\nFinish');
  const s = session();
  item(s, 'Finish').action();
  await settle();
  check('with no issue it finishes at once', !window.document.querySelector('.finish-dialog'));
  eq('…through complete-session', calls.splice(0), [['complete-session', 'S']]);

  const withIssue = session(ISSUE);
  T.sessions = [withIssue];
  const press = (text) => [...window.document.querySelectorAll('button')].filter((b) => b.textContent === text).pop().click();
  for (const [tick, method] of [[false, 'complete-session'], [true, 'mark-issue-done']]) {
    item(withIssue, 'Finish').action();
    await settle();
    const box = window.document.querySelector('.finish-close-ticket');
    check('an open issue: it asks, naming it', !!box && / Close Issue #9 too/.test(box.textContent));
    const cb = box.querySelector('input');
    check('…and the box starts unticked', !cb.checked);
    cb.checked = tick;
    press('Finish');
    await settle();
    eq(tick ? 'ticked, it closes the issue too' : 'left, the issue stays open', calls.splice(0), [[method, 'S']]);
  }
  item(withIssue, 'Finish').action();
  await settle();
  press('Cancel');
  await settle();
  eq('cancelled, nothing is sent', calls.splice(0), []);
  const closed = session(Object.assign({}, ISSUE, { ticket_state: 'closed' }));
  T.sessions = [closed];
  item(closed, 'Finish').action();
  await settle();
  check('a closed issue is not asked about', !window.document.querySelector('.finish-dialog'));
  calls.splice(0);
  item(session({ status: 'completed' }), 'Reopen').action();
  await settle();
  eq('Reopen sets it active', calls.splice(0), [['set-session-active', 'S']]);

  console.log('\nThe header has the same two');
  const words = (row) => T.header(row).map((b) => (b.textContent.trim() || b.title || b.getAttribute('aria-label') || '').replace('…', ''))
    .filter((w) => ['Finish', 'Reopen', 'Snooze', 'Unsnooze', 'Delete'].includes(w));
  eq('open: Finish and Snooze', words(session(ISSUE)), ['Finish', 'Snooze']);
  eq('snoozed: Finish and Unsnooze', words(session({ snoozed_until: FAR })), ['Finish', 'Unsnooze']);
  eq('finished: Reopen and Delete', words(session({ status: 'completed' })), ['Reopen', 'Delete']);

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
