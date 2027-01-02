const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// The sidebar's first-paint cache is written at most once a minute, plus when
// the page is hidden (crow#2104). It used to be rewritten, whole board and all,
// on most polls, and every rewrite was appended to the desktop app's WebKit
// storage log, which reached 25 GB. Each `boot` below is one page load: the
// real client, with a fake clock, a stubbed rpc and its localStorage counted.
const epilogue = `
;globalThis.__t = {
  setRpc(fn){ rpc = fn; },
  refreshSessions(){ return refreshSessions(); },
  refreshBoard(k){ return refreshBoard(k); },
  selectBoard(k){ return selectBoard(k); },
  logOut(){ confirmModal = async () => true; return logOutOfWebSession(); },
  openSettings(tab){ return window.openSettings(tab); },
  expire(){ webAccessLost = async () => 'expired'; return handleAuthOnDisconnect(); },
  get sessionsLoaded(){ return sessionsLoaded; },
  get boardData(){ return boardData; },
  KEY: SIDEBAR_CACHE_KEY,
};
`;
const SOURCE = loadClientSource() + '\n' + loadSettingsSource() + epilogue;
const MINUTE = 60 * 1000;

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };
const flush = async () => { for (let i = 0; i < 5; i++) await new Promise((r) => setTimeout(r, 0)); };

const session = (id, over) => Object.assign({
  id, name: 'session-' + id, status: 'active', agent_kind: 'claude-code', needs_you: null,
  context: { tokens: 1000, last_request_at: '2027-01-01T10:00:00Z', idle_seconds: 1 },
}, over || {});
const ticketBoard = (over) => Object.assign({
  issues: [{ id: 'a', number: 7, title: 'Secret ticket title', state: 'open', repo: 'acme/api',
    url: 'https://github.com/acme/api/issues/7', project_status: 'Backlog', labels: [] }],
  counts: { All: 41, Backlog: 41 }, done_last_24h: 3, loading: false,
}, over || {});
const reviewBoard = () => ({
  reviews: [{ id: 'r', url: 'https://github.com/acme/api/pull/8', number: 8, title: 'Secret review title',
    repo: 'acme/api', author: 'sam', group: 'not_approved_yet' }],
  group_counts: { not_approved_yet: 1 }, unseen: 5,
});

// One page load. `cached` is what an earlier load left in localStorage.
function boot({ cached, answers } = {}) {
  const dom = new JSDOM(`<!doctype html><html><body>
      <div id="app"><aside id="sidebar"></aside><main id="detail">
        <header id="detail-header"></header><div id="tabbar"></div>
        <div id="terminal-wrap"><div id="terminal"></div></div><div id="board"></div>
      </main></div><div id="statusbar"></div>
    </body></html>`, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  let now = 0, seq = 0, hidden = false;
  const timers = new Map();
  window.setTimeout = (fn, ms) => { timers.set(++seq, { fn, at: now + (ms || 0) }); return seq; };
  window.clearTimeout = (id) => { timers.delete(id); };
  window.setInterval = () => 0;
  window.requestAnimationFrame = () => 0;
  window.fetch = async () => ({ ok: true, status: 204, json: async () => ({}), text: async () => '' });
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  Object.defineProperty(window.document, 'hidden', { get: () => hidden });
  Object.defineProperty(window.document, 'visibilityState', { get: () => (hidden ? 'hidden' : 'visible') });
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

  const KEY = 'crow.sidebar.cache';
  if (cached !== undefined) window.localStorage.setItem(KEY, cached);
  const page = { writes: 0, quota: false };
  const proto = window.Storage.prototype;
  const realSet = proto.setItem;
  proto.setItem = function (k, v) {
    if (k === KEY) {
      if (page.quota) throw new Error('QuotaExceededError');
      page.writes++;
    }
    return realSet.call(this, k, v);
  };

  const ctx = dom.getInternalVMContext();
  // jsdom has no navigation: location.reload() only logs "not implemented".
  dom.virtualConsole.removeAllListeners('jsdomError');
  vm.runInContext(SOURCE, ctx, { filename: 'app.js' });
  const T = ctx.__t;
  if (!T || T.KEY !== KEY) { console.log('FATAL: the client did not load'); process.exit(2); }
  const state = Object.assign(
    { 'list-sessions': { sessions: [] }, 'list-tickets': ticketBoard(), 'list-reviews': reviewBoard() }, answers);
  // A fresh copy each time, as a reply off the socket is.
  T.setRpc(async (m) => {
    if (state[m] instanceof Error) throw state[m];
    return JSON.parse(JSON.stringify(state[m] || {}));
  });

  return Object.assign(page, {
    T, window, state,
    raw: () => window.localStorage.getItem(KEY),
    cache: () => JSON.parse(window.localStorage.getItem(KEY)),
    sidebar: () => realGet('sidebar'),
    board: () => realGet('board'),
    async poll(sessions) {
      if (sessions) state['list-sessions'] = { sessions };
      await T.refreshSessions();
    },
    // Moves the clock, running what comes due.
    advance(ms) {
      const end = now + ms;
      for (;;) {
        const due = [...timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
        if (!due) break;
        timers.delete(due[0]);
        now = due[1].at;
        try { due[1].fn(); } catch (_) { /* a part this page has no markup for */ }
      }
      now = end;
    },
    hide() { hidden = true; window.document.dispatchEvent(new window.Event('visibilitychange')); },
    show() { hidden = false; window.document.dispatchEvent(new window.Event('visibilitychange')); },
    pagehide() { window.dispatchEvent(new window.Event('pagehide')); },
    removedElsewhere(key) {
      window.dispatchEvent(new window.StorageEvent('storage', { key, newValue: null }));
    },
  });
}

// A page that has read everything once and written it.
async function settled() {
  const p = boot();
  await p.poll([session('a')]);
  await p.T.refreshBoard('tickets');
  await p.T.refreshBoard('reviews');
  p.advance(MINUTE);
  p.writes = 0;
  return p;
}

(async function run() {
  console.log('At most one write a minute, however often the sessions change:');
  {
    const p = await settled();
    const perMinute = [];
    for (let m = 0; m < 5; m++) {
      const before = p.writes;
      for (let i = 0; i < 6; i++) {
        await p.poll([session('a', { doing_now: 'step ' + m + '.' + i })]);
        p.advance(10 * 1000);
      }
      perMinute.push(p.writes - before);
    }
    check('five minutes of a change on every poll write at most once each', perMinute.every((n) => n <= 1));
    check('and do write', p.writes >= 4);
    p.advance(MINUTE);
    check('the last change is written within a minute', p.cache().sessions[0].doing_now === 'step 4.5');
    const n = p.writes;
    p.advance(10 * MINUTE);
    check('nothing more is written once nothing changes', p.writes === n);
  }

  console.log('\nA hidden page writes what waits, once:');
  {
    const p = await settled();
    await p.poll([session('a', { doing_now: 'late news' })]);
    check('a change alone writes nothing yet', p.writes === 0);
    p.hide();
    check('hiding writes it', p.writes === 1 && p.cache().sessions[0].doing_now === 'late news');
    p.pagehide();
    p.advance(5 * MINUTE);
    check('pagehide after it, and the minute, write nothing more', p.writes === 1);
    p.show(); p.hide();
    check('hiding again with no change writes nothing', p.writes === 1);
    await p.poll([session('a', { doing_now: 'while hidden' })]);
    p.advance(MINUTE - 1);
    check('a change while hidden waits its minute', p.writes === 1);
    p.advance(1);
    check('and is then written', p.writes === 2);
    await p.poll([session('a', { doing_now: 'closing' })]);
    p.pagehide();
    check('a page that closes without going hidden writes too', p.cache().sessions[0].doing_now === 'closing');
  }

  console.log('\nA value that did not change is not written:');
  {
    const p = await settled();
    p.state['list-tickets'] = ticketBoard({ loading: true });
    // idle_seconds moves on its own, and the cache must not see that either.
    await p.poll([session('a', { context: { tokens: 1000, last_request_at: '2027-01-01T10:00:00Z', idle_seconds: 99 } })]);
    await p.T.refreshBoard('tickets');
    check('sanity: the board saw the change', p.T.boardData.tickets.loading === true);
    p.advance(MINUTE); p.hide();
    check('`loading` alone writes nothing', p.writes === 0);
    p.show();
    p.state['list-tickets'] = ticketBoard({ counts: { All: 42, Backlog: 42 } });
    await p.T.refreshBoard('tickets');
    p.advance(MINUTE);
    check('a changed count does', p.writes === 1 && p.cache().tickets.counts.All === 42);
    await p.poll([session('a', { doing_now: 'x' })]);
    await p.poll([session('a')]);
    p.advance(MINUTE);
    check('nor does a change that was undone within the minute', p.writes === 1);
  }

  console.log('\nA reload paints from the cache before the first fetch returns:');
  {
    const first = await settled();
    const raw = first.raw();
    check('the cache holds no ticket and no review', !/Secret/.test(raw));
    const p = boot({ cached: raw });
    check('no fetch has returned', p.T.sessionsLoaded === false);
    check('the session row is there', /session-a/.test(p.sidebar().textContent));
    const counts = [...p.sidebar().querySelectorAll('.tk-count')].map((c) => c.title + '=' + c.textContent);
    check('the ticket counts are there', counts.includes('Backlog=41') && counts.includes('Done · 24h=3'));
    const pill = [...p.sidebar().querySelectorAll('.pill-badge')].map((b) => b.textContent);
    check('the Reviews badge is there', pill.includes('5'));

    p.state['list-tickets'] = new Error('not yet');
    p.state['list-reviews'] = new Error('not yet');
    p.T.selectBoard('tickets');
    check('the Tickets page says Loading…, not that there are none',
      /Loading…/.test(p.board().textContent) && !/No tickets/.test(p.board().textContent));
    p.T.selectBoard('reviews');
    check('so does the Reviews page',
      /Loading…/.test(p.board().textContent) && !/Nothing waiting/.test(p.board().textContent));
    await flush();
    p.state['list-tickets'] = ticketBoard();
    p.state['list-reviews'] = reviewBoard();
    await p.T.refreshBoard('reviews');
    check('the reviews appear once read', /Secret review title/.test(p.board().textContent));
    p.T.selectBoard('tickets');
    await flush();
    check('and the tickets', /Secret ticket title/.test(p.board().textContent) && !/Loading…/.test(p.board().textContent));
  }

  console.log('\nA cache from an older build, a broken one, and none:');
  {
    const old = JSON.stringify({ sessions: [session('a')], tickets: ticketBoard({ loading: true }), reviews: reviewBoard() });
    let p = boot({ cached: old });
    check('the older, whole cache still paints', /session-a/.test(p.sidebar().textContent));
    await p.poll([session('a', { doing_now: 'new' })]);
    await p.T.refreshBoard('tickets');
    p.advance(MINUTE);
    check('and the next write leaves its tickets out', p.writes === 1 && !/Secret/.test(p.raw()));

    p = boot({ cached: '{not json' });
    await p.poll([session('a')]);
    p.advance(MINUTE);
    check('a cache that is not JSON is replaced', p.cache().sessions.length === 1);

    p = boot({ cached: JSON.stringify({ sessions: [null] }) });
    check('one that cannot be painted is dropped', p.raw() === null);
    await p.poll([session('a')]);
    p.advance(MINUTE);
    check('and the page still writes a new one', p.raw() !== null && p.cache().sessions.length === 1);

    p = boot();
    await p.T.refreshBoard('tickets');
    p.hide();
    check('hidden before the first list-sessions: no empty list is remembered', p.raw() === null);
  }

  console.log('\nA write that fails:');
  {
    const p = await settled();
    p.quota = true;
    await p.poll([session('a', { doing_now: 'no room' })]);
    p.advance(MINUTE);
    check('does not stop the page', p.writes === 0);
    p.quota = false;
    await p.poll([session('a', { doing_now: 'room again' })]);
    p.advance(MINUTE);
    check('the next change is written', p.cache().sessions[0].doing_now === 'room again');
  }

  console.log('\nThe cache stays gone after sign-out:');
  // Whatever happens before the page goes away, a poll included.
  const staysGone = async (p) => {
    const now = p.raw() === null;
    p.advance(MINUTE);
    await p.poll([session('a', { doing_now: 'a poll that was under way' })]);
    p.advance(MINUTE); p.hide(); p.pagehide();
    return now && p.raw() === null;
  };
  {
    let p = await settled();
    await p.poll([session('a', { doing_now: 'pending' })]);
    await p.T.logOut();
    check('Log out in the status bar', await staysGone(p));

    p = await settled();
    await p.poll([session('a', { doing_now: 'pending' })]);
    await p.T.expire();
    check('an expired session', await staysGone(p));

    p = await settled();
    await p.poll([session('a', { doing_now: 'pending' })]);
    p.T.openSettings('webaccess');
    await flush();
    const out = [...p.window.document.querySelectorAll('button')]
      .find((b) => b.textContent === 'Log out' && b.classList.contains('action-btn'));
    check('sanity: Settings → Web access has Log out', !!out);
    if (out) await out.onclick();
    check('Log out in Settings', await staysGone(p));

    p = await settled();
    await p.poll([session('a', { doing_now: 'pending' })]);
    p.window.localStorage.removeItem(p.T.KEY);
    p.removedElsewhere(p.T.KEY);
    check('a sign-out in another tab', await staysGone(p));

    p = await settled();
    await p.poll([session('a', { doing_now: 'pending' })]);
    p.removedElsewhere('crow.some.other.key');
    p.advance(MINUTE);
    check('another key removed there changes nothing', p.writes === 1);
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(2); });
