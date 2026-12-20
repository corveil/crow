const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1804: Settings → Automation has the experimental deterministic
// dispatch toggle, off by default and labelled experimental, and it
// round-trips `deterministicDispatch.enabled` through set-config — the key
// `crow automation set --deterministic-dispatch` writes.

const epilogue = `
;globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  openSettings: (tab) => window.openSettings(tab),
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
  console.log('Settings → Automation: the deterministic dispatch toggle');
  {
    const { T, doc, state } = load({});
    await T.openSettings('automation');
    await settle();
    const toggle = doc.querySelector('.st-deterministic-dispatch-toggle');
    check('the toggle is there, off for a config without the block', !!toggle && !toggle.checked);
    check('it is labelled experimental', /Deterministic dispatch \(experimental\)/.test(body(doc).textContent));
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

  console.log('\nAn enabled flag reads as on');
  {
    const { T, doc } = load({ deterministicDispatch: { enabled: true } });
    await T.openSettings('automation');
    await settle();
    const toggle = doc.querySelector('.st-deterministic-dispatch-toggle');
    check('checked', !!toggle && toggle.checked);
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
