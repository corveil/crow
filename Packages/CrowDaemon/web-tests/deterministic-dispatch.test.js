const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1804, moved in crow#1854: Settings → Experimental has the
// deterministic dispatch toggle in its own group, off by default, and it
// round-trips `deterministicDispatch.enabled` through set-config — the key
// `crow automation set --deterministic-dispatch` writes. Settings → Automation
// no longer shows it.

const epilogue = `
;globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  openSettings: (tab) => window.openSettings(tab),
  classify: (event, key) => classifyNotification(event, key),
  navigate: (entry) => navigateToNotification(entry),
  setSessions(v) { sessions = v; },
  spySelect(fn) { selectSession = fn; },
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

function load(config) {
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
    vm.runInContext(loadClientSource() + epilogue + loadSettingsSource(), ctx, { filename: 'client.js' });
  } catch (e) {
    console.log('[load warn]', e.message);
  }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  const state = { config, saved: [] };
  T.setRpc((method, params) => {
    if (method === 'get-config') return Promise.resolve({ config: JSON.stringify(state.config), dev_root: '/dev' });
    if (method === 'set-config') { state.saved.push(JSON.parse(params.config)); return Promise.resolve({ config: params.config }); }
    return Promise.reject(new Error('not stubbed: ' + method));
  });
  return { T, doc: window.document, state };
}

const settle = () => new Promise((r) => setImmediate(r));
const body = (doc) => doc.querySelector('.settings-body');

(async () => {
  console.log('Settings → Experimental: the deterministic dispatch toggle');
  {
    const { T, doc, state } = load({});
    await T.openSettings('experimental');
    await settle();
    const toggle = doc.querySelector('.st-deterministic-dispatch-toggle');
    check('the toggle is there, off for a config without the block', !!toggle && !toggle.checked);
    check('it has its own Deterministic dispatch group',
      Array.from(doc.querySelectorAll('.settings-body *')).some((n) => n.children.length === 0 && n.textContent.trim() === 'Deterministic dispatch'));
    check('its help names the CLI', /crow automation set --deterministic-dispatch/.test(body(doc).textContent));
    toggle.checked = true;
    toggle.onchange();
    const save = Array.from(doc.querySelectorAll('button')).find((b) => /^Save/.test(b.textContent));
    if (save) save.click();
    await settle(); await settle();
    const last = state.saved[state.saved.length - 1];
    check('saving writes deterministicDispatch.enabled',
      !!last && last.deterministicDispatch && last.deterministicDispatch.enabled === true);
  }

  console.log('\nSettings → Automation no longer shows it');
  {
    const { T, doc } = load({ deterministicDispatch: { enabled: true } });
    await T.openSettings('automation');
    await settle();
    check('the Automation tab rendered', /Auto-launch workspaces/.test(body(doc).textContent));
    check('no toggle there', !doc.querySelector('.st-deterministic-dispatch-toggle'));
    check('and no mention of it', !/Deterministic dispatch/i.test(body(doc).textContent));
  }

  console.log('\nAn enabled flag reads as on');
  {
    const { T, doc } = load({ deterministicDispatch: { enabled: true } });
    await T.openSettings('experimental');
    await settle();
    const toggle = doc.querySelector('.st-deterministic-dispatch-toggle');
    check('checked', !!toggle && toggle.checked);
  }

  // crow#1806 review: a failed dispatch's notification is keyed on the fallback
  // Manager crowd created a moment earlier, before the sidebar has polled it.
  console.log('\nA fallback Manager\'s notification opens it before the sidebar knows it');
  {
    const { T } = load({});
    const id = 'FA11BACC-0000-0000-0000-000000001806';
    const selected = [];
    let listed = 0;
    T.spySelect((sid) => { selected.push(sid); });
    T.setSessions([]);
    T.setRpc((method) => {
      if (method === 'list-sessions') {
        listed++;
        return Promise.resolve({ sessions: [{ id, name: 'setup api-45', kind: 'manager', status: 'active' }] });
      }
      return Promise.reject(new Error('not stubbed: ' + method));
    });
    const entry = T.classify('autoWorkspaceCreated', id);
    check('an automation event keyed on an unknown session id is a session entry',
      entry.kind === 'session' && entry.target === id);
    T.navigate(entry);
    await settle(); await settle();
    check('clicking it refreshes the session list once', listed === 1);
    check('and selects the new Manager', selected.length === 1 && selected[0] === id);

    const url = T.classify('autoWorkspaceCreated', 'https://github.com/acme/api/issues/45');
    check('an issue-URL key still opens the URL', url.kind === 'url');
    check('a config key still has no target', T.classify('configReloaded', 'config').kind === 'none');

    selected.length = 0;
    T.setRpc(() => Promise.resolve({ sessions: [] }));
    T.navigate({ kind: 'session', target: 'DEADBEEF-0000-0000-0000-000000000000' });
    await settle(); await settle();
    check('an id no list knows is never selected', selected.length === 0);
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
