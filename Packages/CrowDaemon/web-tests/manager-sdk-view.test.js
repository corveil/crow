const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1634: a Manager on the SDK runtime opens in the SDK view, on a phone
// too. Runs the real client scripts under jsdom at phone width (390 px, coarse
// pointer) with a fake `subscribeAgentEvents` and a stubbed rpc, and checks:
//   - the sidebar's Manager pill opens the primary Manager in #agent-view:
//     one pane (no sidebar), the back button, no terminal, tabs or Chat;
//   - an SDK Manager with no terminal is not a fault: no "No terminal" pane
//     and no "This Manager has no terminal attached";
//   - the header has the SDK runtime pill and no Reload or Attach;
//   - the composer is phone-sized and sends to the Manager with a command id;
//   - a terminal Manager still opens its terminal, and back to the sidebar
//     hides the view.
//
// jsdom applies only `screen` media rules, so the stylesheets' phone blocks
// (`max-width: 720px`, `pointer: coarse`) are rewritten to `screen`: the page
// lays out as it would at 390 px.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  refreshTerminals: () => refreshTerminals(),
  sendAgentMessage: () => sendAgentMessage(),
  leftStack: () => sidebarLeftStack(),
  get selectedId() { return selectedId; },
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  uiConfig,
  stub() {
    ensureTerminal = function () {};
    fitTerminal = function () {};
    attachWindow = function () {};
    renderSidebar = function () {};
    renderStatusBar = function () {};
    refreshLive = async function () {};
    refreshArtifacts = async function () {};
    refreshBoard = async function () {};
    renderBoard = function () {};
    detectSessionSounds = function () {};
    persistSidebarCache = function () {};
  },
  setRpc(fn) { rpc = fn; },
  setSubscribe(fn) { subscribeAgentEvents = fn; },
};
`;

const phone = (css) => css
  .replace(/@media \(max-width: 720px\), \(pointer: coarse\)/g, '@media screen')
  .replace(/@media \(max-width: 720px\)/g, '@media screen');
const CSS = ['app.css', 'agent-view.css']
  .map((f) => phone(fs.readFileSync(path.join(WEB, f), 'utf8'))).join('\n');

const MARKUP = `<!doctype html><html><head><style>${CSS}</style></head><body>
  <div id="app">
    <button id="back-to-sidebar"></button>
    <aside id="sidebar"></aside>
    <main id="detail">
      <header id="detail-header"></header>
      <div id="detail-artifacts"></div>
      <div id="detail-recordings"></div>
      <div id="tabbar"></div>
      <div id="terminal-wrap"><div id="terminal"></div></div>
      <div id="board"></div>
      <div id="detail-empty"><img class="empty-brand"><div class="empty-msg">Select a session</div></div>
    </main>
  </div>
  <div id="statusbar"></div>
  <div id="session-switcher" hidden></div>
</body></html>`;

const PRIMARY = { id: '00000000-0000-0000-0000-000000000000', name: 'Manager', status: 'active',
  kind: 'manager', is_primary_manager: true, agent_kind: 'claude-code', agent_runtime: 'sdk' };
const EXTRA_TERMINAL = { id: 'mgr-term', name: 'Manager 2', status: 'active', kind: 'manager',
  agent_kind: 'claude-code', agent_runtime: 'terminal' };

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
const tick = () => new Promise((r) => setImmediate(r));
async function settle() { for (let i = 0; i < 15; i++) await tick(); }

function load() {
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  Object.defineProperty(window, 'innerWidth', { value: 390, configurable: true });
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.clearInterval = () => {};
  window.setTimeout = () => 0;
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  window.matchMedia = (q) => ({
    matches: /coarse|max-width:\s*720px/.test(q), addListener() {}, addEventListener() {},
  });
  window.HTMLElement.prototype.scrollIntoView = function () {};

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };

  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = { sessionId, handlers, items: new Map(), awaiting: true, closed: false,
      unsubscribe() { stream.closed = true; } };
    T.streams.push(stream);
    return stream;
  });
  T.calls = [];
  T.server = { sessions: [PRIMARY, EXTRA_TERMINAL] };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') return { sessions: T.server.sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'send') return { sent: true };
    if (method === 'get-config') return { config: JSON.stringify({ sdkRuntime: { enabled: true } }) };
    return {};
  });
  T.sessions = T.server.sessions.slice();
  T.sessionsLoaded = true;
  T.uiConfig.sdkRuntimeEnabled = true;
  T.called = (m) => T.calls.filter((c) => c.method === m);
  return T;
}

function display(T, id) {
  const n = T.doc.getElementById(id);
  return n ? T.window.getComputedStyle(n).display : null;
}

(async () => {
  console.log('The Manager pill opens an SDK Manager in the SDK view, at phone width:');
  {
    const T = load();
    const pill = T.leftStack().querySelector('.nav-pill[data-session-id="' + PRIMARY.id + '"]');
    check('the sidebar has the Manager pill', !!pill);
    pill.click();
    await settle();
    T.flushFrames();
    const app = T.doc.getElementById('app');
    check('the primary Manager is selected', T.selectedId === PRIMARY.id);
    check('#app.agent-active', app.classList.contains('agent-active'));
    check('#app.has-selection', app.classList.contains('has-selection'));
    check('#agent-view is shown', display(T, 'agent-view') === 'flex');
    check('one pane: the sidebar is hidden', display(T, 'sidebar') === 'none');
    check('the back button shows', display(T, 'back-to-sidebar') === 'flex');
    check('no terminal', display(T, 'terminal-wrap') === 'none');
    check('no tab strip', display(T, 'tabbar') === 'none');
    check('subscribed to the Manager', T.streams.length === 1 && T.streams[0].sessionId === PRIMARY.id);

    await T.refreshTerminals();
    T.flushFrames();
    const wrap = T.doc.getElementById('terminal-wrap');
    check('no "No terminal" pane with zero terminals', !wrap.classList.contains('no-terminal'));
    check('no "This Manager has no terminal attached"',
      !T.doc.body.textContent.includes('This Manager has no terminal attached'));
    check('no Relaunch agent button', !T.doc.querySelector('.terminal-empty-relaunch'));

    const header = T.doc.getElementById('detail-header');
    const runtime = header.querySelector('.runtime-pill');
    check('the header has the runtime pill reading SDK', !!runtime && runtime.textContent.includes('SDK'));
    check('no Reload or Attach', !header.querySelector('.action-btn-reload') && !header.querySelector('.action-attach'));
    check('no Terminal | Chat toggle', !header.querySelector('.view-toggle'));

    const input = T.doc.getElementById('agent-input');
    check('the composer is there', !!input);
    check('its text is 16px, so iOS does not zoom', T.window.getComputedStyle(input).fontSize === '16px');
    const send = T.doc.querySelector('.agent-send');
    check('Send is finger-sized', !!send && T.window.getComputedStyle(send).minHeight === '44px');
    input.value = 'What is in flight?';
    await T.sendAgentMessage();
    const sends = T.called('send');
    check('the composer sends to the Manager',
      sends.length === 1 && sends[0].params.session_id === PRIMARY.id && sends[0].params.text === 'What is in flight?');
    check('with a command id', typeof sends[0].params.command_id === 'string' && sends[0].params.command_id.length > 0);

    T.doc.getElementById('back-to-sidebar').click();
    check('back shows the sidebar', display(T, 'sidebar') === 'block');
    check('and hides the SDK view with the detail pane', display(T, 'detail') === 'none');
  }

  console.log('\nA terminal Manager still opens its terminal:');
  {
    const T = load();
    await T.selectSession(EXTRA_TERMINAL.id);
    await settle();
    const app = T.doc.getElementById('app');
    check('not agent-active', !app.classList.contains('agent-active'));
    check('no subscription', T.streams.length === 0);
    await T.refreshTerminals();
    check('its missing terminal shows the Manager empty state',
      T.doc.body.textContent.includes('This Manager has no terminal attached'));
    const header = T.doc.getElementById('detail-header');
    const runtime = header.querySelector('.runtime-pill');
    check('its pill reads Terminal while the flag is on', !!runtime && runtime.textContent.includes('Terminal'));
  }

  if (failed) { console.log('\n' + failed + ' failed'); process.exit(1); }
  console.log('\nall passed');
})().catch((e) => { console.error(e); process.exit(1); });
