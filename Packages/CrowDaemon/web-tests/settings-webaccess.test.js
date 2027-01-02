const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// CROW-1705: Settings → Web access → "Connect an MCP client".
// Runs the real client + Settings scripts under jsdom against stubbed RPCs,
// and checks:
//   - a local browser renders the cases `mcp-connect-get` returns (the same
//     payload `crow mcp connect` prints), with the bound port, in tabs;
//   - a remote browser never calls the local-only RPC, pre-fills Public URL
//     with its own origin and builds the remote URLs from it;
//   - a saved publicURL wins over the browser's origin;
//   - Save on Public URL goes out through `mcp-public-url-set`;
//   - the Tailscale switch (ADR 0056) shows crowd's state, needs the password,
//     is read-only remotely, and says what another port than 443 means;
//   - the minted-token dialog fills the token into the snippet and drops the
//     prompt's placeholder note.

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

const NOTE = 'Note: <token> is a placeholder. Ask me for the token '
  + '(I mint it with `crow mcp token mint`), and never print it or commit it.';

// A trimmed `mcp-connect-get` payload, shaped like `MCPConnectInfo.payload`.
function connectPayload() {
  const http = (id, url, missing) => ({
    id, title: id, summary: 's', ready: missing.length === 0, missing, url,
    header: 'Authorization: Bearer <token>',
    claude_add: 'claude mcp add --transport http crow ' + url + ' --header "Authorization: Bearer <token>"',
    snippet: '{ "url": "' + url + '", "headers": { "Authorization": "Bearer <token>" } }',
    prompt: 'Connect.\nURL: ' + url + '\nHeader: Authorization: Bearer <token>\n' + NOTE + '\nDone.',
    docs: 'https://example.invalid/docs',
  });
  return {
    http: { host: '127.0.0.1', port: 9123 },
    public_url: 'https://crow.example.ts.net', seen_origin: null,
    web_password_set: true, active_tokens: 1,
    base: 'https://crow.example.ts.net', base_source: 'setting', docs_url: 'https://example.invalid/docs',
    cases: [
      { id: 'local_stdio', title: 'Local client (stdio)', summary: 's', ready: true, missing: [],
        claude_add: 'claude mcp add crow -- crow mcp serve', snippet: '{}', prompt: 'stdio prompt', docs: 'd' },
      http('local_http', 'http://127.0.0.1:9123/mcp', []),
      http('remote_token', 'https://crow.example.ts.net/mcp', []),
      { id: 'claude_connector', title: 'Claude connector', summary: 's', ready: true, missing: [],
        url: 'https://crow.example.ts.net/mcp', steps: ['one', 'two'], docs: 'd' },
    ],
  };
}

// `state.config` is what get-config returns; `state.calls` every RPC made.
function load({ local, url }) {
  const dom = new JSDOM(MARKUP, {
    runScripts: 'outside-only', pretendToBeVisual: true, url: url || 'http://localhost/',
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
  const state = { config: {}, calls: [], minted: null };
  window.fetch = (path, opts) => {
    if (path === '/auth/context') {
      return Promise.resolve({ ok: true, json: () => Promise.resolve({ local }) });
    }
    if (path === '/config/mcp-tokens') {
      const body = JSON.parse(opts.body);
      state.minted = body;
      return Promise.resolve({ ok: true, json: () => Promise.resolve(
        { id: 'id1', name: body.name, prefix: 'abcd1234', token: 'crow_mcp_SECRET' }) });
    }
    return Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) });
  };
  window.navigator.clipboard = { writeText: (t) => { state.copied = t; return Promise.resolve(); } };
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

  T.setRpc((method, params) => {
    state.calls.push({ method, params });
    switch (method) {
      case 'get-config':
        return Promise.resolve({ config: JSON.stringify(state.config), dev_root: '/dev' });
      case 'mcp-connect-get':
        return Promise.resolve(connectPayload());
      case 'tailscale-serve-get':
        return state.tailscale ? Promise.resolve(state.tailscale) : Promise.reject(new Error('unknown method'));
      case 'tailscale-serve-set':
        if (state.refuse) return Promise.reject(new Error(state.refuse));
        state.tailscale = state.next;
        return Promise.resolve(state.next);
      case 'mcp-public-url-set':
        return Promise.resolve({ saved: true, public_url: params.url || null });
      default:
        return Promise.reject(new Error('not stubbed: ' + method));
    }
  });
  return { T, window, doc: window.document, state };
}

const settle = () => new Promise((r) => setImmediate(r));
const texts = (doc, sel) => Array.from(doc.querySelectorAll(sel)).map((n) => n.textContent);
const tabButton = (doc, label) => Array.from(doc.querySelectorAll('.st-mcp-tab'))
  .find((b) => b.textContent === label);
const publicURLInput = (doc) => doc.querySelector('.settings-body input[type="url"]');

(async () => {
  console.log('local browser');
  {
    const { T, doc, state } = load({ local: true });
    await T.openSettings('webaccess');
    await settle(); await settle();
    check('calls mcp-connect-get', state.calls.some((c) => c.method === 'mcp-connect-get'));
    check('has a Connect an MCP client group',
      texts(doc, '.st-group').includes('Connect an MCP client'));
    check('shows three tabs', texts(doc, '.st-mcp-tab').join('|')
      === 'Local|Remote with token|Claude connector');
    const codes = texts(doc, '.st-mcp-code-inline');
    check('Local tab shows the stdio claude mcp add line',
      codes.includes('claude mcp add crow -- crow mcp serve'));
    check('Local tab shows the bound port from the RPC',
      codes.includes('http://127.0.0.1:9123/mcp'));
    check('Copy setup prompt is offered',
      texts(doc, 'button').includes('Copy setup prompt'));

    tabButton(doc, 'Remote with token').click();
    check('Remote tab shows the public URL', texts(doc, '.st-mcp-code-inline')
      .includes('https://crow.example.ts.net/mcp'));
    tabButton(doc, 'Claude connector').click();
    check('Connector tab lists its steps', texts(doc, '.st-mcp-steps li').join('|') === 'one|two');
    check('links to docs/mcp.md', Array.from(doc.querySelectorAll('a'))
      .some((a) => a.href.endsWith('/docs/mcp.md')));
  }

  console.log('remote browser');
  {
    const { T, doc, state } = load({ local: false, url: 'https://crow.example.ts.net/' });
    await T.openSettings('webaccess');
    await settle(); await settle();
    check('never calls the local-only RPC', !state.calls.some((c) => c.method === 'mcp-connect-get'));
    check('pre-fills Public URL with this origin',
      publicURLInput(doc) && publicURLInput(doc).value === 'https://crow.example.ts.net');
    tabButton(doc, 'Remote with token').click();
    check('builds the remote URL from this origin', texts(doc, '.st-mcp-code-inline')
      .includes('https://crow.example.ts.net/mcp'));
    check('says where the base came from', texts(doc, '.st-help')
      .some((t) => t.includes('the address this page was reached at')));
    check('says a token is still needed', texts(doc, '.st-mcp-status')
      .some((t) => t.startsWith('Still needed: an MCP token')));
  }

  console.log('saved public URL');
  {
    const { T, doc, state } = load({ local: false, url: 'https://other.example/' });
    state.config = { publicURL: 'https://saved.example' };
    await T.openSettings('webaccess');
    await settle(); await settle();
    check('the setting wins over this origin',
      publicURLInput(doc) && publicURLInput(doc).value === 'https://saved.example');
    tabButton(doc, 'Remote with token').click();
    check('remote URL uses the setting', texts(doc, '.st-mcp-code-inline')
      .includes('https://saved.example/mcp'));

    publicURLInput(doc).value = 'https://new.example';
    Array.from(doc.querySelectorAll('button')).find((b) => b.textContent === 'Save' && b.closest('.st-field')
      && b.closest('.st-field').querySelector('input[type="url"]')).click();
    await settle(); await settle();
    const set = state.calls.find((c) => c.method === 'mcp-public-url-set');
    check('Save calls mcp-public-url-set', set && set.params.url === 'https://new.example');
  }

  console.log('Tailscale');
  {
    const ts = (over) => Object.assign({
      version: 1, enabled: false, password_set: true, state: 'off', reason: null, message: 'Off', fix: null,
      url: null, port: null, port_note: null, checked_at: null,
    }, over);
    const open = async (opts, config, tailscale) => {
      const page = load(opts);
      page.state.config = config;
      page.state.tailscale = tailscale;
      await page.T.openSettings('webaccess');
      await settle(); await settle();
      page.box = () => page.doc.querySelector('.st-tailscale');
      page.toggle = () => page.box().querySelector('input[type="checkbox"]');
      return page;
    };
    const webAuth = { hashB64: '', saltB64: '', iterations: 1 };

    let p = await open({ local: true }, {}, ts({ password_set: false }));
    check('cannot be turned on with no web password', p.toggle().disabled && !p.toggle().checked);
    check('and says so', p.box().textContent.includes('Needs a web password'));
    check('asks crowd to look now', p.state.calls.some((c) => c.method === 'tailscale-serve-get' && c.params.refresh === true));

    p = await open({ local: true }, { webAuth }, ts());
    check('can be turned on with one', !p.toggle().disabled);
    p.state.next = ts({ enabled: true, state: 'ok', url: 'https://laptop.example.ts.net:8443', port: 8443,
      port_note: 'not on HTTPS port 443, the only port other Crows look on', message: 'reaches this Crow' });
    p.toggle().click();
    await settle(); await settle();
    const set = p.state.calls.find((c) => c.method === 'tailscale-serve-set');
    check('turning it on calls tailscale-serve-set', !!set && set.params.enabled === true);
    check('then shows the address', p.toggle().checked
      && p.box().querySelector('.st-mcp-code-inline').textContent === 'https://laptop.example.ts.net:8443');
    check('and what another port than 443 means', p.box().querySelector('.st-tailscale-port').textContent
      .includes('the only port other Crows look on'));

    p = await open({ local: true }, { webAuth }, ts());
    p.state.refuse = 'Set a web password first';
    p.toggle().click();
    await settle(); await settle();
    check('a refusal is shown and the switch goes back', !p.toggle().checked
      && p.doc.querySelector('.modal-dialog-backdrop').textContent.includes('Set a web password first'));

    p = await open({ local: true }, { webAuth }, ts({ enabled: true, state: 'problem', reason: 'https_off',
      message: 'No certificates yet', fix: 'https://login.tailscale.com/admin/dns' }));
    check('a problem is said', p.box().textContent.includes('No certificates yet'));
    check('a page to open is a link', p.box().querySelector('a').href === 'https://login.tailscale.com/admin/dns');
    p = await open({ local: true }, { webAuth }, ts({ enabled: true, state: 'problem', reason: 'not_connected',
      message: 'Tailscale isn\'t connected', fix: 'tailscale up' }));
    check('a command to run can be copied', !p.box().querySelector('a')
      && p.box().querySelector('.st-mcp-code-inline').textContent === 'tailscale up');

    p = await open({ local: true }, {}, ts({ enabled: true, password_set: false, state: 'problem', reason: 'no_password', message: 'm' }));
    check('can be turned off with no web password', p.toggle().checked && !p.toggle().disabled);

    p = await open({ local: false, url: 'https://laptop.example.ts.net/' }, { webAuth },
      ts({ enabled: true, state: 'ok', url: 'https://laptop.example.ts.net', port: 443, message: 'm' }));
    check('a remote browser sees the state and can\'t change it', p.toggle().checked && p.toggle().disabled
      && p.box().textContent.includes('only be turned on or off from a local browser'));
    check('port 443 needs no note', !p.box().querySelector('.st-tailscale-port'));

    p = await open({ local: true }, { webAuth }, ts({ enabled: true, state: 'ok', url: 'https://laptop.example.ts.net', port: 443,
      message: 'm', shared_note: 'Another app is at https://laptop.example.ts.net/grafana' }));
    check('an app on Crow\'s own address is told', p.box().querySelector('.st-tailscale-shared').textContent.includes('/grafana'));
    p = await open({ local: true }, { webAuth }, ts({ message: 'Off. Crow\'s address on example.ts.net is still set up there' }));
    check('off says what is left on another tailnet', p.box().textContent.includes('still set up there'));

    p = await open({ local: true }, { webAuth }, null);
    check('a crowd that can\'t say leaves the switch alone', p.toggle().disabled
      && p.box().textContent.includes('Could not read the Tailscale state'));
  }

  console.log('minted token');
  {
    const { T, doc, state } = load({ local: true });
    await T.openSettings('webaccess');
    await settle(); await settle();
    const nameInput = Array.from(doc.querySelectorAll('.settings-body input.st-input'))
      .find((i) => i.placeholder === 'Name, e.g. grok-bot');
    nameInput.value = 'bot';
    Array.from(doc.querySelectorAll('button')).find((b) => b.textContent === 'Mint token').click();
    await settle(); await settle();
    const dialog = doc.querySelector('.modal-dialog-backdrop');
    check('opens the minted-token dialog', !!dialog);
    const body = dialog ? dialog.textContent : '';
    check('shows the token', body.includes('crow_mcp_SECRET'));
    check('fills the token into the snippet', dialog && Array.from(dialog.querySelectorAll('pre'))
      .some((p) => p.textContent.includes('Bearer crow_mcp_SECRET')));
    const promptBtn = dialog && Array.from(dialog.querySelectorAll('button'))
      .find((b) => b.textContent === 'Copy remote setup prompt');
    check('offers the remote setup prompt', !!promptBtn);
    if (promptBtn) promptBtn.click();
    await settle();
    check('the copied prompt carries the token', (state.copied || '').includes('Bearer crow_mcp_SECRET'));
    check('the copied prompt drops the placeholder note',
      !(state.copied || '').includes('is a placeholder') && !(state.copied || '').includes('<token>'));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
