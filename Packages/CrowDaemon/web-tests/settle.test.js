const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// crow#1827: settling a session in the web UI, behind the threads.settle
// trial flag. Runs the real client scripts under jsdom against a stubbed rpc:
//   - with the flag off the sidebar, rows and menu are as they were, even for
//     a row that carries `settled_at`;
//   - with it on, a settled open session leaves its section (an extra Manager
//     leaves the top) for a Settled section above Completed, folded by
//     default and remembered per browser; a completed or archived row keeps
//     its own section; the primary Manager and jobs are never offered Settle;
//   - the row's Settle button calls settle-session, moves the row at once and
//     shows a 5 s Undo toast; Undo calls unsettle-session and the row is back;
//   - the menu offers Settle or Unsettle, and the auto-settle opt-out;
//   - the switcher lists a settled extra Manager once, with its section.
const epilogue = `
;globalThis.__t = {
  groupSessions(list){ return groupSessions(list); },
  render(list){ sessions = list; sessionsLoaded = true; selectionMode = false; lastSidebarSig = null; renderSidebar(); },
  menuItems(s){ return sessionMenuItems(s); },
  switcher(list){ return switcherSidebarOrdered(list, {
    managers: true, jobs: true, reviews: true, active: true, paused: true,
    in_review: true, completed: true, archived: true }); },
  get sessions(){ return sessions; },
  set rpc(v){ rpc = v; },
  set settle(v){ threadsSettleOn = v; },
  get settle(){ return threadsSettleOn; },
  get settledExpanded(){ return settledExpanded; },
  setSettledExpanded(v){ setSettledExpanded(v); },
  refreshSessions(){ return refreshSessions(); },
  SETTLED_EXPANDED_KEY,
  SETTLE_UNDO_MS,
};
`;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="app"></div>
     <div id="sidebar"></div>
     <header id="detail-header"></header>
     <div id="tabbar"></div>
     <div id="board"></div>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.setInterval = () => 0;
// Recorded, fired by hand: the toast's 5 s timer.
let timeouts = [];
window.setTimeout = (fn, ms) => { timeouts.push({ fn, ms, cleared: false }); return timeouts.length; };
window.clearTimeout = (id) => { if (timeouts[id - 1]) timeouts[id - 1].cleared = true; };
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
function flush() { return new Promise((resolve) => setImmediate(resolve)); }
async function drain() { for (let i = 0; i < 12; i++) await flush(); }

const SETTLED_AT = '2026-12-21T10:00:00.000Z';
const PRIMARY = '00000000-0000-0000-0000-000000000000';
function row(id, extra) {
  return Object.assign({
    id, name: id, status: 'active', kind: 'work', agent_kind: 'claude-code', agent_runtime: 'terminal',
    auto_settle: true, settled_at: null,
  }, extra || {});
}
const groups = (list) => {
  const out = {};
  for (const g of T.groupSessions(list)) out[g.title] = g.rows.map((s) => s.id);
  return out;
};
const titles = (list) => T.groupSessions(list).map((g) => g.title);
const labels = (s) => T.menuItems(s).filter((i) => !i.sep).map((i) => i.label);
const sidebar = window.document.getElementById('sidebar');
const rowIds = () => Array.from(sidebar.querySelectorAll('.session-row')).map((n) => n.dataset.sessionId);
const toast = () => window.document.querySelector('.settle-toast');

(async () => {
  console.log('crow#1827 flag off: nothing changes');
  {
    T.settle = false;
    const list = [row('a', { settled_at: SETTLED_AT }), row('b')];
    const g = groups(list);
    check('a row with settled_at stays in Active', (g.Active || []).join() === 'a,b');
    check('no Settled section', !titles(list).includes('Settled'));
    check('no Settle or auto-settle item in the menu',
      !labels(list[1]).some((l) => /settle/i.test(l)));
    T.render(list);
    check('no Settle button on the rows', !sidebar.querySelector('.row-settle'));
  }

  console.log('\ncrow#1827 flag on: the Settled section');
  {
    T.settle = true;
    const list = [
      row('a'),
      row('s1', { settled_at: '2026-12-20T10:00:00.000Z' }),
      row('s2', { settled_at: SETTLED_AT, status: 'inReview' }),
      row('p', { status: 'paused', settled_at: SETTLED_AT }),
      row('r', { kind: 'review', settled_at: SETTLED_AT }),
      row('done', { status: 'completed', settled_at: SETTLED_AT }),
      row('arch', { status: 'archived', settled_at: SETTLED_AT }),
      row('m2', { kind: 'manager', settled_at: SETTLED_AT }),
      row('m3', { kind: 'manager' }),
      row(PRIMARY, { kind: 'manager', is_primary_manager: true, settled_at: SETTLED_AT }),
      row('job', { kind: 'job', settled_at: SETTLED_AT }),
    ];
    const g = groups(list);
    check('settled active, in-review, paused, review and extra-Manager rows are under Settled',
      ['s1', 's2', 'p', 'r', 'm2'].every((id) => (g.Settled || []).includes(id)));
    check('they left their own sections',
      !(g.Active || []).includes('s1') && !(g['In Review'] || []).includes('s2')
      && !(g.Paused || []).includes('p') && !(g.Reviews || []).includes('r'));
    check('the unsettled row stays in Active', (g.Active || []).join() === 'a');
    check('a completed or archived row keeps Completed', ['done', 'arch'].every((id) => (g.Completed || []).includes(id)));
    check('Settled sits right above Completed', (() => {
      const t = titles(list);
      return t.indexOf('Settled') === t.indexOf('Completed') - 1;
    })());
    check('the newest settle is on top', (g.Settled || [])[0] !== 's1' && (g.Settled || []).slice(-1)[0] === 's1');
    check('the primary Manager and a job are never under Settled',
      !(g.Settled || []).includes(PRIMARY) && !(g.Settled || []).includes('job'));
    check('the primary Manager and a job are never offered Settle',
      !labels(list[9]).some((l) => /settle/i.test(l)) && !labels(list[10]).some((l) => /settle/i.test(l)));
    check('nor is a completed session', !labels(list[5]).some((l) => /settle/i.test(l)));

    window.localStorage.removeItem(T.SETTLED_EXPANDED_KEY);
    T.render(list);
    const head = sidebar.querySelector('.divider-settled');
    check('the Settled heading shows its count', !!head && head.querySelector('.shelf-count').textContent === '5');
    check('it is folded by default: no settled row is drawn',
      !rowIds().some((id) => ['s1', 's2', 'p', 'r', 'm2'].includes(id)));
    check('a settled extra Manager left the top; the other stays', !rowIds().includes('m2') && rowIds().includes('m3'));
    head.querySelector('.shelf-toggle').click();
    check('opening it draws the settled rows', ['s1', 's2', 'p', 'r', 'm2'].every((id) => rowIds().includes(id)));
    check('and this browser remembers it', window.localStorage.getItem(T.SETTLED_EXPANDED_KEY) === '1');
    T.setSettledExpanded(false);
    check('folding it again forgets it', window.localStorage.getItem(T.SETTLED_EXPANDED_KEY) === null);

    const switched = T.switcher(list).map((s) => s.id);
    check('the switcher still reaches every settled session, once each',
      ['s1', 's2', 'p', 'r', 'm2'].every((id) => switched.filter((x) => x === id).length === 1));
  }

  console.log('\ncrow#1827 Settle from the row, then Undo within 5 s');
  {
    T.settle = true;
    window.localStorage.removeItem(T.SETTLED_EXPANDED_KEY);
    let server = [row('a'), row('b')];
    const calls = [];
    T.rpc = (method, params) => {
      calls.push({ method, params });
      if (method === 'list-sessions') {
        return Promise.resolve({ sessions: server.map((s) => Object.assign({}, s)), flags: { 'threads.settle': true } });
      }
      if (method === 'settle-session') {
        server = server.map((s) => (s.id === params.session_id ? Object.assign({}, s, { settled_at: SETTLED_AT }) : s));
        return Promise.resolve({ ok: true, session_id: params.session_id, settled_at: SETTLED_AT, unsettled_at: null, auto_settle: true });
      }
      if (method === 'unsettle-session') {
        const at = '2026-12-21T10:00:03.000Z';
        server = server.map((s) => (s.id === params.session_id ? Object.assign({}, s, { settled_at: null, unsettled_at: at }) : s));
        return Promise.resolve({ ok: true, session_id: params.session_id, settled_at: null, unsettled_at: at, auto_settle: true });
      }
      return Promise.resolve({ ok: true });
    };
    T.render(server.map((s) => Object.assign({}, s)));
    const button = sidebar.querySelector('.session-row[data-session-id="a"] .row-settle');
    check('an open row has a Settle button', !!button);
    timeouts = [];
    button.click();
    await drain();
    check('it calls settle-session for the row', calls.some((c) => c.method === 'settle-session' && c.params.session_id === 'a'));
    check('the row left Active for the folded Settled section', !rowIds().includes('a') && rowIds().includes('b')
      && !!sidebar.querySelector('.divider-settled'));
    check('an Undo toast names the session', !!toast() && /Settled a/.test(toast().textContent)
      && !!toast().querySelector('.settle-toast-undo'));
    check('the toast lasts 5 s', T.SETTLE_UNDO_MS === 5000 && timeouts.some((t) => t.ms === 5000 && !t.cleared));

    toast().querySelector('.settle-toast-undo').click();
    await drain();
    check('Undo calls unsettle-session', calls.some((c) => c.method === 'unsettle-session' && c.params.session_id === 'a'));
    check('the row is back in Active', rowIds().includes('a') && !sidebar.querySelector('.divider-settled'));
    check('the toast is gone, and its timer cleared', !toast() && timeouts.filter((t) => t.ms === 5000).every((t) => t.cleared));

    // Settled again, the toast goes on its own after 5 s and the row stays.
    sidebar.querySelector('.session-row[data-session-id="a"] .row-settle').click();
    await drain();
    const timer = timeouts.filter((t) => t.ms === 5000 && !t.cleared).pop();
    check('settled again, a new toast', !!toast() && !!timer);
    timer.fn();
    check('after 5 s the toast is gone', !toast());
    await T.refreshSessions();
    check('and the session stays settled', !rowIds().includes('a') && T.sessions.find((s) => s.id === 'a').settled_at === SETTLED_AT);
  }

  console.log('\ncrow#1827 the session menu');
  {
    T.settle = true;
    const calls = [];
    T.rpc = (method, params) => { calls.push({ method, params }); return Promise.resolve({ ok: true }); };
    const open = row('a');
    check('an open row offers Settle and Never auto-settle',
      labels(open).includes('Settle (done for now)') && labels(open).includes('Never auto-settle'));
    const settled = row('s', { settled_at: SETTLED_AT, auto_settle: false });
    check('a settled row offers Unsettle and Allow auto-settle',
      labels(settled).includes('Unsettle') && labels(settled).includes('Allow auto-settle')
      && !labels(settled).includes('Settle (done for now)'));
    T.menuItems(open).find((i) => i.label === 'Never auto-settle').action();
    await drain();
    check('Never auto-settle calls set-auto-settle with enabled false',
      calls.some((c) => c.method === 'set-auto-settle' && c.params.enabled === false && c.params.session_id === 'a'));
    const review = row('r', { kind: 'review' });
    check('a review offers Settle too', labels(review).includes('Settle (done for now)'));
    const extra = row('m', { kind: 'manager', is_primary_manager: false });
    check('an extra Manager offers Settle', labels(extra).includes('Settle (done for now)'));
  }

  console.log('\ncrow#1827 the flag rides list-sessions');
  {
    let flags = { 'threads.settle': true };
    T.rpc = (method) => Promise.resolve(method === 'list-sessions'
      ? { sessions: [row('a', { settled_at: SETTLED_AT })], flags } : {});
    T.settle = false;
    await T.refreshSessions();
    check('flags["threads.settle"] true turns the section on', T.settle === true && !!sidebar.querySelector('.divider-settled'));
    flags = { 'threads.settle': false };
    await T.refreshSessions();
    check('false turns it off at the next poll', T.settle === false && !sidebar.querySelector('.divider-settled')
      && rowIds().includes('a'));
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
