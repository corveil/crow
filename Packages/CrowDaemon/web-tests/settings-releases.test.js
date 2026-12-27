const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#2016: Settings → Integrations → Releases, the version URLs in the
// release recipes, each read only after the operator allowed it here.
// Runs the real client + Settings scripts under jsdom with `rpc` stubbed.

const epilogue = `
;globalThis.__t = {
  uiConfig,
  setRpc(fn) { rpc = fn; },
  openSettings: (tab) => window.openSettings(tab),
};
`;

const MARKUP = `<!doctype html><html><body>
  <div id="app"><aside id="sidebar"></aside><main id="detail">
    <header id="detail-header"></header><div id="tabbar"></div>
    <div id="terminal-wrap"><div id="terminal"></div></div><div id="board"></div>
    <div id="detail-empty"><div class="empty-msg"></div></div>
  </main></div><div id="statusbar"></div></body></html>`;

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
async function settle() { for (let i = 0; i < 20; i++) await new Promise((r) => setImmediate(r)); }

async function open({ local = true, urls = [], unreadable = [] } = {}) {
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {},
      set binaryType(v) {} };
  };
  window.WebSocket.OPEN = 1;
  window.setInterval = () => 0;
  window.setTimeout = () => 0;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.fetch = (url) => (String(url).startsWith('/auth/context')
    ? Promise.resolve({ ok: true, json: () => Promise.resolve({ local }) })
    : Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) }));
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  const ctx = dom.getInternalVMContext();
  vm.runInContext(loadClientSource() + epilogue + loadSettingsSource(), ctx, { filename: 'app+settings.js' });
  const T = ctx.__t;
  const state = { urls, fail: null, calls: [] };
  T.setRpc(async (method, params) => {
    state.calls.push({ method, params });
    if (method === 'get-config') return { config: '{}', dev_root: '/dev' };
    if (method === 'list-agents') return { agents: [] };
    if (method === 'release-urls') return { urls: state.urls, unreadable };
    if (method === 'release-version-url-allow') {
      if (state.fail) throw new Error(state.fail);
      state.urls = state.urls.map((u) => (u.url === params.url && u.repo === params.repo
        ? Object.assign({}, u, { allowed: params.allowed }) : u));
      return { urls: state.urls, unreadable };
    }
    throw new Error('not stubbed: ' + method);
  });
  await T.openSettings('integrations');
  await settle();
  const doc = window.document;
  return {
    state,
    card: () => doc.querySelector('.st-release-urls'),
    rows: () => [...doc.querySelectorAll('.st-release-url .st-row-main')].map((r) => r.textContent),
    button: (text) => [...doc.querySelectorAll('.st-release-urls button')].find((b) => b.textContent === text) || null,
    note: () => doc.querySelector('.st-release-urls-note').textContent,
    called: () => state.calls.filter((c) => c.method === 'release-version-url-allow').map((c) => c.params),
  };
}

(async () => {
  const url = 'https://api.example.com/version';
  const row = (more) => Object.assign({ repo: 'acme/api', url, in_recipe: true, allowed: false, allowed_at: null }, more);

  console.log('Allowing a version URL');
  {
    const h = await open();
    check('none: it says so', /No recipe names a version URL/.test(h.card().textContent));
  }
  {
    const h = await open({ urls: [row()] });
    check('the whole address shows, and that it is not read', h.rows()[0].includes(url) && /Not allowed/.test(h.rows()[0]));
    eq('nothing is allowed by looking', h.called(), []);
    h.state.fail = 'the recipe of acme/api has no version URL';
    h.button('Allow').click();
    await settle();
    check('a refusal shows', h.note().includes('has no version URL') && !!h.button('Allow'));
    h.state.fail = null;
    h.button('Allow').click();
    await settle();
    eq('repo, address and yes go to crowd', h.called().pop(), { repo: 'acme/api', url, allowed: true });
    check('it is allowed', /Crow may read it/.test(h.rows()[0]));
    h.button('Stop reading').click();
    await settle();
    eq('and can be stopped', h.called().pop(), { repo: 'acme/api', url, allowed: false });
  }

  console.log('\nFrom a phone, and odd rows');
  {
    const h = await open({
      local: false, urls: [row({ repo: '<b>x</b>' }), row({ url: url + '2', in_recipe: false, allowed: true })],
      unreadable: [{ name: 'acme/web', reason: 'its file was moved' }],
    });
    check('a signed-in phone can allow one', !!h.button('Allow'));
    check('names are text', h.rows()[0].startsWith('<b>x</b>'));
    check('an address the recipe dropped is marked', /no longer in the recipe/.test(h.rows()[1]));
    check('a damaged list is named', /acme\/web: its file was moved/.test(h.card().textContent));
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
