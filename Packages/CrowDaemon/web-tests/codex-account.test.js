const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1875: Settings → Integrations → Codex, beside the Claude Code card. It
// shows which Codex account SDK sessions run as and its plan's 5-hour and
// weekly windows, from `agent-runtime-status`'s `codex_account`. crowd asks
// Codex itself (`account/read`, `account/rateLimits/read`) and never reads its
// credential files, and Crow never signs Codex in, so the card has no Sign in
// button: signed out, it says to run `codex login`. Every answer here is
// hand-written: no test signs a Codex in or reads a real account.
//
// Loader shape follows claude-signin.test.js: the real client + Settings
// scripts under jsdom, with `rpc` stubbed.

const epilogue = `
;globalThis.__t = {
  uiConfig,
  setRpc(fn) { rpc = fn; },
  openSettings: (tab) => window.openSettings(tab),
};
`;

const MARKUP = `<!doctype html><html><head><style>${fs.readFileSync(WEB + 'settings.css', 'utf8')}</style></head><body>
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

const ok = { found: true, version: '1', ok: true, warning: null, problem: null };
function runtime(account, over) {
  return Object.assign({
    ready: true,
    bundle: { present: true, protocol: 1, harnesses: ['claude', 'codex'] },
    node: ok, claude: ok, codex: Object.assign({}, ok, { version: '0.171.0' }),
    harnesses: { claude: true, codex: true },
    codex_account: account,
  }, over || {});
}
// Reset times ahead of the clock the card reads: a window that has reset is
// left out (crow#1875).
const SOON = new Date(Date.now() + 3 * 3600e3).toISOString();
const LATER = new Date(Date.now() + 5 * 86400e3).toISOString();
const SIGNED_IN = {
  state: 'signed_in', method: 'chatgpt', plan_type: 'pro', problem: null, checked_at: '2026-12-22T10:00:00Z',
  // Out of order on purpose, and a window the card doesn't name: 5-hour first.
  usage: [
    { window: 'seven_day', status: 'allowed', used_percent: 41.2, resets_at: LATER, observed_at: 'x' },
    { window: 'gpt-5:primary', status: 'allowed', used_percent: 3, resets_at: null, observed_at: 'x' },
    { window: 'five_hour', status: 'allowed', used_percent: 82.4, resets_at: SOON, observed_at: 'x' },
  ],
};
const SIGNED_OUT = {
  state: 'signed_out', method: null, plan_type: null, problem: null, checked_at: '2026-12-22T10:00:00Z', usage: [],
};

function load({ sdk = true, status } = {}) {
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
  T.uiConfig.sdkRuntimeEnabled = sdk;

  const state = { status };
  const calls = [];
  T.setRpc((method, params) => {
    calls.push({ method, params: params || {} });
    if (method === 'get-config') return Promise.resolve({ config: '{}', dev_root: '/dev' });
    if (method === 'list-agents') return Promise.resolve({ agents: [] });
    if (method === 'claude-auth-status') {
      return Promise.resolve({ accounts: [], claude_found: true, checked_at: '2026-12-22T10:00:00Z' });
    }
    if (method === 'agent-runtime-status') {
      try { return Promise.resolve(typeof state.status === 'function' ? state.status(params || {}) : state.status); }
      catch (e) { return Promise.reject(e); }
    }
    return Promise.reject(new Error('not stubbed: ' + method));
  });
  const doc = window.document;
  return { T, window, doc, calls, state };
}

async function settle(pred) {
  for (let i = 0; i < 200; i++) {
    if (pred()) return true;
    await Promise.resolve();
    await new Promise((r) => setImmediate(r));
  }
  return false;
}

const card = (doc) => doc.querySelector('.st-codex');
const text = (node, sel) => { const n = node && node.querySelector(sel); return n ? n.textContent : null; };
const btn = (root, label) => (root
  ? Array.from(root.querySelectorAll('button')).find((b) => b.textContent === label) || null
  : null);

async function open(h) {
  await h.T.openSettings('integrations');
  const shown = await settle(() => card(h.doc) && text(card(h.doc), '.st-claude-state') !== null);
  if (!shown) throw new Error('Codex card never rendered');
  return card(h.doc);
}

let pass = 0;
let fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name); }
};

(async () => {
  console.log('Signed in with ChatGPT:');
  {
    const h = load({ status: runtime(SIGNED_IN) });
    const c = await open(h);
    const groups = Array.from(h.doc.querySelectorAll('.st-group')).map((g) => g.textContent);
    check('the Codex card sits after Claude Code', groups.indexOf('Codex') === groups.indexOf('Claude Code') + 1);
    check('Signed in, dot on', text(c, '.st-claude-state') === 'Signed in' && c.querySelector('.st-claude-dot.on'));
    check('the method and plan', text(c, '.st-claude-sub') === 'ChatGPT · pro');
    check('5-hour and weekly usage, in that order', text(c, '.st-claude-usage') === '5-hour: 82% used · Weekly: 41% used');
    check('no Sign in button: Crow never signs Codex in', !btn(c, 'Sign in') && !btn(c, 'Sign out'));
    check('the help says Crow never reads its credentials', /never reads Codex's credential files/.test(c.textContent));
  }

  console.log('\nA window at its limit:');
  {
    const limited = Object.assign({}, SIGNED_IN, { usage: [
      { window: 'five_hour', status: 'rejected', used_percent: 100, resets_at: SOON },
    ] });
    const c = await open(load({ status: runtime(limited) }));
    check('says until when', /^5-hour: 100% used \(limit reached until .+\)$/.test(text(c, '.st-claude-usage')));
  }

  console.log('\nA window that has reset since its reading:');
  {
    const past = new Date(Date.now() - 60e3).toISOString();
    const seen = new Date(Date.now() - 3600e3).toISOString();
    const stale = Object.assign({}, SIGNED_IN, { usage: [
      { window: 'five_hour', status: 'rejected', used_percent: 100, resets_at: past, observed_at: seen },
      { window: 'seven_day', status: 'allowed', used_percent: 41, resets_at: LATER, observed_at: seen },
    ] });
    const c = await open(load({ status: runtime(stale) }));
    const line = text(c, '.st-claude-usage');
    check('the reset window is left out, with its "limit reached"', !/5-hour|limit reached/.test(line));
    check('the other window stays, with when it was read',
      line === 'Weekly: 41% used · as of ' + new Date(seen).toLocaleTimeString());
    const allReset = Object.assign({}, SIGNED_IN, { usage: [
      { window: 'five_hour', status: 'allowed', used_percent: 20, resets_at: past, observed_at: seen },
    ] });
    const r = await open(load({ status: runtime(allReset) }));
    check('every shown window reset: says so, and to Recheck',
      text(r, '.st-claude-usage') === 'Usage has reset since the last reading. Recheck to read it again.');
  }

  console.log('\nSigned out:');
  {
    const c = await open(load({ status: runtime(SIGNED_OUT) }));
    check('Not signed in, dot off', text(c, '.st-claude-state') === 'Not signed in' && !c.querySelector('.st-claude-dot.on'));
    check('says to run codex login', /Run `codex login` in a terminal on the machine running crowd/.test(c.textContent));
    check('no usage line', !c.querySelector('.st-claude-usage'));
    check('no Sign in button', !btn(c, 'Sign in'));
  }

  console.log('\nAn API key, and a provider that needs no sign-in:');
  {
    const key = Object.assign({}, SIGNED_OUT, { state: 'signed_in', method: 'apiKey' });
    const k = await open(load({ status: runtime(key) }));
    check('an API key: Signed in, no plan windows', text(k, '.st-claude-state') === 'Signed in'
      && text(k, '.st-claude-sub') === 'API key' && !k.querySelector('.st-claude-usage'));
    const none = await open(load({ status: runtime(Object.assign({}, SIGNED_OUT, { state: 'not_required' })) }));
    check('not required: says so', text(none, '.st-claude-state') === 'No sign-in needed');
  }

  console.log('\nNot asked, or the ask failed:');
  {
    const missing = await open(load({ status: runtime(null, {
      codex: { found: false, version: null, ok: false, warning: null, problem: null },
      harnesses: { claude: true, codex: false } }) }));
    check('no Codex: not found', /Codex \(`codex`\) was not found/.test(missing.textContent));
    const old = 'Codex 0.166.0 is older than 0.171.0, the oldest the Agent SDK runtime can start. Update Codex.';
    const tooOld = await open(load({ status: runtime(null, {
      codex: { found: true, version: '0.166.0', ok: false, warning: null, problem: old },
      harnesses: { claude: true, codex: false } }) }));
    check('a Codex it can\'t run: its reason', tooOld.textContent.indexOf(old) >= 0);
    const failed = await open(load({ status: runtime(Object.assign({}, SIGNED_OUT, {
      state: null, problem: "Codex didn't answer account/read in 12 s" })) }));
    check('a failed ask: Unknown, with the problem', text(failed, '.st-claude-state') === 'Unknown'
      && text(failed, '.st-claude-problem') === "Codex didn't answer account/read in 12 s");
  }

  console.log('\nRecheck asks with refresh:');
  {
    const h = load({ status: runtime(SIGNED_OUT) });
    const c = await open(h);
    h.state.status = runtime(SIGNED_IN);
    btn(c, 'Recheck').click();
    await settle(() => text(card(h.doc), '.st-claude-state') === 'Signed in');
    const asks = h.calls.filter((x) => x.method === 'agent-runtime-status');
    check('the last ask refreshes', asks.length >= 2 && asks[asks.length - 1].params.refresh === true);
    check('the card repaints signed in', text(card(h.doc), '.st-claude-state') === 'Signed in');
  }

  console.log('\nThe SDK runtime off:');
  {
    const h = load({ sdk: false, status: runtime(SIGNED_IN) });
    await h.T.openSettings('integrations');
    await settle(() => false);
    check('no Codex card', !card(h.doc));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
