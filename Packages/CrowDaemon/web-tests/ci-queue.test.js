const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1787: the CI queue controller's web surfaces. Runs the real client +
// Settings scripts under jsdom against a stubbed rpc, and checks:
//   - Settings → Experimental has the "Serialize the ci:full suite" toggle,
//     and it round-trips ciQueue.enabled through set-config, with a link to
//     the Merge train page, where the queue is (crow#1978);
//   - the queue view there renders each repo from get-ci-queue: the holder, the
//     queue in order with why a PR isn't ready, let-run, Ask me and Hold
//     PRs, and the open decisions;
//   - every row button calls ci-queue-control with the repo, action and PR,
//     the RPC behind `crow ci-queue <action>`; an Ask me PR's Ship and Hold
//     call set-autonomy with its session, and a PR on Hold is offered neither;
//   - a notify frame's `actions` reach the notification history, only the
//     allowed RPCs and http(s) links survive, and a button calls its RPC.

const epilogue = `
;globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  openSettings: (tab) => window.openSettings(tab),
  selectBoard: (key) => selectBoard(key),
  saveSettings: () => window.CrowSettings && window.CrowSettings.save && window.CrowSettings.save(),
  notifActions: (a) => notifActions(a),
  notifActionButton: (a, done) => notifActionButton(a, done),
  onServerNotify: (p) => onServerNotify(p),
  history: () => notifHistory,
  arm: () => { _soundArmed = true; uiConfig.notifications = { events: {}, globalMute: false }; },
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

const STATUS = {
  enabled: true,
  auto_merge_watcher_enabled: true,
  repos: [{
    repo: 'o/r', stopped: false, next: 12, advancing: null,
    holder: { number: 11, title: 'Fix tab', url: 'https://github.com/o/r/pull/11', ready: true, reasons: [],
      held: false, full_label: true, run: { state: 'running', failed_checks: [] }, reason: 'its labeled run is in progress',
      session: { id: 'S11', name: 'r-11', status: 'active' } },
    queue: [
      { number: 12, title: 'Paginate', url: 'https://github.com/o/r/pull/12', ready: true, reasons: [], held: false, full_label: false, run: null, session: { id: 'S12' } },
      { number: 16, title: 'Retry', url: 'https://github.com/o/r/pull/16', ready: true, reasons: [], held: false, full_label: false, run: null, session: { id: 'S16' } },
      { number: 15, title: 'Draft', url: 'https://github.com/o/r/pull/15', ready: false, reasons: ['draft'], held: false, full_label: false, run: null, session: { id: 'S15' } },
      { number: 17, title: 'Held', url: 'https://github.com/o/r/pull/17', ready: false, reasons: ['held by the operator'], held: true, full_label: false, run: null, session: { id: 'S17' } },
    ],
    let_run: [{ number: 18, title: 'Early', url: 'https://github.com/o/r/pull/18', full_label: true, run: { state: 'running' }, session: { id: 'S18' } }],
    manual_merge: [
      { number: 14, title: 'Asks', url: 'https://github.com/o/r/pull/14', full_label: false, run: null, session: { id: 'S14', name: 'r-14' }, merge_setting: 'ask' },
      { number: 19, title: 'Parked', url: 'https://github.com/o/r/pull/19', full_label: false, run: null, session: { id: 'S19', name: 'r-19' }, merge_setting: 'hold' },
    ],
    foreign_labeled: [{ number: 99, author: 'app/dependabot' }],
    decisions: [{
      id: 'no-fix:11:h11', kind: 'no_fix', repo: 'o/r', pr: 11, url: 'https://github.com/o/r/pull/11',
      title: 'CI queue: no fix for #11 yet', body: 'Keep waiting, or skip it.',
      actions: [
        { label: 'Keep waiting', method: 'ci-queue-control', params: { repo: 'o/r', action: 'ack', pr: 11 }, cli: 'crow ci-queue ack --repo o/r --pr 11' },
        { label: 'Skip (hold it)', method: 'ci-queue-control', params: { repo: 'o/r', action: 'hold', pr: 11 } },
      ],
    }],
    events: [{ at: '2026-12-19T10:00:00Z', text: 'now running #11 Fix tab' }],
  }],
  ignored: [],
};

function load() {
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
  const opened = [];
  window.open = (url) => { opened.push(url); };
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  const ctx = dom.getInternalVMContext();
  try {
    vm.runInContext(loadClientSource() + epilogue + loadSettingsSource(), ctx, { filename: 'client.js' });
  } catch (e) {
    console.log('[load warn]', e.message);
  }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  const state = { config: {}, saved: [], calls: [], status: STATUS };
  T.setRpc((method, params) => {
    state.calls.push([method, params]);
    if (method === 'get-config') return Promise.resolve({ config: JSON.stringify(state.config), dev_root: '/dev' });
    if (method === 'set-config') { state.saved.push(JSON.parse(params.config)); return Promise.resolve({ config: params.config }); }
    if (method === 'get-ci-queue') return Promise.resolve(state.status);
    if (method === 'ci-queue-control' && state.controlFails) return Promise.reject(new Error('crowd says no'));
    if (method === 'ci-queue-control') return Promise.resolve({ ok: true, summary: 'held #' + params.pr });
    if (method === 'get-merge-train' || method === 'get-merge-train-comparison') {
      return Promise.resolve({ enabled: false, shadow: true, repos: [] });
    }
    if (method === 'set-autonomy') return Promise.resolve({ ok: true });
    return Promise.reject(new Error('not stubbed: ' + method));
  });
  return { T, window, doc: window.document, state, opened };
}

const settle = () => new Promise((r) => setImmediate(r));
const body = (doc) => doc.querySelector('.settings-body');
const board = (doc) => doc.getElementById('board');
const button = (root, label) => Array.from(root.querySelectorAll('button')).find((b) => b.textContent === label);
const rowFor = (doc, n) => Array.from(doc.querySelectorAll('.ciq-row'))
  .find((r) => r.querySelector('.ciq-pr') && r.querySelector('.ciq-pr').textContent === '#' + n);

(async () => {
  console.log('Settings → Experimental: the CI queue toggle');
  {
    const { T, doc, state } = load();
    await T.openSettings('experimental');
    await settle();
    const groups = Array.from(doc.querySelectorAll('.settings-body .st-group')).map((g) => g.textContent);
    check('a CI queue group', groups.includes('CI queue'));
    const toggle = doc.querySelector('.st-ci-queue-toggle');
    check('the toggle is there, off by default', !!toggle && !toggle.checked);
    check('its help names the CLI', /crow ci-queue set --enabled/.test(body(doc).textContent));
    const open = doc.querySelector('.st-ci-queue-open');
    check('it links to the queue, and no longer draws it', !!open && open.getAttribute('href') === '#/merge-train'
      && !state.calls.some(([m]) => m === 'get-ci-queue'));
    check('no "(experimental)" suffix', !/\(experimental\)/.test(body(doc).textContent));
    toggle.checked = true;
    toggle.onchange();
    const save = Array.from(doc.querySelectorAll('button')).find((b) => /^Save/.test(b.textContent));
    if (save) save.click();
    await settle(); await settle();
    const last = state.saved[state.saved.length - 1];
    check('saving writes ciQueue.enabled', !!last && last.ciQueue && last.ciQueue.enabled === true);
  }

  console.log('\nThe queue view');
  {
    const { T, doc, state } = load();
    T.selectBoard('merge-train');
    await settle(); await settle();
    check('get-ci-queue was read', state.calls.some(([m]) => m === 'get-ci-queue'));
    check('the repo is listed', /o\/r/.test(doc.querySelector('.ciq-repo-name').textContent));
    const holder = doc.querySelector('.ciq-holder');
    check('the holder row says its suite is running', !!holder && /suite running/.test(holder.textContent));
    const order = Array.from(doc.querySelectorAll('.ciq-queue .ciq-pr')).map((a) => a.textContent);
    check('the queue keeps its order', order.join(' ') === '#12 #16 #15 #17');
    check('next is marked', /next/.test(rowFor(doc, 12).textContent));
    check('a not-ready PR says why', /not ready: draft/.test(rowFor(doc, 15).textContent));
    check('Move first only on a ready PR that is not next',
      !button(rowFor(doc, 12), 'Move first') && !!button(rowFor(doc, 16), 'Move first') && !button(rowFor(doc, 15), 'Move first'));
    check('a held PR offers Release', !!button(rowFor(doc, 17), 'Release') && !button(rowFor(doc, 17), 'Hold'));
    check('a let-run PR offers Release', !!button(rowFor(doc, 18), 'Release'));
    check('an Ask me PR says so and offers Ship and Hold', /Ask me/.test(rowFor(doc, 14).textContent)
      && !!button(rowFor(doc, 14), 'Ship') && !!button(rowFor(doc, 14), 'Hold'));
    check('a PR on Hold says so and is never offered', /on Hold/.test(rowFor(doc, 19).textContent)
      && !rowFor(doc, 19).querySelector('button'));
    check('foreign ci:full PRs are reported', /#99 \(app\/dependabot\)/.test(board(doc).textContent));
    const decision = doc.querySelector('.ciq-decision');
    check('the open decision shows with its buttons', !!decision && !!button(decision, 'Keep waiting'));

    state.calls.length = 0;
    button(rowFor(doc, 16), 'Hold').click();
    await settle();
    const ctl = state.calls.find(([m]) => m === 'ci-queue-control');
    check('Hold calls ci-queue-control with repo, action and PR',
      !!ctl && ctl[1].repo === 'o/r' && ctl[1].action === 'hold' && ctl[1].pr === 16);
    await settle();
    check('…and reloads the queue', state.calls.some(([m]) => m === 'get-ci-queue'));

    state.calls.length = 0;
    button(rowFor(doc, 16), 'Move first').click();
    await settle();
    check('Move first is the order action', state.calls.some(([m, p]) => m === 'ci-queue-control' && p.action === 'order' && p.pr === 16));

    state.calls.length = 0;
    button(rowFor(doc, 14), 'Ship').click();
    await settle();
    check('Ship calls set-autonomy with the session',
      state.calls.some(([m, p]) => m === 'set-autonomy' && p.session_id === 'S14' && p.autonomy === 'ship'));
    button(rowFor(doc, 14), 'Hold').click();
    await settle();
    check('Hold calls set-autonomy too',
      state.calls.some(([m, p]) => m === 'set-autonomy' && p.session_id === 'S14' && p.autonomy === 'hold'));

    state.calls.length = 0;
    button(doc.querySelector('.ciq-repo-head'), 'Stop for this repo').click();
    await settle();
    check('Stop for this repo stops it', state.calls.some(([m, p]) => m === 'ci-queue-control' && p.action === 'stop' && p.pr === undefined));

    state.calls.length = 0;
    button(decision, 'Keep waiting').click();
    await settle();
    check('a decision button calls its RPC', state.calls.some(([m, p]) => m === 'ci-queue-control' && p.action === 'ack' && p.pr === 11));
  }

  console.log('\nA button that fails says so');
  {
    const { T, doc, state } = load();
    T.selectBoard('merge-train');
    await settle(); await settle();
    state.controlFails = true;
    button(rowFor(doc, 16), 'Hold').click();
    await settle(); await settle();
    check('the failure is on the page', /Failed: crowd says no/.test(doc.querySelector('.ciq-failed').textContent));
  }

  console.log('\nAn off queue is left out');
  {
    const { T, doc, state } = load();
    state.status = { enabled: false, repos: [], ignored: [], decisions: [] };
    T.selectBoard('merge-train');
    await settle(); await settle();
    check('no queue on the page', !/CI queue/.test(board(doc).textContent) && !doc.querySelector('.ciq-repo'));
  }

  console.log('\nNotification buttons');
  {
    const { T, doc, state, opened } = load();
    const kept = T.notifActions([
      { label: 'Hold', method: 'ci-queue-control', params: { repo: 'o/r', action: 'hold', pr: 3 } },
      { label: 'Evil', method: 'set-config', params: { config: '{}' } },
      { label: 'Open PR', url: 'https://github.com/o/r/pull/3' },
      { label: 'JS', url: 'javascript:alert(1)' },
      { method: 'ci-queue-control' },
    ]);
    check('only allowed RPCs and http(s) links survive', kept.map((a) => a.label).join(',') === 'Hold,Open PR');

    T.arm();
    await T.onServerNotify({
      event: 'ciQueueDecision', key: 'https://github.com/o/r/pull/3', title: 'CI queue: no fix for #3 yet', body: 'b',
      actions: [{ label: 'Skip (hold it)', method: 'ci-queue-control', params: { repo: 'o/r', action: 'hold', pr: 3 } },
        { label: 'Evil', method: 'set-config', params: {} }],
    });
    const entry = T.history().find((e) => e.event === 'ciQueueDecision');
    check('the decision reaches the history', !!entry);
    check('with its allowed actions only', !!entry && entry.actions.length === 1 && entry.actions[0].label === 'Skip (hold it)');

    state.calls.length = 0;
    let done = null;
    const b = T.notifActionButton(entry.actions[0], (s) => { done = s; });
    doc.body.appendChild(b);
    b.click();
    await settle();
    check('the button calls its RPC', state.calls.some(([m, p]) => m === 'ci-queue-control' && p.action === 'hold' && p.pr === 3));
    check('and reports the summary', done === 'held #3');

    const open = T.notifActionButton({ label: 'Open PR', url: 'https://github.com/o/r/pull/3' });
    open.click();
    check('a link button opens the PR', opened.includes('https://github.com/o/r/pull/3'));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
