const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#2014: Settings → Integrations → AWS, the operator's list of AWS
// profiles Crow may ask about, each with the account number it should reach.
// Runs the real client + Settings scripts under jsdom with `rpc` stubbed.

const epilogue = `
;globalThis.__t = {
  uiConfig,
  setRpc(fn) { rpc = fn; },
  setConfirm(fn) { confirmModal = fn; },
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

async function open({ local = true, profiles = [] } = {}) {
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
  const state = { profiles, fail: null, calls: [] };
  const answer = () => ({ profiles: state.profiles, waits: [] });
  T.setRpc(async (method, params) => {
    state.calls.push({ method, params });
    if (method === 'get-config') return { config: '{}', dev_root: '/dev' };
    if (method === 'list-agents') return { agents: [] };
    if (method === 'get-aws-sign-in') return answer();
    if (method === 'aws-profile-set') {
      if (state.fail) throw new Error(state.fail);
      state.profiles = state.profiles.filter((p) => p.name !== params.name).concat([params]);
      return answer();
    }
    if (method === 'aws-profile-remove') {
      state.profiles = state.profiles.filter((p) => p.name !== params.name);
      return Object.assign({ removed: true }, answer());
    }
    throw new Error('not stubbed: ' + method);
  });
  await T.openSettings('integrations');
  await settle();
  const doc = window.document;
  return {
    T, window, state, doc,
    card: () => doc.querySelector('.st-aws'),
    rows: () => [...doc.querySelectorAll('.st-aws-profile .st-row-main')].map((r) => r.textContent),
    button: (text) => [...doc.querySelectorAll('.st-aws button')].find((b) => b.textContent === text) || null,
    note: () => doc.querySelector('.st-aws-note').textContent,
    called: (m) => state.calls.filter((c) => c.method === m),
    type(key, value) {
      const input = doc.querySelector('.st-aws-' + key);
      input.value = value;
      input.dispatchEvent(new window.Event('input', { bubbles: true }));
    },
  };
}

(async () => {
  console.log('Adding a profile');
  {
    const h = await open();
    check('none yet: it says Crow runs no AWS command', /runs no AWS command/.test(h.card().textContent));
    h.button('Add profile').click();
    await settle();
    eq('nothing is sent without both fields', h.called('aws-profile-set').length, 0);
    check('…and it says what is missing', /Enter the profile name/.test(h.note()));

    h.type('name', ' demo ');
    h.type('account', '12');
    h.state.fail = 'account must be the 12-digit AWS account number';
    h.button('Add profile').click();
    await settle();
    check('a refusal shows', h.note().includes('12-digit'));
    eq('…and keeps what was typed', h.doc.querySelector('.st-aws-account').value, '12');

    h.state.fail = null;
    h.type('account', '111122223333');
    h.button('Add profile').click();
    await settle();
    eq('name and account go to crowd', h.called('aws-profile-set').pop().params, { name: 'demo', account: '111122223333' });
    eq('it is listed', h.rows(), ['demoAccount 111122223333']);
    eq('the form is empty again', h.doc.querySelector('.st-aws-name').value, '');
  }

  console.log('\nRemoving one');
  {
    const h = await open({ profiles: [{ name: '<b>x</b>', account: '111122223333' }, { name: 'keep', account: '444455556666' }] });
    eq('names are text', h.rows()[0], '<b>x</b>Account 111122223333');
    let said = false;
    h.T.setConfirm(async () => said);
    h.button('Remove').click();
    await settle();
    eq('not without a yes', h.called('aws-profile-remove').length, 0);
    said = true;
    h.button('Remove').click();
    await settle();
    eq('it goes by name', h.called('aws-profile-remove')[0].params, { name: '<b>x</b>' });
    eq('the other stays', h.rows(), ['keepAccount 444455556666']);
  }

  console.log('\nA remote browser');
  {
    const h = await open({ local: false, profiles: [{ name: 'demo', account: '111122223333' }] });
    eq('it lists them', h.rows(), ['demoAccount 111122223333']);
    check('…and changes nothing', !h.card().querySelector('button, input') && /local browser/.test(h.card().textContent));
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
