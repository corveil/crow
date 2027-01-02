const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// Settings → About: every machine's build, and updating this one or going
// back (ADR 0056). The real settings scripts under jsdom, against a fake crowd.

const epilogue = `
;globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  setConfirm(fn) { confirmModal = fn; },
  setAlert(fn) { alertModal = fn; },
  openSettings: (tab) => window.openSettings(tab),
};
`;

const MARKUP = `<!doctype html><html><body>
  <div id="app"><aside id="sidebar"></aside><main id="detail"><header id="detail-header"></header>
    <div id="tabbar"></div><div id="terminal-wrap"><div id="terminal"></div></div><div id="board"></div>
    <div id="detail-empty"><div class="empty-msg"></div></div></main></div>
  <div id="statusbar"></div></body></html>`;

let pass = 0;
let fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); }
};
const settle = async () => { for (let i = 0; i < 60; i++) await Promise.resolve(); };

async function about(answers, { local = true } = {}) {
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  const timers = [];
  window.setInterval = () => 0;
  window.setTimeout = (fn, ms) => { timers.push({ fn, ms }); return timers.length; };
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.fetch = (url) => (String(url).startsWith('/auth/context')
    ? Promise.resolve({ ok: true, json: () => Promise.resolve({ local }) })
    : Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) }));
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  const ctx = dom.getInternalVMContext();
  try {
    vm.runInContext(loadClientSource() + epilogue + loadSettingsSource(), ctx, { filename: 'app+settings.js' });
  } catch (e) {
    console.log('[load warn]', e.message);
  }
  const calls = [];
  const alerts = [];
  const T = ctx.__t;
  T.setConfirm(() => Promise.resolve(true));
  T.setAlert((text) => alerts.push(text));
  T.setRpc((method, params) => {
    calls.push([method, params]);
    if (method === 'get-config') return Promise.resolve({ config: '{}', dev_root: '/dev' });
    const answer = answers[method];
    if (answer instanceof Error) return Promise.reject(answer);
    return answer ? Promise.resolve(typeof answer === 'function' ? answer(params) : answer)
      : Promise.reject(new Error('not stubbed: ' + method));
  });
  await T.openSettings('about');
  await settle();
  const $ = (s) => window.document.querySelector(s);
  const $$ = (s) => [...window.document.querySelectorAll(s)];
  const button = (text) => $$('.st-update-buttons button').find((b) => b.textContent.startsWith(text));
  return { $, $$, button, calls, alerts, timers };
}

const build = (sha) => ({ version: '0.6.0', sha, build_date: '2027-01-01' });
const ready = { can_update: true, can_roll_back: true, previous: build('old1234'), last: null };
const last = (phase, more) => ({
  id: 'u1', kind: 'update', automatic: false, phase,
  from: build('old1234'), to: build('new1234'), reason: null, notes: [], ...more,
});
const machines = {
  machines: [
    { machine_id: 'a', label: 'Desk', this_machine: true, online: true, version: '0.6.0', sha: 'new1234', state: 'up_to_date', commit_date: '2027-01-01' },
    { machine_id: 'b', label: 'Studio', online: true, version: '0.5.0', sha: 'aaa1234', state: 'behind', behind_by: 212, commit_date: '2026-12-01', stale: true },
    { machine_id: 'c', label: 'Attic', online: false, state: 'unknown', reason: "This machine didn't say which build it runs." },
  ],
  unknown: [{ node: 'den', online: true, reason: 'not_crow' }, { node: 'nas', online: false, reason: 'offline' }],
  errors: ['Tailscale: not running'],
};

(async () => {
  console.log('every machine, its build and how far behind it is:');
  {
    const { $, $$, calls } = await about({ 'update-get': ready, 'machines-builds-get': machines });
    const rows = $$('.st-machine-build').map((r) => r.textContent);
    check('one row each', rows.length === 3);
    check('this machine', rows[0].includes('Desk (this machine)') && rows[0].includes('up to date'));
    check('behind, with its age', rows[1].includes('212 commits behind') && rows[1].includes('from 2026-12-01'));
    check('old ones stand out', $$('.st-machine-stale').length === 1);
    check('offline and unknown say so', rows[2].includes('(offline)') && rows[2].includes("didn't say"));
    const note = $('.st-machine-builds > .st-help').textContent;
    check('a machine whose build can’t be read is named', note.includes('den') && !note.includes('nas'));
    check('a source that failed is shown', note.includes('Tailscale: not running'));
    $('.st-machine-builds button').click();
    await settle();
    check('Ask again asks everything again',
      calls.some(([m, p]) => m === 'machines-builds-get' && p.refresh === true));
  }

  console.log('\nupdating:');
  {
    let status = ready;
    const { $, button, calls, timers } = await about({
      'update-get': () => status,
      'machines-builds-get': machines,
      'update-start': () => {
        status = { ...ready, can_update: false, last: last('building', { to: null }), log_line: '[3/9] Compiling' };
        return status;
      },
    });
    check('both buttons are on', !button('Update').disabled && !button('Roll back to old1234').disabled);
    button('Update').click();
    await settle();
    check('it starts', calls.some(([m]) => m === 'update-start'));
    check('shows that it builds', $('.st-update-line').textContent.startsWith('Building the newest version')
      && $('.st-update-log').textContent === '[3/9] Compiling');
    status = { ...ready, last: last('watching') };
    timers.filter((t) => t.ms === 3000).pop().fn();
    await settle();
    check('follows it to the end', $('.st-update-line').textContent.startsWith('Updated to new1234'));
  }

  console.log('\nwhat happened is said in words:');
  const backTo = { kind: 'rollback', from: build('new1234'), to: build('old1234') };
  for (const [name, record, words] of [
    ['a failed trial', last('rolled_back', { reason: 'It exited with code 1 before it was ready.' }),
      "new1234 didn't pass its trial, so Crow is back on old1234. It exited with code 1 before it was ready."],
    ['going back by itself', last('done', { ...backTo, automatic: true, reason: 'After its trial, it stopped answering.' }),
      'Crow went back from new1234 to old1234 by itself. After its trial, it stopped answering.'],
    ['going back by hand', last('done', { ...backTo, notes: ['Settings are as they were at the update.'] }),
      'Went back from new1234 to old1234. Settings are as they were at the update.'],
    ['nothing done', last('failed', { to: null, reason: 'Crow is already at old1234.' }),
      'Not updated. Crow is already at old1234.'],
  ]) {
    const { $ } = await about({ 'update-get': { ...ready, last: record }, 'machines-builds-get': machines });
    check(name, $('.st-update-line').textContent === words);
  }

  console.log('\nrolling back:');
  {
    const { button, calls, alerts } = await about({
      'update-get': ready, 'machines-builds-get': machines, 'update-rollback': new Error('gone'),
    });
    button('Roll back').click();
    await settle();
    check('asks crowd', calls.some(([m]) => m === 'update-rollback'));
    check('a refusal is shown', alerts[0] === "Didn't go back: gone");
  }

  console.log('\nonly from the machine itself:');
  {
    const { $, button } = await about(
      { 'update-get': ready, 'machines-builds-get': machines }, { local: false });
    check('both buttons are off', button('Update').disabled && button('Roll back').disabled);
    check('and it says why', $('.st-update-box').textContent.includes('only be updated from the machine it runs on'));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
