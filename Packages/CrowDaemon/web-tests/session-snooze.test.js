const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// crow#1828: snoozing a session from the web UI (session-snooze.js). Runs the
// real client scripts under jsdom against a stubbed rpc:
//   - the presets, worked out with a fixed clock in this browser's time zone:
//     across midnight, after 18:00 ("this evening" is tomorrow's), on a Monday
//     (a week out) and on a Sunday;
//   - the session menu offers Snooze… / Unsnooze only with the threads.snooze
//     flag on, never for the primary Manager or a finished session;
//   - the dialog sends snooze-session with the time as UTC, or indefinitely,
//     and the PR events picked (offered only for a session with a PR);
//   - snoozing the open session goes home, so its SDK view lets go.
const epilogue = `
;globalThis.__t = {
  presets(now){ return snoozePresets(now); },
  menuItems(s){ return sessionMenuItems(s); },
  snoozeItems(s){ return snoozeMenuItems(s); },
  dialog(s, now){ return snoozeDialog(s, now); },
  snooze(id, until, wakeOn){ return snoozeSession(id, until, wakeOn); },
  unsnooze(id){ return unsnoozeSession(id); },
  localInput(v){ return snoozeLocalInput(v); },
  set flag(v){ threadsSnoozeOn = v; },
  get sessions(){ return sessions; },
  set sessions(v){ sessions = v; },
  set rpc(v){ rpc = v; },
  set selected(v){ selectedId = v; },
  get selected(){ return selectedId; },
  SNOOZE_WAKE_ON_KEY,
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
function flush() { return new Promise((resolve) => setImmediate(resolve)); }
async function settle() { for (let i = 0; i < 12; i++) await flush(); }

// Local wall-clock times, so the checks hold in any time zone.
const local = (y, mo, d, h, mi) => new Date(y, mo - 1, d, h, mi || 0, 0, 0);
const same = (a, b) => !!a && !!b && a.getTime() === b.getTime();
const byKey = (now) => Object.fromEntries(T.presets(now).map((p) => [p.key, p]));

const ID = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
const PR = { type: 'pr', label: 'PR #7', url: 'https://github.com/o/r/pull/7' };
function work(extra) {
  return Object.assign({
    id: ID, name: 'nap', status: 'active', kind: 'work',
    agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: '/wt', links: [],
  }, extra || {});
}

(async () => {
  console.log('crow#1828 presets (fixed clock, this browser\'s time zone)');
  {
    // Monday 21 Dec 2026, 15:00.
    const mon = local(2026, 12, 21, 15, 0);
    check('the clock is a Monday', mon.getDay() === 1);
    const p = byKey(mon);
    check('six presets in order', T.presets(mon).map((x) => x.key).join(' ')
      === 'hour hours3 evening tomorrow monday indefinite');
    check('in 1 hour', same(p.hour.until, local(2026, 12, 21, 16, 0)));
    check('in 3 hours', same(p.hours3.until, local(2026, 12, 21, 18, 0)));
    check('this evening: today at 18:00', p.evening.label === 'This evening'
      && same(p.evening.until, local(2026, 12, 21, 18, 0)));
    check('tomorrow morning: 9:00', same(p.tomorrow.until, local(2026, 12, 22, 9, 0)));
    check('on a Monday, Monday morning is a week out', same(p.monday.until, local(2026, 12, 28, 9, 0)));
    check('indefinitely has no time', p.indefinite.until === null);
  }
  {
    // After 18:00, "this evening" is tomorrow's.
    const late = byKey(local(2026, 12, 21, 19, 30));
    check('after 18:00: tomorrow evening at 18:00', late.evening.label === 'Tomorrow evening'
      && same(late.evening.until, local(2026, 12, 22, 18, 0)));
    const six = byKey(local(2026, 12, 21, 18, 0));
    check('at 18:00 sharp it is tomorrow\'s too', same(six.evening.until, local(2026, 12, 22, 18, 0)));
    const before = byKey(local(2026, 12, 21, 17, 59));
    check('at 17:59 it is today\'s', same(before.evening.until, local(2026, 12, 21, 18, 0)));
  }
  {
    // Across midnight and a year end: Thursday 31 Dec 2026, 23:30.
    const nye = local(2026, 12, 31, 23, 30);
    const p = byKey(nye);
    check('the clock is a Thursday', nye.getDay() === 4);
    check('in 1 hour crosses midnight', same(p.hour.until, local(2027, 1, 1, 0, 30)));
    check('in 3 hours crosses midnight', same(p.hours3.until, local(2027, 1, 1, 2, 30)));
    check('this evening late at night: tomorrow\'s, in the new year', same(p.evening.until, local(2027, 1, 1, 18, 0)));
    check('tomorrow morning is in the new year', same(p.tomorrow.until, local(2027, 1, 1, 9, 0)));
    check('Monday morning is the next Monday', same(p.monday.until, local(2027, 1, 4, 9, 0)));
  }
  {
    // Just past midnight, "tomorrow" is the next day, not today.
    const p = byKey(local(2026, 12, 22, 0, 15));
    check('at 00:15 tomorrow morning is the day after', same(p.tomorrow.until, local(2026, 12, 23, 9, 0)));
    check('…and this evening is today\'s', same(p.evening.until, local(2026, 12, 22, 18, 0)));
  }
  {
    const sun = local(2026, 12, 27, 10, 0);
    check('the clock is a Sunday', sun.getDay() === 0);
    check('on a Sunday, Monday morning is tomorrow', same(byKey(sun).monday.until, local(2026, 12, 28, 9, 0)));
    const sat = local(2026, 12, 26, 10, 0);
    check('on a Saturday, it is in two days', same(byKey(sat).monday.until, local(2026, 12, 28, 9, 0)));
  }
  {
    check('a datetime-local value reads as local time',
      same(T.localInput('2026-12-22T09:00'), local(2026, 12, 22, 9, 0)));
    check('…and junk reads as nothing', T.localInput('tomorrow') === null && T.localInput('') === null);
  }

  console.log('\ncrow#1828 the session menu');
  {
    T.flag = false;
    const labels = (s) => T.menuItems(s).filter((i) => !i.sep).map((i) => i.label);
    check('flag off: no snooze item', !labels(work()).some((l) => /nooze/.test(l)));
    T.flag = true;
    check('flag on: Snooze…', labels(work()).includes('Snooze…'));
    check('a snoozed session: Unsnooze', labels(work({ snoozed_until: '2026-12-22T15:00:00.000Z' })).includes('Unsnooze')
      && !labels(work({ snoozed_until: '2026-12-22T15:00:00.000Z' })).includes('Snooze…'));
    check('never the primary Manager', T.snoozeItems({ id: '00000000-0000-0000-0000-000000000000',
      kind: 'manager', status: 'active', name: 'Manager' }).length === 0);
    check('an extra Manager can snooze', T.snoozeItems({ id: 'm2', kind: 'manager', status: 'active',
      name: 'Manager 2' }).length === 1);
    check('a completed or archived session is not offered one',
      T.snoozeItems(work({ status: 'completed' })).length === 0 && T.snoozeItems(work({ status: 'archived' })).length === 0);
  }

  console.log('\ncrow#1828 the dialog');
  {
    T.flag = true;
    const now = local(2026, 12, 21, 15, 0);
    window.localStorage.removeItem(T.SNOOZE_WAKE_ON_KEY);
    let pending = T.dialog(work(), now);
    let card = window.document.querySelector('.snooze-dialog');
    check('it opens', !!card);
    check('no PR, no PR events', !card.querySelector('[data-wake]'));
    check('each timed preset shows when it ends',
      card.querySelectorAll('.snooze-preset').length === 6 && card.querySelectorAll('.snooze-preset-time').length === 5);
    card.querySelector('[data-preset="tomorrow"]').click();
    let choice = await pending;
    check('a preset resolves its time', same(choice.until, local(2026, 12, 22, 9, 0)) && choice.wakeOn.length === 0);
    check('…and closes the dialog', !window.document.querySelector('.snooze-dialog'));

    pending = T.dialog(work({ links: [PR] }), now);
    card = window.document.querySelector('.snooze-dialog');
    const boxes = [...card.querySelectorAll('[data-wake]')];
    check('a session with a PR is offered review, checks and closed',
      boxes.map((b) => b.dataset.wake).join(' ') === 'review checks closed' && boxes.every((b) => !b.checked));
    boxes[0].checked = true; boxes[0].onchange();
    boxes[2].checked = true; boxes[2].onchange();
    card.querySelector('[data-preset="indefinite"]').click();
    choice = await pending;
    check('indefinitely with the events picked', choice.until === null && choice.wakeOn.join(',') === 'review,closed');
    check('this browser remembers the events', window.localStorage.getItem(T.SNOOZE_WAKE_ON_KEY) === '["review","closed"]');

    pending = T.dialog(work({ links: [PR] }), now);
    card = window.document.querySelector('.snooze-dialog');
    check('…and ticks them next time', [...card.querySelectorAll('[data-wake]')].map((b) => b.checked).join() === 'true,false,true');
    const input = card.querySelector('.snooze-custom-input');
    input.value = '2020-01-01T09:00';
    card.querySelector('.snooze-custom-go').click();
    check('a picked time already past is refused in the dialog', !!window.document.querySelector('.snooze-dialog')
      && /ahead/.test(card.querySelector('.snooze-error').textContent));
    input.value = '2099-06-01T07:45';
    card.querySelector('.snooze-custom-go').click();
    choice = await pending;
    check('a picked time resolves as local time', same(choice.until, local(2099, 6, 1, 7, 45)));

    pending = T.dialog(work(), now);
    window.document.dispatchEvent(new window.KeyboardEvent('keydown', { key: 'Escape' }));
    check('Escape cancels', (await pending) === null && !window.document.querySelector('.snooze-dialog'));
  }

  console.log('\ncrow#1828 snooze-session and unsnooze-session');
  {
    const calls = [];
    T.rpc = (method, params) => {
      calls.push({ method, params });
      if (method === 'snooze-session') {
        return Promise.resolve({ ok: true, session_id: ID, snoozed_until: params.until || '9999-12-31T23:59:59.000Z' });
      }
      if (method === 'unsnooze-session') return Promise.resolve({ ok: true, session_id: ID, snoozed_until: null });
      return Promise.resolve({ sessions: [] });
    };
    T.sessions = [work()];
    T.selected = ID;
    window.location.hash = '#/session/' + ID;
    const until = local(2026, 12, 22, 9, 0);
    await T.snooze(ID, until, ['checks']);
    await settle();
    const call = calls.find((c) => c.method === 'snooze-session');
    check('the time goes as UTC ISO 8601', call && call.params.until === until.toISOString()
      && call.params.session_id === ID && !('indefinitely' in call.params));
    check('with the PR events', call && JSON.stringify(call.params.wake_on) === '["checks"]');
    check('the row takes the answer at once', T.sessions[0].snoozed_until === until.toISOString());
    check('snoozing the open session goes home', T.selected === null && !/session/.test(window.location.hash));

    calls.length = 0;
    await T.snooze(ID, null, []);
    const indefinite = calls.find((c) => c.method === 'snooze-session');
    check('indefinitely is sent as such, with no events', indefinite && indefinite.params.indefinitely === true
      && !('until' in indefinite.params) && !('wake_on' in indefinite.params));

    await T.unsnooze(ID);
    check('unsnooze-session names the session', calls.some((c) => c.method === 'unsnooze-session'
      && c.params.session_id === ID));
    check('…and the row is awake at once', T.sessions[0].snoozed_until === null);
  }

  T.flag = false;
  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
