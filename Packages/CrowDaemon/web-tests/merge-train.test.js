const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// crow#1978: the Merge train page (merge-train.js). Each Ship PR's place,
// state and why it waits, from `get-merge-train`; the plan beside what
// happened, from `get-merge-train-comparison`; a button per repo that has the train
// act there or only plan (crow#1983); and a sidebar pill only while the train or
// the CI queue is on.

const epilogue = `
;globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  refreshSessions: () => refreshSessions(),
  loadUIConfig: () => loadUIConfig(),
  selectBoard: (key) => selectBoard(key),
  renderSidebar: () => renderSidebar(),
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

const TRAIN = {
  enabled: true, shadow: true,
  repos: [{
    repo: 'o/r', checked_at: '2026-12-26T10:00:00Z', uses_ci_full: true, turn: 11,
    cars: [
      { place: 1, number: 11, title: 'Fix tab', url: 'https://github.com/o/r/pull/11', state: 'testing', stop: null, has_turn: true,
        next_step: 'add_ci_full', reasons: ['it needs its full suite'], session: { id: 'S11', name: 'r-11' } },
      { place: 2, number: 12, title: 'Paginate', url: 'https://github.com/o/r/pull/12', state: 'ready', stop: null, has_turn: false,
        next_step: null, reasons: ['1 PR ahead of it'], session: { id: 'S12', name: 'r-12' } },
      { place: 3, number: 13, title: '<img src=x onerror=boom()>', url: 'javascript:boom()', state: 'needs_you', stop: 'conflict',
        has_turn: false, next_step: null, reasons: ['it conflicts with main'], session: { id: 'S13', name: 'r-13' } },
    ],
    merged: [{ number: 9, url: 'https://github.com/o/r/pull/9', state: 'merged', merged_at: '2026-12-26T09:00:00Z' }],
    unreadable: [{ number: 14, error: 'HTTP 502' }], log: [],
  }],
};
const COMPARED = {
  enabled: true, shadow: true, since: '2026-12-19T10:00:00Z',
  repos: [{
    repo: 'o/r', merged: 2, compared: 1, target_suites_per_pr: 1.5,
    planned: { suites_per_pr: 1, forced_suites: 0, merges: 1, merges_refused: 0 },
    happened: { suites_per_pr: 2.5, merged_out_of_turn: 1 },
    prs: [
      { number: 8, outcome: 'merged_as_planned', planned_suites: 1, suites: 2, merged_at: '2026-12-25T09:00:00Z' },
      { number: 9, outcome: 'merged_out_of_turn', planned_suites: 0, suites: 3, merged_at: '2026-12-26T09:00:00Z' },
      { number: 11, outcome: 'open', planned_suites: 1, suites: 0, merged_at: null },
    ],
  }],
};
const NO_QUEUE = { enabled: false, repos: [], ignored: [], decisions: [] };

function load(answers, flags) {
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
  T.setRpc((method, params) => {
    calls.push({ method, params });
    if (method === 'list-sessions') return Promise.resolve({ sessions: [], flags: flags || {} });
    const answer = Object.assign({ 'get-config': { config: '{}', dev_root: '/dev' }, 'get-merge-train': TRAIN,
      'get-merge-train-comparison': COMPARED, 'get-ci-queue': NO_QUEUE,
      'merge-train-set': {} }, answers)[method];
    return answer ? Promise.resolve(answer) : Promise.reject(new Error('not stubbed: ' + method));
  });
  return { T, window, doc: window.document, calls };
}
const settle = async () => { for (let i = 0; i < 4; i++) await new Promise((r) => setImmediate(r)); };
const text = (doc) => doc.getElementById('board').textContent;
const car = (doc, n) => doc.querySelector('.train-car[data-pr="' + n + '"]');
const pill = (doc) => Array.from(doc.querySelectorAll('.nav-pill')).find((p) => /Merge train/.test(p.textContent));

(async () => {
  console.log('The page');
  {
    const { T, window, doc } = load();
    T.selectBoard('merge-train');
    await settle();
    check('it has its own address', window.location.hash === '#/merge-train');
    check('it says the train changes nothing', /only plans.*changes nothing on GitHub/.test(text(doc)));
    check('the PRs are in order', Array.from(doc.querySelectorAll('.train-place')).map((n) => n.textContent).join(' ') === '1 2 3');
    check('a PR shows its state, why, and the next step', /Testing/.test(car(doc, 11).textContent)
      && /It needs its full suite\. Next: add ci:full\./.test(car(doc, 11).textContent));
    check('a waiting PR says behind whom', /Ready/.test(car(doc, 12).textContent) && /1 PR ahead of it/.test(car(doc, 12).textContent));
    check('one that needs you says for what', /Needs you: conflict/.test(car(doc, 13).textContent));
    check('a title is text, and only an https URL is a link', !doc.querySelector('#board img') && !car(doc, 13).querySelector('a')
      && car(doc, 11).querySelector('a').href === 'https://github.com/o/r/pull/11');
    check('one that could not be read is named', /#14 couldn't be read: HTTP 502/.test(text(doc)));
    check('what merged today is listed', /Merged in the last 24 hours: #9/.test(text(doc)));
    check('the buttons are Refresh and the repo\'s own', Array.from(doc.querySelectorAll('#board button')).map((b) => b.textContent).join() === 'Refresh,Let it act');
  }

  console.log('\nActing, per repo');
  {
    const button = (l) => l.doc.querySelector('.train-repo-head button');
    const sets = (l) => l.calls.filter((c) => c.method === 'merge-train-set').map((c) => c.params);
    const answer = (l, label) => Array.from(l.doc.querySelectorAll('.modal-dialog-backdrop button'))
      .find((b) => b.textContent === label).click();
    let l = load();
    l.T.selectBoard('merge-train');
    await settle();
    check('a repo it only plans in says so', /Only planning/.test(l.doc.querySelector('.train-repo-head').textContent));
    button(l).click();
    await settle();
    check('it asks before it merges PRs', sets(l).length === 0 && /merges the Ship PRs of o\/r/.test(l.doc.body.textContent));
    answer(l, 'Cancel');
    await settle();
    check('Cancel changes nothing', sets(l).length === 0);
    button(l).click();
    await settle();
    answer(l, 'Let it act');
    await settle();
    check('Let it act turns it on for that repo', JSON.stringify(sets(l)) === '[{"repo":"o/r","acting":true}]');

    const acting = Object.assign({}, TRAIN, { shadow: false, acting_repos: ['o/r'], repos: [Object.assign({}, TRAIN.repos[0], { acting: true })] });
    l = load({ 'get-merge-train': acting });
    l.T.selectBoard('merge-train');
    await settle();
    check('an acting repo says so, and the page what that means', /Acting/.test(l.doc.querySelector('.train-repo-head').textContent)
      && /nothing else in Crow updates a branch/.test(text(l.doc)) && !/It only plans/.test(text(l.doc)));
    button(l).click();
    await settle();
    check('going back needs no question', JSON.stringify(sets(l)) === '[{"repo":"o/r","acting":false}]');

    l = load({ 'merge-train-set': null });
    l.T.selectBoard('merge-train');
    await settle();
    button(l).click();
    await settle();
    answer(l, 'Let it act');
    await settle();
    check('a failure is said', /The merge train wasn't changed: not stubbed/.test(l.doc.body.textContent));
  }

  console.log('\nPlanned and happened');
  {
    const { T, doc } = load();
    T.selectBoard('merge-train');
    await settle();
    const [totals, each] = doc.querySelectorAll('.train-table');
    const cells = Array.from(totals.querySelectorAll('td'));
    check('suites per merged PR, side by side', cells.map((c) => c.textContent).join('|') === 'Full suites per merged PR (≤ 1.5)|1|2.5');
    check('only the one past its target is marked', !cells[1].className && cells[2].className === 'over');
    check('each merged PR, and no open one', Array.from(each.querySelectorAll('tbody tr')).map((r) => r.cells[0].textContent).join('|')
      === '#8 Merged as planned|#9 Merged out of turn');
    check('the gate line', /1 planned merge\. The merge gate stopped none\./.test(text(doc)));
  }

  console.log('\nOff, empty and failing');
  {
    const off = { enabled: false, shadow: true, repos: [] };
    let l = load({ 'get-merge-train': off, 'get-merge-train-comparison': off });
    l.T.selectBoard('merge-train');
    await settle();
    check('off says how to turn it on', /The merge train is off/.test(text(l.doc)) && /crow flag on merge\.trainShadow/.test(text(l.doc))
      && /crow merge-train set --repo owner\/name --acting true/.test(text(l.doc)));
    l = load({ 'get-merge-train': { enabled: true, shadow: true, repos: [] } });
    l.T.selectBoard('merge-train');
    await settle();
    check('with no Ship PR it says so', /No open PR is set to Ship/.test(text(l.doc)));
    l = load({ 'get-merge-train': { enabled: true, shadow: true,
      repos: [Object.assign({}, TRAIN.repos[0], { cars: [], turn: null, unreadable: [] })] } });
    l.T.selectBoard('merge-train');
    await settle();
    check('a repo whose last PR merged keeps its merges and its comparison', /No open PR is set to Ship\./.test(text(l.doc))
      && /Merged in the last 24 hours: #9/.test(text(l.doc)) && l.doc.querySelectorAll('.train-table').length === 2);
    l = load({ 'get-merge-train-comparison': null, 'get-ci-queue': null });
    l.T.selectBoard('merge-train');
    await settle();
    check('a failed read of the queue or the comparison is said', /The CI queue is unavailable: not stubbed/.test(text(l.doc))
      && /What was planned and what happened is unavailable: not stubbed/.test(text(l.doc)) && !!car(l.doc, 11));
    l = load({ 'get-merge-train': null });
    l.T.selectBoard('merge-train');
    await settle();
    check('a crowd without the verb says why', /unavailable: not stubbed/.test(text(l.doc)));
  }

  console.log('\nThe sidebar pill');
  {
    let l = load();
    await l.T.refreshSessions();
    await settle();
    check('not there while both are off', !pill(l.doc));
    l = load({}, { 'merge.trainShadow': true });
    await l.T.refreshSessions();
    await settle();
    check('there with the trial on', !!pill(l.doc));
    pill(l.doc).click();
    await settle();
    check('it opens the page', l.window.location.hash === '#/merge-train' && !!car(l.doc, 11));
    l = load({ 'get-config': { config: JSON.stringify({ ciQueue: { enabled: true } }), dev_root: '/dev' } });
    await l.T.loadUIConfig();
    l.T.renderSidebar();
    check('and with the CI queue on', !!pill(l.doc));
    l = load({ 'get-config': { config: JSON.stringify({ mergeTrain: { actingRepos: ['o/r'] } }), dev_root: '/dev' } });
    await l.T.loadUIConfig();
    l.T.renderSidebar();
    check('and with the train acting in a repo', !!pill(l.doc));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
