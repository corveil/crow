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

  // crow#1872: Codex beside Claude Code. The page re-derives crowd's ready,
  // problem and warning rules for both harnesses, including the bundle's
  // runner list (`bundle.harnesses`, null = claude only), so each state
  // crowd can report is pinned here against what `runtime-status` says.
  const RUNNER_REFUSAL = "This Crow's SDK runtime runner can't start codex (it runs claude).";
  const NO_CLAUDE = 'Claude Code (`claude`) was not found. Install it, or point defaults.binaries at it.';
  const OLD_CODEX = 'Codex 0.166.0 is older than 0.171.0, the oldest the Agent SDK runtime can start. Update Codex.';
  const codexOk = { found: true, version: '0.171.0', ok: true, warning: null, problem: null };
  const host = (over) => ({
    ...READY,
    bundle: { ...READY.bundle, codex_min: '0.171.0', harnesses: ['claude', 'codex'] },
    codex: { found: false, version: null, ok: false, warning: null,
      problem: 'Codex (`codex`) was not found. Install Codex 0.171.0 or newer, or point defaults.binaries at it.' },
    harnesses: { claude: true, codex: false },
    ...over,
  });
  async function show(payload) {
    const { T, window } = load(() => payload);
    await T.openSettings('experimental');
    const state = () => window.document.querySelector('.st-runtime-state');
    await settle(window, () => state() && state().textContent !== 'Checking…');
    const warn = window.document.querySelector('.st-runtime-warn');
    return { state: state().textContent, warn: warn.hidden ? '' : warn.textContent, r: rows(window) };
  }

  console.log('\nCodex installed, but the runner starts Claude only:');
  {
    const { state, warn, r } = await show(host({
      bundle: { ...READY.bundle, codex_min: '0.171.0', harnesses: null },
      codex: codexOk,
    }));
    check('still Ready: Claude Code runs', state === 'Ready');
    check('the warning says the runner can\'t start Codex', warn === RUNNER_REFUSAL);
    check('the Codex row is marked', r.Codex && r.Codex.text === '0.171.0' && r.Codex.bad);
    check('the Claude Code row is not', r['Claude Code'] && !r['Claude Code'].bad);
  }

  console.log('\nNo Codex on the host:');
  {
    const { state, warn, r } = await show(host({}));
    check('Ready', state === 'Ready');
    check('no warning: a missing Codex is no problem beside Claude Code', warn === '');
    check('the Codex row says not found, unmarked', r.Codex && r.Codex.text === 'not found' && !r.Codex.bad);
  }

  console.log('\nA Codex below the floor:');
  {
    const { state, warn, r } = await show(host({
      codex: { found: true, version: '0.166.0', ok: false, warning: null, problem: OLD_CODEX },
    }));
    check('Ready: Claude Code runs', state === 'Ready');
    check('the warning is Codex\'s problem', warn === OLD_CODEX);
    check('the Codex row is marked', r.Codex && r.Codex.text === '0.166.0' && r.Codex.bad);
  }

  console.log('\nCodex and no Claude Code:');
  {
    const noClaude = { found: false, version: null, ok: false, warning: null, problem: NO_CLAUDE };
    const { state, warn, r } = await show(host({
      claude: noClaude, codex: codexOk, harnesses: { claude: false, codex: true },
    }));
    check('Ready: Codex runs', state === 'Ready');
    check('no warning', warn === '');
    check('the Claude Code row says not found, unmarked', r['Claude Code']
      && r['Claude Code'].text === 'not found' && !r['Claude Code'].bad);
    check('the Codex row is fine', r.Codex && r.Codex.text === '0.171.0' && !r.Codex.bad);

    const stuck = await show(host({
      bundle: { ...READY.bundle, harnesses: ['claude'] },
      claude: noClaude, codex: codexOk, ready: false, harnesses: { claude: false, codex: false },
    }));
    check('with a runner that starts Claude only: Not ready, and both reasons',
      stuck.state === 'Not ready: ' + NO_CLAUDE + ' ' + RUNNER_REFUSAL);
    check('both rows are marked', stuck.r['Claude Code'].bad && stuck.r.Codex.bad);
  }

  // crow#1875: Codex's sign-in, from `account/read`, asked only of a Codex
  // that runs here. Hand-written answers: no test signs a Codex in.
  console.log('\nCodex sign-in (crow#1875):');
  {
    const runs = { codex: codexOk, harnesses: { claude: true, codex: true } };
    const signedIn = await show(host({ ...runs, codex_account: {
      state: 'signed_in', method: 'chatgpt', plan_type: 'pro', problem: null,
      checked_at: '2026-12-22T10:00:00Z', usage: [] } }));
    check('signed in: a Codex sign-in row, unmarked',
      signedIn.r['Codex sign-in'] && signedIn.r['Codex sign-in'].text === 'signed in (ChatGPT, pro)'
      && !signedIn.r['Codex sign-in'].bad);
    check('signed in: no warning', signedIn.warn === '');

    const signedOut = await show(host({ ...runs, codex_account: {
      state: 'signed_out', method: null, plan_type: null, problem: null,
      checked_at: '2026-12-22T10:00:00Z', usage: [] } }));
    check('signed out: still Ready', signedOut.state === 'Ready');
    check('signed out: the row is marked', signedOut.r['Codex sign-in'].text === 'not signed in'
      && signedOut.r['Codex sign-in'].bad);
    check('signed out: the warning says to run codex login', /run `codex login` in a terminal/.test(signedOut.warn)
      && /doesn't sign Codex in or read its credentials/.test(signedOut.warn));

    const failed = await show(host({ ...runs, codex_account: {
      state: null, method: null, plan_type: null, problem: "Codex didn't answer account/read in 12 s",
      checked_at: '2026-12-22T10:00:00Z', usage: [] } }));
    check('a failed ask: the warning names it', /couldn't ask Codex whether it's signed in: Codex didn't answer account\/read in 12 s/
      .test(failed.warn));
    check('a failed ask: the row says unknown, marked', failed.r['Codex sign-in'].text === 'unknown'
      && failed.r['Codex sign-in'].bad);

    const none = await show(host({ codex_account: null }));
    check('not asked (no Codex runs here): no sign-in row', !none.r['Codex sign-in']);
  }

  // crow#2037: OpenCode, judged as Codex is, and its own database's sign-in.
  console.log('\nOpenCode (crow#2037):');
  {
    const opencodeOk = { found: true, version: '2.6.7', ok: true, warning: null, problem: null };
    const bundle = { ...READY.bundle, opencode_min: '2.6.7', harnesses: ['claude', 'codex', 'opencode'] };
    const none = await show(host({ bundle }));
    check('none on the host: not found, unmarked, no warning', none.r.OpenCode && none.r.OpenCode.text === 'not found'
      && !none.r.OpenCode.bad && none.warn === '' && !none.r['OpenCode sign-in']);

    const old = 'OpenCode 1.1.29 is older than 2.6.7, the oldest the Agent SDK runtime can start. Update OpenCode.';
    const tooOld = await show(host({ bundle, opencode: { ...opencodeOk, version: '1.1.29', ok: false, problem: old } }));
    check('below the floor: Ready, its problem as a warning', tooOld.state === 'Ready' && tooOld.warn === old);
    check('and its row is marked', tooOld.r.OpenCode.text === '1.1.29' && tooOld.r.OpenCode.bad);

    const refused = await show(host({ opencode: opencodeOk }));
    check('a runner that can\'t start it says so', refused.r.OpenCode.bad
      && refused.warn === "This Crow's SDK runtime runner can't start opencode (it runs claude, codex).");

    const only = await show(host({ bundle, opencode: opencodeOk,
      claude: { found: false, version: null, ok: false, warning: null, problem: NO_CLAUDE } }));
    check('OpenCode alone makes a host Ready', only.state === 'Ready' && only.warn === '' && !only.r['Claude Code'].bad);

    const acct = (state, over) => ({ state, providers: [], sign_in_command: 'OPENCODE_DB="x" opencode auth login --standalone',
      problem: null, checked_at: '2026-12-28T10:00:00Z', ...over });
    const signedIn = await show(host({ bundle, opencode: opencodeOk, opencode_account: acct('signed_in', {
      providers: [{ name: 'Anthropic', source: 'stored', variable: null }] }) }));
    check('signed in: a sign-in row with the provider', signedIn.r['OpenCode sign-in'].text === 'signed in (Anthropic)'
      && !signedIn.r['OpenCode sign-in'].bad && signedIn.warn === '');
    const env = await show(host({ bundle, opencode: opencodeOk, opencode_account: acct('environment', {
      providers: [{ name: 'OpenAI', source: 'environment', variable: 'OPENAI_API_KEY' }] }) }));
    check('a key from the environment: named, unmarked', env.warn === '' && !env.r['OpenCode sign-in'].bad
      && env.r['OpenCode sign-in'].text === 'a key from the environment (OpenAI from OPENAI_API_KEY)');
    const signedOut = await show(host({ bundle, opencode: opencodeOk, opencode_account: acct('signed_out') }));
    check('signed out: still Ready, the row marked', signedOut.state === 'Ready' && signedOut.r['OpenCode sign-in'].bad);
    check('and the warning gives the command, apart from yours', signedOut.warn.includes('apart from yours')
      && signedOut.warn.includes('run `OPENCODE_DB="x" opencode auth login --standalone` in a terminal'));
    const failed = await show(host({ bundle, opencode: opencodeOk, opencode_account: acct(null, { problem: 'It hung.' }) }));
    check('a failed ask: unknown, and why', failed.r['OpenCode sign-in'].text === 'unknown' && /signed in: It hung\.$/.test(failed.warn));
  }

  // crow#2042: Grok Build, judged as the others are, and the user's own sign-in.
  console.log('\nGrok Build (crow#2042):');
  {
    const grokOk = { found: true, version: '2.0.31', ok: true, warning: null, problem: null };
    const bundle = { ...READY.bundle, grok_min: ['1.0.122', '2.0.31'], harnesses: ['claude', 'codex', 'opencode', 'grok'] };
    const none = await show(host({ bundle }));
    check('none on the host: not found, unmarked, no warning', none.r['Grok Build'] && none.r['Grok Build'].text === 'not found'
      && !none.r['Grok Build'].bad && none.warn === '' && !none.r['Grok Build sign-in']);

    const old = 'Grok Build 2.0.7 is older than 2.0.31.';
    const tooOld = await show(host({ bundle, grok: { ...grokOk, version: '2.0.7', ok: false, problem: old } }));
    check('below its floor: Ready, its problem as a warning, its row marked', tooOld.state === 'Ready' && tooOld.warn === old
      && tooOld.r['Grok Build'].text === '2.0.7' && tooOld.r['Grok Build'].bad);

    const refused = await show(host({ grok: grokOk }));
    check('a runner that can\'t start it says so', refused.r['Grok Build'].bad
      && refused.warn === "This Crow's SDK runtime runner can't start grok (it runs claude, codex).");

    const only = await show(host({ bundle, grok: grokOk,
      claude: { found: false, version: null, ok: false, warning: null, problem: NO_CLAUDE } }));
    check('Grok Build alone makes a host Ready', only.state === 'Ready' && only.warn === '');

    const acct = (state, over) => ({ state, sign_in_command: 'grok login', problem: null, checked_at: '2026-12-29T10:00:00Z', ...over });
    const signedIn = await show(host({ bundle, grok: grokOk, grok_account: acct('signed_in') }));
    check('signed in: a sign-in row', signedIn.r['Grok Build sign-in'].text === 'signed in'
      && !signedIn.r['Grok Build sign-in'].bad && signedIn.warn === '');
    const key = await show(host({ bundle, grok: grokOk, grok_account: acct('environment') }));
    check('only an API key: named, unmarked', key.r['Grok Build sign-in'].text === 'an API key'
      && !key.r['Grok Build sign-in'].bad && key.warn === '');
    const signedOut = await show(host({ bundle, grok: grokOk, grok_account: acct('signed_out') }));
    check('signed out: still Ready, the row marked, with the command', signedOut.state === 'Ready'
      && signedOut.r['Grok Build sign-in'].bad && signedOut.warn.includes('run `grok login` in a terminal'));
    const failed = await show(host({ bundle, grok: grokOk, grok_account: acct(null, { problem: 'It hung.' }) }));
    check('a failed ask: unknown, and why', failed.r['Grok Build sign-in'].text === 'unknown' && /signed in: It hung\.$/.test(failed.warn));
  }

  // crow#2044: Antigravity, judged as the others are, and the user's own sign-in.
  console.log('\nAntigravity (crow#2044):');
  {
    const agyOk = { found: true, version: '1.6.5', ok: true, warning: null, problem: null };
    const bundle = { ...READY.bundle, antigravity_min: '1.6.1', harnesses: ['claude', 'codex', 'opencode', 'grok', 'antigravity'] };
    const none = await show(host({ bundle }));
    check('none on the host: not found, unmarked, no warning', none.r.Antigravity && none.r.Antigravity.text === 'not found'
      && !none.r.Antigravity.bad && none.warn === '' && !none.r['Antigravity sign-in']);

    const old = 'Antigravity 1.5.9 is older than 1.6.1.';
    const tooOld = await show(host({ bundle, antigravity: { ...agyOk, version: '1.5.9', ok: false, problem: old } }));
    check('below its floor: Ready, its problem as a warning, its row marked', tooOld.state === 'Ready' && tooOld.warn === old
      && tooOld.r.Antigravity.text === '1.5.9' && tooOld.r.Antigravity.bad);

    const refused = await show(host({ antigravity: agyOk }));
    check('a runner that can\'t start it says so', refused.r.Antigravity.bad
      && refused.warn === "This Crow's SDK runtime runner can't start antigravity (it runs claude, codex).");

    const only = await show(host({ bundle, antigravity: agyOk,
      claude: { found: false, version: null, ok: false, warning: null, problem: NO_CLAUDE } }));
    check('Antigravity alone makes a host Ready', only.state === 'Ready' && only.warn === '');

    const acct = (state, over) => ({ state, sign_in_command: 'agy login', problem: null, checked_at: '2026-12-29T10:00:00Z', ...over });
    const signedIn = await show(host({ bundle, antigravity: agyOk, antigravity_account: acct('signed_in') }));
    check('signed in: a sign-in row', signedIn.r['Antigravity sign-in'].text === 'signed in'
      && !signedIn.r['Antigravity sign-in'].bad && signedIn.warn === '');
    const signedOut = await show(host({ bundle, antigravity: agyOk, antigravity_account: acct('signed_out') }));
    check('signed out: still Ready, the row marked, with the command', signedOut.state === 'Ready'
      && signedOut.r['Antigravity sign-in'].bad && signedOut.warn.includes('run `agy login` in a terminal'));
    const failed = await show(host({ bundle, antigravity: agyOk, antigravity_account: acct(null, { problem: 'It hung.' }) }));
    check('a failed ask: unknown, and why', failed.r['Antigravity sign-in'].text === 'unknown' && /signed in: It hung\.$/.test(failed.warn));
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
