const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource, loadSettingsSource } = require('./load-client');

// crow#2044: Settings → Integrations → Antigravity, after the Grok Build card
// and drawn from the same `agent-runtime-status` answer (`antigravity_account`).
// Sessions run as the user's own sign-in: Crow never reads its token and never
// signs Antigravity in, so the card has no Sign in button and gives the command
// to run. Every answer here is hand-written: no test runs `agy` or reads a real
// account.
//
// Loader shape follows codex-account.test.js.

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
    bundle: { present: true, protocol: 1, harnesses: ['claude', 'codex', 'opencode', 'grok', 'antigravity'] },
    node: ok, claude: ok, codex: ok, opencode: ok, grok: ok, antigravity: Object.assign({}, ok, { version: '1.6.5' }),
    harnesses: { claude: true, codex: true, opencode: true, grok: true, antigravity: true },
    codex_account: null, opencode_account: null, grok_account: null, antigravity_account: account,
  }, over || {});
}
const account = (state, over) => Object.assign({
  state, sign_in_command: 'agy login', problem: null, checked_at: '2026-12-28T10:00:00Z',
}, over || {});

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

const card = (doc) => doc.querySelector('.st-antigravity');
const text = (node, sel) => { const n = node && node.querySelector(sel); return n ? n.textContent : null; };
const btn = (root, label) => (root
  ? Array.from(root.querySelectorAll('button')).find((b) => b.textContent === label) || null
  : null);

async function open(h) {
  await h.T.openSettings('integrations');
  const shown = await settle(() => card(h.doc) && text(card(h.doc), '.st-claude-state') !== null);
  if (!shown) throw new Error('Antigravity card never rendered');
  return card(h.doc);
}

let pass = 0;
let fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name); }
};

(async () => {
  console.log('Signed in:');
  {
    const h = load({ status: runtime(account('signed_in')) });
    const c = await open(h);
    const groups = Array.from(h.doc.querySelectorAll('.st-group')).map((g) => g.textContent);
    check('the Antigravity card sits after Grok Build', groups.indexOf('Antigravity') === groups.indexOf('Grok Build') + 1);
    check('Signed in, dot on', text(c, '.st-claude-state') === 'Signed in' && !!c.querySelector('.st-claude-dot.on'));
    check('with its version', text(c, '.st-claude-sub') === 'Version 1.6.5');
    check('no Sign in button: Crow never signs Antigravity in', !btn(c, 'Sign in') && !btn(c, 'Sign out'));
    check('the help says Crow never reads its token', /never asks for or reads its token/.test(c.textContent));
    check('no command to run', !text(c, '.st-opencode-command'));
    check('one read fills all the cards', h.calls.filter((x) => x.method === 'agent-runtime-status').length === 1);
  }

  console.log('\nSigned out:');
  {
    const c = await open(load({ status: runtime(account('signed_out')) }));
    check('Not signed in, dot off', text(c, '.st-claude-state') === 'Not signed in' && !c.querySelector('.st-claude-dot.on'));
    check('the command that signs in', text(c, '.st-opencode-command') === 'agy login');
    check('and when none is needed', /An API key of your own needs no sign-in/.test(c.textContent));
    check('and that a gateway is no way round it', /A workspace with a gateway can't run Antigravity/.test(c.textContent));
  }

  console.log('\nNot asked, or the ask failed:');
  {
    const missing = await open(load({ status: runtime(null, {
      antigravity: { found: false, version: null, ok: false, warning: null, problem: null } }) }));
    check('no Antigravity: not found', /Antigravity \(`agy`\) was not found/.test(missing.textContent));
    const old = 'Antigravity 1.5.9 is older than 1.6.1. Update it.';
    const tooOld = await open(load({ status: runtime(null, {
      antigravity: { found: true, version: '1.5.9', ok: false, warning: null, problem: old } }) }));
    check('an Antigravity it can\'t run: its reason', tooOld.textContent.indexOf(old) >= 0);
    const olderCrowd = await open(load({ status: runtime(undefined, { antigravity: undefined }) }));
    check('a crowd that doesn\'t report it: not checked', text(olderCrowd, '.st-claude-state') === 'Not checked');
    const failed = await open(load({ status: runtime(account(null, { problem: "Antigravity didn't answer in 20 s" })) }));
    check('a failed ask: Unknown, with the problem', text(failed, '.st-claude-state') === 'Unknown'
      && text(failed, '.st-claude-problem') === "Antigravity didn't answer in 20 s");
  }

  console.log('\nRecheck asks with refresh, and every card repaints:');
  {
    const h = load({ status: runtime(account('signed_out')) });
    const c = await open(h);
    h.state.status = runtime(account('signed_in'));
    btn(c, 'Recheck').click();
    check('all four buttons wait', h.doc.querySelectorAll('.st-codex button[disabled], .st-opencode button[disabled], '
      + '.st-grok button[disabled], .st-antigravity button[disabled]').length === 4);
    await settle(() => text(card(h.doc), '.st-claude-state') === 'Signed in');
    const asks = h.calls.filter((x) => x.method === 'agent-runtime-status');
    check('the last ask refreshes', asks[asks.length - 1].params.refresh === true);
    check('the card repaints signed in', text(card(h.doc), '.st-claude-state') === 'Signed in');
  }

  console.log('\nThe SDK runtime off:');
  {
    const h = load({ sdk: false, status: runtime(account('signed_in')) });
    await h.T.openSettings('integrations');
    await settle(() => false);
    check('no Antigravity card', !card(h.doc));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
