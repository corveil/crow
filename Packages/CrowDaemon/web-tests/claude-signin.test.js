const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1616: Settings → Integrations → Claude Code. The card shows which Claude
// account(s) Agent SDK sessions run as and signs them in and out through
// crowd's `claude-auth-*` RPCs, which run Claude Code's own `claude auth
// login` / `logout`. Runs the real client + Settings scripts under jsdom with
// `rpc` stubbed (the about-runtime.test.js loader), and a fake /rpc socket so
// the `claude-auth-changed` push goes through rpc.js's real dispatch.
//
// Covers: shown only while the SDK runtime flag is on; signed-in / signed-out
// rendering and the usage line; the method picker and the callback choice
// (read from uiConfig.isLocal when sign-in starts); the code field; the
// sign-in link rule (claudeSignInURL) and what happens to a link that fails
// it; the push; and the phone (360px) layout rules.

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

const SIGNED_IN = {
  account: 'default', name: 'Default', default: true, workspaces: [],
  signed_in: true, method: 'subscription', label: 'Claude Max Subscription',
  email: 'dev@example.com', organization: null, subscription_type: 'max',
  token_source: 'claude.ai', api_key_source: null, api_provider: 'firstParty',
  // Keys out of order on purpose: the line reads 5-hour first regardless.
  usage: { rate_limits_available: true, rate_limits: {
    seven_day: { utilization: 9.6, resets_at: '2026-12-12T00:00:00Z' },
    five_hour: { utilization: 42.4, resets_at: null },
    seven_day_opus: null,
    seven_day_sonnet: { utilization: null, resets_at: null },
  } },
  signing_in: false, problem: null,
};
const SIGNED_OUT = {
  account: 'dir-0a1b2c', name: 'Acme, Beta', default: false, workspaces: ['Acme', 'Beta'],
  signed_in: false, method: null, label: null, email: null, organization: null,
  subscription_type: null, token_source: null, api_key_source: null, api_provider: null,
  usage: null, signing_in: false, problem: null,
};
const NO_USAGE = Object.assign({}, SIGNED_IN, {
  account: 'dir-ffff', name: 'Gamma', default: false, workspaces: ['Gamma'],
  method: 'api_key', label: 'Claude API Key', email: 'api@example.com', usage: null,
});
const PROBLEM = Object.assign({}, SIGNED_OUT, {
  account: 'dir-dead', name: 'Delta', workspaces: ['Delta'],
  problem: 'Claude Code (`claude`) was not found.',
});

function status(accounts, checkedAt) {
  return { accounts, claude_found: true, checked_at: checkedAt || '2026-12-08T10:00:00Z' };
}

const GOOD_URL = 'https://claude.ai/oauth/authorize?code=true&client_id=abc&state=xyz';

function deferred() {
  let resolve, reject;
  const p = new Promise((a, b) => { resolve = a; reject = b; });
  return { p, resolve, reject };
}

function load({ sdk = true, local = true, accounts = [SIGNED_IN, SIGNED_OUT] } = {}) {
  const dom = new JSDOM(MARKUP, {
    runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/',
  });
  const { window } = dom;
  const sockets = [];
  window.WebSocket = function (url) {
    const s = { url, readyState: 0, send() {}, close() {} };
    for (const k of ['onopen', 'onmessage', 'onclose', 'onerror']) {
      Object.defineProperty(s, k, { set(fn) { s['_' + k] = fn; } });
    }
    Object.defineProperty(s, 'binaryType', { set() {} });
    sockets.push(s);
    return s;
  };
  window.WebSocket.OPEN = 1;
  window.setInterval = () => 0;
  window.setTimeout = () => 0;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.fetch = (url) => {
    if (String(url).startsWith('/auth/context')) {
      return Promise.resolve({ ok: true, json: () => Promise.resolve({ local: !!local }) });
    }
    return Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) });
  };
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
  // Boot's own config load never finishes (the socket never opens), so these stick.
  T.uiConfig.sdkRuntimeEnabled = sdk;
  T.uiConfig.isLocal = local;

  const state = { status: status(accounts) };
  const calls = [];
  const handlers = {
    'get-config': () => ({ config: '{}', dev_root: '/dev' }),
    'list-agents': () => ({ agents: [] }),
    'claude-auth-status': () => state.status,
    'claude-auth-login-start': () => ({ flow_id: 'flow-1', url: GOOD_URL, accepts_code: true }),
    'claude-auth-login-code': () => ({ accepted: true }),
    'claude-auth-login-cancel': () => ({ cancelled: true }),
    'claude-auth-logout': () => ({ signed_out: true }),
  };
  T.setRpc((method, params, opts) => {
    calls.push({ method, params: params || {}, opts: opts || {} });
    const h = handlers[method];
    if (!h) return Promise.reject(new Error('not stubbed: ' + method));
    try { return Promise.resolve(h(params || {})); } catch (e) { return Promise.reject(e); }
  });
  // Deliver a server notification through rpc.js's real onmessage.
  function push(method, params) {
    const s = sockets.find((x) => /\/rpc$/.test(x.url) && x._onmessage);
    if (!s) throw new Error('no /rpc socket');
    s._onmessage({ data: JSON.stringify({ jsonrpc: '2.0', method, params }) });
  }
  const doc = window.document;
  const of = (m) => calls.filter((c) => c.method === m);
  return { T, window, doc, calls, of, handlers, state, push };
}

async function settle(pred) {
  for (let i = 0; i < 200; i++) {
    if (pred()) return true;
    await Promise.resolve();
    await new Promise((r) => setImmediate(r));
  }
  return false;
}
const flush = () => settle(() => false).then(() => {});
const drain = async () => { for (let i = 0; i < 10; i++) await new Promise((r) => setImmediate(r)); };

const card = (doc) => doc.querySelector('.st-claude');
const row = (doc, id) => Array.from(doc.querySelectorAll('.st-claude-account'))
  .find((r) => r.dataset.account === id) || null;
const btn = (root, text) => (root
  ? Array.from(root.querySelectorAll('button')).find((b) => b.textContent === text) || null
  : null);
const groups = (doc) => Array.from(doc.querySelectorAll('.st-group')).map((g) => g.textContent);

async function openCard(h) {
  await h.T.openSettings('integrations');
  const ok = await settle(() => row(h.doc, 'default'));
  if (!ok) throw new Error('Claude Code card never rendered its accounts');
}

// Sign in → (optionally pick a method) → Continue, then wait for the flow to
// leave the starting phase.
async function startSignIn(h, id, method) {
  btn(row(h.doc, id), 'Sign in').click();
  if (method) {
    const radio = row(h.doc, id).querySelector('input[type=radio][value="' + method + '"]');
    radio.click();
  }
  const before = h.of('claude-auth-login-start').length;
  btn(row(h.doc, id), 'Continue').click();
  await settle(() => h.of('claude-auth-login-start').length > before
    && !/Starting sign-in/.test(row(h.doc, id).textContent));
  return h.of('claude-auth-login-start').slice(-1)[0];
}

function visible(window, node) {
  if (!node || !node.isConnected) return false;
  for (let n = node; n && n.nodeType === 1; n = n.parentElement) {
    if (n.hidden || window.getComputedStyle(n).display === 'none') return false;
  }
  return true;
}

let pass = 0;
let fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name); }
};

(async () => {
  console.log('Shown only while the SDK runtime flag is on:');
  {
    const h = load({ sdk: false });
    await h.T.openSettings('integrations');
    await settle(() => h.doc.querySelector('.st-corveil-status'));
    check('flag off: no card', !card(h.doc));
    check('flag off: no Claude Code group', groups(h.doc).indexOf('Claude Code') < 0);
    check('flag off: no status read', h.of('claude-auth-status').length === 0);
    check('flag off: the Corveil card still renders', !!h.doc.querySelector('.st-corveil-status'));
  }
  {
    const h = load({ sdk: true });
    await openCard(h);
    check('flag on: the card renders', !!card(h.doc));
    check('flag on: a Claude Code group, then Corveil',
      groups(h.doc).indexOf('Claude Code') >= 0
        && groups(h.doc).indexOf('Claude Code') < groups(h.doc).indexOf('Corveil'));
    check('the help line says Crow never stores credentials',
      card(h.doc).textContent.includes("Crow runs Claude Code's own sign-in; it never reads or stores your credentials."));
    const first = h.of('claude-auth-status')[0];
    check('the first read uses the cache', !!first && !first.params.refresh);
    check('…with a generous deadline', !!first && first.opts.timeoutMs >= 60000);
  }

  console.log('\nSigned-in and signed-out rows:');
  {
    const h = load({ accounts: [SIGNED_IN, SIGNED_OUT, NO_USAGE, PROBLEM] });
    await openCard(h);
    const a = row(h.doc, 'default');
    check('row title is the account name', a.querySelector('.st-claude-name').textContent === 'Default');
    check('signed in: green dot', a.querySelector('.st-claude-dot').classList.contains('on'));
    check('signed in: says so', a.querySelector('.st-claude-state').textContent === 'Signed in');
    check('signed in: label and email',
      a.querySelector('.st-claude-sub').textContent === 'Claude Max Subscription · dev@example.com');
    check('usage line, rounded, null windows skipped, 5-hour first',
      a.querySelector('.st-claude-usage').textContent === '5-hour: 42% used · 7-day: 10% used');
    check('signed in: Sign in and Sign out', !!btn(a, 'Sign in') && !!btn(a, 'Sign out'));
    const b = row(h.doc, 'dir-0a1b2c');
    check('workspace account titled by its workspaces',
      b.querySelector('.st-claude-name').textContent === 'Acme, Beta');
    check('signed out: grey dot', !b.querySelector('.st-claude-dot').classList.contains('on'));
    check('signed out: says so', b.querySelector('.st-claude-state').textContent === 'Not signed in');
    check('signed out: Sign in only', !!btn(b, 'Sign in') && !btn(b, 'Sign out'));
    check('signed out: no usage line', !b.querySelector('.st-claude-usage'));
    const c = row(h.doc, 'dir-ffff');
    check('usage null: "Usage unavailable"',
      c.querySelector('.st-claude-usage').textContent === 'Usage unavailable');
    const d = row(h.doc, 'dir-dead');
    check('a problem is shown',
      !!d.querySelector('.st-claude-problem')
        && d.querySelector('.st-claude-problem').textContent === 'Claude Code (`claude`) was not found.');
  }

  console.log('\nSign out asks first, then calls claude-auth-logout:');
  {
    const h = load();
    await openCard(h);
    btn(row(h.doc, 'default'), 'Sign out').click();
    await settle(() => h.doc.querySelector('.modal-dialog-backdrop'));
    check('a confirm dialog opens', !!h.doc.querySelector('.modal-dialog-backdrop'));
    btn(h.doc.querySelector('.modal-dialog-backdrop'), 'Cancel').click();
    await flush();
    check('Cancel sends nothing', h.of('claude-auth-logout').length === 0);
    btn(row(h.doc, 'default'), 'Sign out').click();
    await settle(() => h.doc.querySelector('.modal-dialog-backdrop'));
    btn(h.doc.querySelector('.modal-dialog-backdrop'), 'Sign out').click();
    await settle(() => h.of('claude-auth-logout').length === 1);
    const out = h.of('claude-auth-logout')[0];
    check('confirming signs out that account', !!out && out.params.account === 'default'
      && Object.keys(out.params).length === 1);
    h.handlers['claude-auth-logout'] = () => { throw new Error('Claude Code could not sign out.'); };
    btn(row(h.doc, 'default'), 'Sign out').click();
    await settle(() => h.doc.querySelector('.modal-dialog-backdrop'));
    btn(h.doc.querySelector('.modal-dialog-backdrop'), 'Sign out').click();
    await settle(() => /could not sign out/.test(row(h.doc, 'default').textContent));
    check('a failed sign-out shows its error inline',
      row(h.doc, 'default').querySelector('.st-claude-error').textContent
        === 'Could not sign out: Claude Code could not sign out.');
  }

  console.log('\nThe method picker and the callback:');
  {
    const h = load({ local: true });
    await openCard(h);
    btn(row(h.doc, 'dir-0a1b2c'), 'Sign in').click();
    const r = row(h.doc, 'dir-0a1b2c');
    const opts = Array.from(r.querySelectorAll('.st-claude-method'));
    check('three methods', opts.length === 3);
    check('names, verbatim', opts.map((o) => o.querySelector('.st-claude-method-name').textContent).join('|')
      === 'Claude subscription|Anthropic Console|Single sign-on');
    check('descriptions, verbatim', opts.map((o) => o.querySelector('.st-claude-method-desc').textContent).join('|')
      === 'Use a Claude Pro, Max, Team, or Enterprise plan.|'
        + 'Use API usage billing from an Anthropic Console account.|'
        + "Use your organization's SSO.");
    check('values claudeai / console / sso',
      opts.map((o) => o.querySelector('input').value).join('|') === 'claudeai|console|sso');
    const checked = r.querySelector('input[type=radio]:checked');
    check('subscription preselected', !!checked && checked.value === 'claudeai');
    check('Continue and Cancel', !!btn(r, 'Continue') && !!btn(r, 'Cancel'));
    check('no RPC yet', h.of('claude-auth-login-start').length === 0);
    btn(r, 'Cancel').click();
    check('Cancel in the picker closes it, nothing sent',
      !row(h.doc, 'dir-0a1b2c').querySelector('.st-claude-method')
        && !!btn(row(h.doc, 'dir-0a1b2c'), 'Sign in') && h.of('claude-auth-login-cancel').length === 0);

    const start = await startSignIn(h, 'dir-0a1b2c');
    check('local: starts with callback "server", the method and the account',
      !!start && start.params.account === 'dir-0a1b2c' && start.params.method === 'claudeai'
        && start.params.callback === 'server');
  }
  {
    const h = load({ local: false });
    await openCard(h);
    const start = await startSignIn(h, 'default', 'console');
    check('remote: callback "client" with the chosen method',
      !!start && start.params.method === 'console' && start.params.callback === 'client'
        && start.params.account === 'default');
  }
  {
    const h = load({ local: false });
    await openCard(h);
    btn(row(h.doc, 'default'), 'Sign in').click();
    h.T.uiConfig.isLocal = true; // becomes local after the picker rendered
    const radio = row(h.doc, 'default').querySelector('input[value="sso"]');
    radio.click();
    btn(row(h.doc, 'default'), 'Continue').click();
    await settle(() => h.of('claude-auth-login-start').length === 1);
    const start = h.of('claude-auth-login-start')[0];
    check('isLocal is read when sign-in starts, not at render',
      start.params.callback === 'server' && start.params.method === 'sso');
  }
  {
    const h = load();
    await openCard(h);
    const d = deferred();
    h.handlers['claude-auth-login-start'] = () => d.p;
    btn(row(h.doc, 'default'), 'Sign in').click();
    btn(row(h.doc, 'default'), 'Continue').click();
    await settle(() => h.of('claude-auth-login-start').length === 1);
    check('"Starting sign-in…" while Claude Code starts',
      row(h.doc, 'default').textContent.includes('Starting sign-in…'));
    check('the start gets a generous deadline', h.of('claude-auth-login-start')[0].opts.timeoutMs >= 30000);
    btn(row(h.doc, 'default'), 'Cancel').click();
    d.resolve({ flow_id: 'flow-late', url: GOOD_URL, accepts_code: true });
    await settle(() => h.of('claude-auth-login-cancel').length === 1);
    check('cancelling while starting cancels the flow when it arrives',
      h.of('claude-auth-login-cancel')[0].params.flow_id === 'flow-late'
        && !row(h.doc, 'default').querySelector('.st-claude-link'));
  }
  {
    const h = load();
    await openCard(h);
    h.handlers['claude-auth-login-start'] = () => { throw new Error('Claude Code (`claude`) was not found.'); };
    btn(row(h.doc, 'default'), 'Sign in').click();
    btn(row(h.doc, 'default'), 'Continue').click();
    await settle(() => row(h.doc, 'default').querySelector('.st-claude-error'));
    check('a failed start shows the error inline and offers Sign in again',
      row(h.doc, 'default').querySelector('.st-claude-error').textContent === 'Claude Code (`claude`) was not found.'
        && !!btn(row(h.doc, 'default'), 'Sign in'));
  }

  console.log('\nThe code field:');
  {
    const h = load({ local: false });
    await openCard(h);
    await startSignIn(h, 'default');
    let r = row(h.doc, 'default');
    const input = r.querySelector('input.st-claude-code');
    check('accepts_code: a code field', !!input);
    check('…autocomplete, autocapitalize off and no spellcheck',
      !!input && input.getAttribute('autocomplete') === 'off' && input.getAttribute('autocapitalize') === 'off'
        && input.spellcheck === false);
    check('…with the paste instruction',
      r.textContent.includes('After signing in, claude.ai shows a code. Paste it here.'));
    check('…and a Submit button', !!btn(r, 'Submit'));

    input.value = '   ';
    btn(r, 'Submit').click();
    await flush();
    check('an empty code is not sent', h.of('claude-auth-login-code').length === 0);
    check('…and says why', row(h.doc, 'default').textContent.includes('Paste the code from the sign-in page first.'));

    const d = deferred();
    h.handlers['claude-auth-login-code'] = () => d.p;
    const logged = [];
    const spy = (...a) => logged.push(a.map(String).join(' '));
    const saved = [console.log, console.info, console.debug, console.warn, console.error];
    console.log = console.info = console.debug = console.warn = console.error = spy;
    h.window.console.log = h.window.console.info = h.window.console.debug = spy;
    r = row(h.doc, 'default');
    r.querySelector('input.st-claude-code').value = '  abc-123#XYZ  ';
    btn(r, 'Submit').click();
    await settle(() => h.of('claude-auth-login-code').length === 1);
    [console.log, console.info, console.debug, console.warn, console.error] = saved;
    const sent = h.of('claude-auth-login-code')[0];
    check('the trimmed code is sent with the flow id',
      !!sent && sent.params.flow_id === 'flow-1' && sent.params.code === 'abc-123#XYZ'
        && Object.keys(sent.params).length === 2);
    check('the code is never logged', !logged.some((l) => l.includes('abc-123')));
    r = row(h.doc, 'default');
    const busy = btn(r, 'Submitting…');
    check('Submit is disabled while submitting', !!busy && busy.disabled === true);
    check('the field is cleared once sent', r.querySelector('input.st-claude-code').value === '');
    d.resolve({ accepted: true });
    await settle(() => row(h.doc, 'default').textContent.includes('Finishing sign-in…'));
    r = row(h.doc, 'default');
    check('accepted: "Finishing sign-in…" and no field', r.textContent.includes('Finishing sign-in…')
      && !r.querySelector('input.st-claude-code'));
    check('…Cancel still there', !!btn(r, 'Cancel'));
  }
  {
    const h = load();
    await openCard(h);
    h.handlers['claude-auth-login-code'] = () => { throw new Error('That code did not work.'); };
    await startSignIn(h, 'default');
    let r = row(h.doc, 'default');
    r.querySelector('input.st-claude-code').value = 'nope';
    btn(r, 'Submit').click();
    await settle(() => row(h.doc, 'default').textContent.includes('That code did not work.'));
    r = row(h.doc, 'default');
    check('a refused code: error inline, the field back and empty',
      r.textContent.includes('That code did not work.') && !!r.querySelector('input.st-claude-code')
        && r.querySelector('input.st-claude-code').value === '' && btn(r, 'Submit').disabled === false);
    btn(r, 'Cancel').click();
    await settle(() => h.of('claude-auth-login-cancel').length === 1);
    check('Cancel calls claude-auth-login-cancel with the flow',
      h.of('claude-auth-login-cancel')[0].params.flow_id === 'flow-1');
    check('…and the flow is gone', !row(h.doc, 'default').querySelector('.st-claude-flow')
      && !!btn(row(h.doc, 'default'), 'Sign in'));
  }
  {
    const h = load({ local: true });
    await openCard(h);
    h.handlers['claude-auth-login-start'] = () => ({ flow_id: 'flow-srv', url: GOOD_URL, accepts_code: false });
    await startSignIn(h, 'default');
    let r = row(h.doc, 'default');
    check('no code field when Claude Code takes none', !r.querySelector('input.st-claude-code'));
    check('the browser-tab note',
      r.textContent.includes("Finish signing in in the browser tab that opens. This updates when you're done."));
    const useCode = btn(r, 'Use a code instead');
    check('a "Use a code instead" button', !!useCode);
    const d = deferred();
    h.handlers['claude-auth-login-start'] = () => d.p;
    useCode.click();
    await settle(() => h.of('claude-auth-login-start').length === 2);
    const cancels = h.of('claude-auth-login-cancel');
    const starts = h.of('claude-auth-login-start');
    check('it cancels the server flow', cancels.length === 1 && cancels[0].params.flow_id === 'flow-srv');
    check('…and restarts with callback "client", same method and account',
      starts.length === 2 && starts[1].params.callback === 'client'
        && starts[1].params.method === 'claudeai' && starts[1].params.account === 'default');
    // The cancelled flow's push lands while the new one is still starting.
    h.push('claude-auth-changed', { account: 'default', state: 'cancelled', flow_id: 'flow-srv' });
    await drain();
    d.resolve({ flow_id: 'flow-code', url: GOOD_URL, accepts_code: true });
    await settle(() => row(h.doc, 'default').querySelector('input.st-claude-code'));
    r = row(h.doc, 'default');
    check('the cancelled flow\'s push does not end the new one',
      !!r.querySelector('input.st-claude-code') && !r.querySelector('.st-claude-error'));
    h.push('claude-auth-changed', { account: 'default', state: 'cancelled', flow_id: 'flow-srv' });
    await drain();
    check('…nor once it is waiting', !!row(h.doc, 'default').querySelector('input.st-claude-code'));
  }

  console.log('\nThe sign-in link rule:');
  {
    const h = load();
    await openCard(h);
    const fn = h.window.CrowSettingsTabs.claudeSignInURL;
    check('claudeSignInURL is exposed', typeof fn === 'function');
    const long = 'https://claude.ai/' + 'a'.repeat(16384 - 'https://claude.ai/'.length);
    const tooLong = long + 'a';
    const accepted = [
      [GOOD_URL, GOOD_URL],
      ['  https://claude.ai/x\n', 'https://claude.ai/x'],
      ['https://console.anthropic.com/oauth/authorize?x=1', 'https://console.anthropic.com/oauth/authorize?x=1'],
      ['https://claude.com/cai/oauth/authorize?y=2', 'https://claude.com/cai/oauth/authorize?y=2'],
      ['https://anthropic.com/', 'https://anthropic.com/'],
      ['https://CLAUDE.AI/x', 'https://CLAUDE.AI/x'],
      [long, long],
    ];
    for (const [input, want] of accepted) {
      check('accepts ' + JSON.stringify(input.slice(0, 60)), fn(input) === want);
    }
    const rejected = [
      'http://claude.ai/x', 'https://user:pw@claude.ai/x', 'https://user@claude.ai/x',
      'https://evilclaude.ai/x', 'https://claude.ai.evil.com/x', 'https://claude.ai./x',
      'https://anthropic.com.evil/x', 'https://claude.ai/a b', 'https://claude.ai/a\tb',
      'javascript:alert(1)', 'claude.ai/x', '', '   ', tooLong, null, undefined, 42,
    ];
    for (const input of rejected) {
      check('rejects ' + JSON.stringify(typeof input === 'string' ? input.slice(0, 40) : input)
        + (input === tooLong ? ' (16,385 chars)' : ''), fn(input) === null);
    }
  }
  {
    const h = load();
    await openCard(h);
    const bad = [
      'http://claude.ai/x', 'https://user:pw@claude.ai/x', 'https://evilclaude.ai/x',
      'https://claude.ai.evil.com/x', 'https://claude.ai/a b', 'https://claude.ai/' + 'a'.repeat(16400),
    ];
    let n = 0;
    for (const url of bad) {
      n++;
      h.handlers['claude-auth-login-start'] = () => ({ flow_id: 'flow-bad-' + n, url, accepts_code: true });
      await startSignIn(h, 'default');
      await settle(() => h.of('claude-auth-login-cancel').length === n);
      const r = row(h.doc, 'default');
      const label = JSON.stringify(url.slice(0, 40));
      check('no link rendered for ' + label,
        !Array.from(h.doc.querySelectorAll('a')).some((a) => a.getAttribute('href') === url || a.href === url)
          && !r.querySelector('.st-claude-link'));
      check('…the flow is cancelled', h.of('claude-auth-login-cancel').length === n
        && h.of('claude-auth-login-cancel')[n - 1].params.flow_id === 'flow-bad-' + n);
      check('…and the card says why',
        r.querySelector('.st-claude-error').textContent === "Claude Code returned a sign-in link Crow won't open."
          && !r.querySelector('input.st-claude-code'));
    }
  }
  {
    const h = load();
    await openCard(h);
    const good = [
      'https://claude.ai/oauth/authorize?code=true&client_id=abc',
      'https://console.anthropic.com/oauth/authorize?client_id=abc',
      'https://claude.com/cai/oauth/authorize?client_id=abc',
    ];
    for (const url of good) {
      h.handlers['claude-auth-login-start'] = () => ({ flow_id: 'flow-ok', url, accepts_code: true });
      await startSignIn(h, 'default');
      const a = row(h.doc, 'default').querySelector('a.st-claude-link');
      const rel = a ? a.rel.split(/\s+/) : [];
      check('renders ' + url.slice(0, 40) + '…',
        !!a && a.getAttribute('href') === url && a.textContent === 'Open the Claude sign-in page');
      check('…in a new tab, noopener + noreferrer',
        !!a && a.target === '_blank' && rel.includes('noopener') && rel.includes('noreferrer'));
      btn(row(h.doc, 'default'), 'Cancel').click();
      await flush();
    }
  }

  console.log('\nThe claude-auth-changed push:');
  {
    const h = load({ local: false });
    await openCard(h);
    const modal = h.doc.querySelector('.settings-modal');
    await startSignIn(h, 'default');
    const reads = h.of('claude-auth-status').length;
    h.push('claude-auth-changed', {
      account: 'default', state: 'failed', flow_id: 'flow-1', error: 'Claude Code exited before signing in.',
    });
    await settle(() => h.of('claude-auth-status').length > reads);
    const r = row(h.doc, 'default');
    check('failed: the flow ends', !r.querySelector('.st-claude-flow') && !!btn(r, 'Sign in'));
    check('…its error shows inline',
      !!r.querySelector('.st-claude-error')
        && r.querySelector('.st-claude-error').textContent === 'Claude Code exited before signing in.');
    const again = h.of('claude-auth-status').slice(-1)[0];
    check('…and the status is read again, without refresh',
      h.of('claude-auth-status').length === reads + 1 && !!again && !again.params.refresh);
    check('the modal was not rebuilt (the card repaints in place)',
      h.doc.querySelector('.settings-modal') === modal);

    h.handlers['claude-auth-login-start'] = () => ({ flow_id: 'flow-2', url: GOOD_URL, accepts_code: true });
    await startSignIn(h, 'dir-0a1b2c');
    check('a second flow is waiting', !!row(h.doc, 'dir-0a1b2c').querySelector('input.st-claude-code'));
    h.state.status = status([SIGNED_IN, Object.assign({}, SIGNED_OUT, {
      signed_in: true, method: 'console', label: 'Claude API Key', email: 'acme@example.com',
      usage: null,
    })], '2026-12-08T10:05:00Z');
    h.push('claude-auth-changed', { account: 'dir-0a1b2c', state: 'signed_in', flow_id: 'flow-2' });
    await settle(() => row(h.doc, 'dir-0a1b2c').querySelector('.st-claude-state').textContent === 'Signed in');
    const b = row(h.doc, 'dir-0a1b2c');
    check('signed_in: repainted signed in', b.querySelector('.st-claude-state').textContent === 'Signed in'
      && b.querySelector('.st-claude-dot').classList.contains('on'));
    check('…with the new account details', b.textContent.includes('acme@example.com'));
    check('…the flow is gone and Sign out is offered', !b.querySelector('.st-claude-flow') && !!btn(b, 'Sign out'));
    check('…and the other account\'s note is untouched',
      row(h.doc, 'default').querySelector('.st-claude-error').textContent === 'Claude Code exited before signing in.');
    check('the modal is still the same one', h.doc.querySelector('.settings-modal') === modal);
  }

  console.log('\nFlow state survives a re-render and resets when Settings reopens:');
  {
    const h = load();
    await openCard(h);
    await startSignIn(h, 'default');
    h.doc.querySelector('.settings-rail-item:not(.active)').click();
    check('another tab hides the card', !card(h.doc));
    Array.from(h.doc.querySelectorAll('.settings-rail-item')).find((t) => t.textContent === 'Integrations').click();
    await settle(() => row(h.doc, 'default'));
    check('back on Integrations the flow is still there',
      !!row(h.doc, 'default').querySelector('a.st-claude-link')
        && !!row(h.doc, 'default').querySelector('input.st-claude-code'));
    await h.window.closeSettings(true);
    const reads = h.of('claude-auth-status').length;
    await openCard(h);
    check('a reopened Settings starts clean',
      !row(h.doc, 'default').querySelector('.st-claude-flow') && !!btn(row(h.doc, 'default'), 'Sign in'));
    check('…and reads the status again', h.of('claude-auth-status').length > reads);
  }

  console.log('\nRecheck asks Claude Code again:');
  {
    const h = load();
    await openCard(h);
    const d = deferred();
    h.handlers['claude-auth-status'] = (p) => (p.refresh ? d.p : h.state.status);
    btn(card(h.doc), 'Recheck').click();
    await settle(() => h.of('claude-auth-status').some((c) => c.params.refresh));
    const call = h.of('claude-auth-status').find((c) => c.params.refresh);
    check('sends refresh: true with a long deadline', !!call && call.opts.timeoutMs >= 60000);
    check('shows "Checking…" and disables the button',
      card(h.doc).querySelector('.st-claude-status').textContent === 'Checking…'
        && btn(card(h.doc), 'Checking…').disabled === true);
    d.resolve(status([SIGNED_IN, Object.assign({}, SIGNED_OUT, { problem: 'Signed out elsewhere.' })],
      '2026-12-08T10:10:00Z'));
    await settle(() => !!btn(card(h.doc), 'Recheck'));
    check('the button comes back', btn(card(h.doc), 'Recheck').disabled === false);
    check('the new answer is shown', row(h.doc, 'dir-0a1b2c').textContent.includes('Signed out elsewhere.'));
  }

  console.log('\nA phone (360px):');
  {
    const h = load({ local: false });
    Object.defineProperty(h.window, 'innerWidth', { value: 360, configurable: true });
    h.doc.body.style.width = '360px';
    await openCard(h);
    await startSignIn(h, 'default');
    const r = row(h.doc, 'default');
    const parts = {
      link: r.querySelector('a.st-claude-link'),
      'code field': r.querySelector('input.st-claude-code'),
      Submit: btn(r, 'Submit'),
      Cancel: btn(r, 'Cancel'),
    };
    for (const name of Object.keys(parts)) check(name + ' is there and not hidden', visible(h.window, parts[name]));
    check('Sign out reachable on a signed-in row once the flow is cancelled', (() => {
      btn(r, 'Cancel').click();
      return visible(h.window, btn(row(h.doc, 'default'), 'Sign out'));
    })());

    const sheet = new JSDOM(`<style>${fs.readFileSync(WEB + 'settings.css', 'utf8')}</style>`)
      .window.document.styleSheets[0];
    const top = Array.from(sheet.cssRules);
    const rule = (sel) => top.find((x) => x.selectorText === sel);
    const prop = (sel, p) => { const x = rule(sel); return x ? x.style.getPropertyValue(p) : ''; };
    check('account rows break long names and emails', prop('.st-claude-account', 'overflow-wrap') === 'anywhere'
      && /^0(px)?$/.test(prop('.st-claude-account', 'min-width')));
    check('the row head wraps', prop('.st-claude-head', 'flex-wrap') === 'wrap');
    check('button bars wrap', prop('.st-claude-actions', 'flex-wrap') === 'wrap');
    check('the code row wraps', prop('.st-claude-code-row', 'flex-wrap') === 'wrap');
    check('the code field is width 100% and may shrink',
      prop('.st-claude-code-row .st-input', 'width') === '100%'
        && /^0(px)?$/.test(prop('.st-claude-code-row .st-input', 'min-width')));
    check('the link breaks anywhere', prop('.st-claude-link', 'overflow-wrap') === 'anywhere');
    check('method descriptions break anywhere', prop('.st-claude-method-desc', 'overflow-wrap') === 'anywhere');
    const phone = top.filter((x) => x.media && /max-width:\s*720px/.test(x.media.mediaText))
      .flatMap((x) => Array.from(x.cssRules));
    const codePhone = phone.find((x) => x.selectorText === '.st-claude-code-row .st-input');
    check('<=720px: the code field takes its own line',
      !!codePhone && codePhone.style.getPropertyValue('flex-basis') === '100%');
    check('<=720px: a 16px field (no zoom on focus)',
      !!codePhone && codePhone.style.getPropertyValue('font-size') === '16px');
    check('<=720px: bigger tap targets on the card\'s buttons',
      phone.some((x) => /\.st-claude-actions \.action-btn/.test(x.selectorText || '')));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
