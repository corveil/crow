const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1615: Settings → Experimental (About until crow#1786) shows the Agent
// SDK host check — the bundle,
// SDK, Node and Claude Code versions, a ready / not-ready line with the
// problem text, and a Recheck button that asks crowd with `refresh: true`.
// It renders the same `agent-runtime-status` payload `crow agents runtime-status`
// prints, so the two can't disagree.
//
// Loader shape follows about-sha-link.test.js: the real app.js + settings
// scripts under jsdom, with `rpc` stubbed.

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

const READY = {
  bundle: {
    present: true, protocol: 1, sdk_version: '0.3.332', claude_code_version: '2.1.332',
    node_min: '18.14.0', problem: null,
  },
  node: { found: true, version: 'v22.11.0', ok: true, warning: null, problem: null },
  claude: { found: true, version: '2.1.339', ok: true, warning: null, problem: null },
  ready: true,
};

const NOT_READY = {
  bundle: { present: false, protocol: null, sdk_version: null, claude_code_version: null, node_min: null,
    problem: 'The Agent SDK runtime bundle is missing: this crowd was built without npm.' },
  node: { found: true, version: 'v18.13.0', ok: false, warning: null,
    problem: 'Node v18.13.0 is older than 18.14.0, the oldest the Agent SDK runtime runs on.' },
  claude: { found: true, version: '2.1.300', ok: true,
    warning: 'Claude Code 2.1.300 is older than 2.1.332, the version this Agent SDK is built against.',
    problem: null },
  ready: false,
};

// `runtime` answers agent-runtime-status (a function of its params), or throws.
function load(runtime) {
  const dom = new JSDOM(MARKUP, {
    runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/',
  });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {},
      set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 0;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.fetch = () => Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) });
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

  const ctx = dom.getInternalVMContext();
  try {
    vm.runInContext(loadClientSource() + epilogue + loadSettingsSource(), ctx, { filename: 'app+settings.js' });
  } catch (e) {
    console.log('[load warn]', e.message);
  }
  const T = ctx.__t;
  if (!T) throw new Error('epilogue did not run');
  const calls = [];
  T.setRpc((method, params) => {
    if (method === 'get-config') return Promise.resolve({ config: '{}', dev_root: '/dev' });
    if (method === 'agent-runtime-status') {
      calls.push(params || {});
      try { return Promise.resolve(runtime(params || {})); } catch (e) { return Promise.reject(e); }
    }
    return Promise.reject(new Error('not stubbed: ' + method));
  });
  return { T, window, calls };
}

async function settle(window, pred) {
  for (let i = 0; i < 100; i++) {
    if (pred()) return true;
    await Promise.resolve();
    await new Promise((r) => setImmediate(r));
  }
  return false;
}

function rows(window) {
  const out = {};
  const dts = window.document.querySelectorAll('.st-runtime-rows dt');
  for (const dt of dts) {
    const dd = dt.nextElementSibling;
    out[dt.textContent] = { text: dd.textContent, bad: dd.classList.contains('st-runtime-bad') };
  }
  return out;
}

let pass = 0;
let fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name); }
};

(async () => {
  console.log('A ready host:');
  {
    const { T, window, calls } = load(() => READY);
    await T.openSettings('experimental');
    const state = () => window.document.querySelector('.st-runtime-state');
    await settle(window, () => state() && state().textContent !== 'Checking…');
    const groups = [...window.document.querySelectorAll('.st-group')].map((g) => g.textContent);
    check('the host check group is there, after the runtime controls',
      groups.indexOf('Agent SDK host check') > groups.indexOf('Agent SDK runtime')
        && groups.indexOf('Agent SDK runtime') >= 0);
    check('the first ask uses the cache', calls.length === 1 && !calls[0].refresh);
    check('state reads Ready', state().textContent === 'Ready');
    check('state is styled ready', state().classList.contains('st-runtime-ready'));
    const r = rows(window);
    check('bundle protocol', r.Bundle && r.Bundle.text === 'protocol 1' && !r.Bundle.bad);
    check('SDK version', r['Agent SDK'] && r['Agent SDK'].text === '0.3.332');
    check('built-for Claude Code version', r['Built for'] && r['Built for'].text === 'Claude Code 2.1.332');
    check('Node version and floor', r.Node && r.Node.text === 'v22.11.0 (needs 18.14.0 or newer)' && !r.Node.bad);
    check('Claude Code version', r['Claude Code'] && r['Claude Code'].text === '2.1.339');
    check('no warning line', window.document.querySelector('.st-runtime-warn').hidden === true);
  }

  console.log('\nRecheck asks crowd to check again:');
  {
    let answer = NOT_READY;
    const { T, window, calls } = load(() => answer);
    await T.openSettings('experimental');
    const state = () => window.document.querySelector('.st-runtime-state');
    await settle(window, () => state() && state().textContent !== 'Checking…');
    const btn = [...window.document.querySelectorAll('button')].find((b) => b.textContent === 'Recheck');
    check('there is a Recheck button', !!btn);
    answer = READY;
    btn.onclick();
    check('the button is disabled while checking', btn.disabled === true);
    await settle(window, () => state().textContent === 'Ready');
    check('Recheck sends refresh: true', calls.length === 2 && calls[1].refresh === true);
    check('the new result is shown', state().textContent === 'Ready');
    check('the button comes back', btn.disabled === false);
  }

  console.log('\nA host that is not ready says why:');
  {
    const { T, window } = load(() => NOT_READY);
    await T.openSettings('experimental');
    const state = () => window.document.querySelector('.st-runtime-state');
    await settle(window, () => state() && state().textContent !== 'Checking…');
    check('state reads Not ready', state().textContent.startsWith('Not ready: '));
    check('the problems are in it',
      state().textContent.includes('bundle is missing') && state().textContent.includes('v18.13.0 is older'));
    check('state is styled not-ready', state().classList.contains('st-runtime-notready'));
    const warn = window.document.querySelector('.st-runtime-warn');
    check('the Claude Code warning shows', warn.hidden === false && warn.textContent.includes('2.1.300'));
    const r = rows(window);
    check('missing bundle row', r.Bundle && r.Bundle.text === 'missing' && r.Bundle.bad);
    check('no SDK rows without a bundle', !r['Agent SDK'] && !r['Built for']);
    check('old Node is marked', r.Node && r.Node.bad && r.Node.text === 'v18.13.0');
    check('an old Claude Code is not marked bad', r['Claude Code'] && !r['Claude Code'].bad);
  }

  console.log('\nA failed RPC still reports something:');
  {
    const { T, window } = load(() => { throw new Error('boom'); });
    await T.openSettings('experimental');
    const state = () => window.document.querySelector('.st-runtime-state');
    await settle(window, () => state() && state().textContent !== 'Checking…');
    check('unavailable message', state().textContent === 'Runtime check unavailable: boom');
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
