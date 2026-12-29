const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource, loadSettingsSource } = require('./load-client');

// crow#2037: Settings → Integrations → OpenCode, after the Codex card and
// drawn from the same `agent-runtime-status` answer (`opencode_account`).
// Crow's OpenCode keeps its own sign-ins, apart from the user's: Crow never
// reads or copies those and never signs OpenCode in, so the card has no Sign
// in button and gives the command to run. Every answer here is hand-written:
// no test signs an OpenCode in or reads a real account.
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
const COMMAND = 'OPENCODE_DB="$HOME/.local/share/crow/opencode/crow.db" XDG_DATA_HOME="$HOME/.local/share/crow/opencode/data" '
  + 'opencode auth login --standalone';
function runtime(account, over) {
  return Object.assign({
    ready: true,
    bundle: { present: true, protocol: 1, harnesses: ['claude', 'codex', 'opencode'] },
    node: ok, claude: ok, codex: ok, opencode: Object.assign({}, ok, { version: '2.6.7' }),
    harnesses: { claude: true, codex: true, opencode: true },
    codex_account: null, opencode_account: account,
  }, over || {});
}
const account = (state, over) => Object.assign({
  state, providers: [], sign_in_command: COMMAND, problem: null, checked_at: '2026-12-28T10:00:00Z',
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

const card = (doc) => doc.querySelector('.st-opencode');
const text = (node, sel) => { const n = node && node.querySelector(sel); return n ? n.textContent : null; };
const btn = (root, label) => (root
  ? Array.from(root.querySelectorAll('button')).find((b) => b.textContent === label) || null
  : null);

async function open(h) {
  await h.T.openSettings('integrations');
  const shown = await settle(() => card(h.doc) && text(card(h.doc), '.st-claude-state') !== null);
  if (!shown) throw new Error('OpenCode card never rendered');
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
    const h = load({ status: runtime(account('signed_in', { providers: [
      { name: 'Anthropic', source: 'stored', variable: null },
      { name: 'OpenAI', source: 'environment', variable: 'OPENAI_API_KEY' }] })) });
    const c = await open(h);
    const groups = Array.from(h.doc.querySelectorAll('.st-group')).map((g) => g.textContent);
    check('the OpenCode card sits after Codex', groups.indexOf('OpenCode') === groups.indexOf('Codex') + 1);
    check('Signed in, dot on', text(c, '.st-claude-state') === 'Signed in' && !!c.querySelector('.st-claude-dot.on'));
    check('the providers, and where a key from the environment is',
      text(c, '.st-claude-sub') === 'Anthropic · OpenAI (from OPENAI_API_KEY)');
    check('no Sign in button: Crow never signs OpenCode in', !btn(c, 'Sign in') && !btn(c, 'Sign out'));
    check('the help says its sign-ins are apart from yours', /keeps its own, apart from yours/.test(c.textContent));
    check('one read fills both cards', h.calls.filter((x) => x.method === 'agent-runtime-status').length === 1);
  }

  console.log('\nSigned out:');
  {
    const c = await open(load({ status: runtime(account('signed_out')) }));
    check('Not signed in, dot off', text(c, '.st-claude-state') === 'Not signed in' && !c.querySelector('.st-claude-dot.on'));
    check('the command that signs in to Crow\'s', text(c, '.st-opencode-command') === COMMAND);
    check('and when none is needed', /A workspace with a gateway, .* needs no sign-in/.test(c.textContent));
  }

  console.log('\nOnly a key in the environment:');
  {
    const c = await open(load({ status: runtime(account('environment', {
      providers: [{ name: 'OpenAI', source: 'environment', variable: 'OPENAI_API_KEY' }] })) }));
    check('says so, dot on', text(c, '.st-claude-state') === 'Key from the environment' && !!c.querySelector('.st-claude-dot.on'));
  }

  console.log('\nNot asked, or the ask failed:');
  {
    const missing = await open(load({ status: runtime(null, {
      opencode: { found: false, version: null, ok: false, warning: null, problem: null } }) }));
    check('no OpenCode: not found', /OpenCode \(`opencode`\) was not found/.test(missing.textContent));
    const old = 'OpenCode 1.1.29 is older than 2.6.7, the oldest the Agent SDK runtime can start. Update OpenCode.';
    const tooOld = await open(load({ status: runtime(null, {
      opencode: { found: true, version: '1.1.29', ok: false, warning: null, problem: old } }) }));
    check('an OpenCode it can\'t run: its reason', tooOld.textContent.indexOf(old) >= 0);
    const olderCrowd = await open(load({ status: runtime(undefined, { opencode: undefined }) }));
    check('a crowd that doesn\'t report it: not checked', text(olderCrowd, '.st-claude-state') === 'Not checked');
    const failed = await open(load({ status: runtime(account(null, { problem: "OpenCode didn't answer in 12 s" })) }));
    check('a failed ask: Unknown, with the problem', text(failed, '.st-claude-state') === 'Unknown'
      && text(failed, '.st-claude-problem') === "OpenCode didn't answer in 12 s");
  }

  console.log('\nRecheck asks with refresh, and both cards repaint:');
  {
    const h = load({ status: runtime(account('signed_out')) });
    const c = await open(h);
    h.state.status = runtime(account('signed_in'));
    btn(c, 'Recheck').click();
    check('both buttons wait', h.doc.querySelectorAll('.st-codex button[disabled], .st-opencode button[disabled]').length === 2);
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
    check('no OpenCode card', !card(h.doc));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
