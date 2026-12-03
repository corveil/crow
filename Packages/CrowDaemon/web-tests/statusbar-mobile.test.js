const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource } = require('./load-client');

// CROW-1584 regression tests: on a phone the fixed bottom-left #statusbar drew
// over an open session's terminal and chat composer, because its mobile
// `display: none` sat BEFORE the base `#statusbar { display: flex }` in app.css
// (same specificity, so the later rule always won). The fix renders the bar as
// a sticky footer inside #sidebar at <=720px and hides the fixed one there.
//
// jsdom applies no media queries, so the CSS half is checked by rule order in
// the parsed stylesheet; the DOM half drives the REAL client (index.html body,
// remote host so the logout button shows) through sidebar repaints and a
// connect, with a fake /rpc socket.
const epilogue = `
;globalThis.__t = {
  get wsConnected() { return wsConnected; },
  set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  uiConfig,
  renderSidebar() { lastSidebarSig = null; renderSidebar(); },
  renderStatusBar() { renderStatusBar(); },
};
`;
const appjs = loadClientSource() + epilogue;

const html = fs.readFileSync(WEB + 'index.html', 'utf8');
const body = html.slice(html.indexOf('<body'), html.lastIndexOf('</body>') + '</body>'.length)
  .replace(/<script[\s\S]*?<\/script>/g, '');
const dom = new JSDOM(`<!doctype html><html>${body}</html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'https://crow.example.test/' });
const { window } = dom;
window.setTimeout = () => 0;
window.clearTimeout = () => {};
window.setInterval = () => 0;
window.requestAnimationFrame = () => 0;

const sockets = [];
window.WebSocket = function (url) {
  const s = {
    url, readyState: 0, send() {},
    open() { this.readyState = 1; if (this._onopen) this._onopen(); },
    close() {},
  };
  for (const k of ['onopen', 'onmessage', 'onclose', 'onerror']) {
    Object.defineProperty(s, k, { set(fn) { s['_' + k] = fn; } });
  }
  Object.defineProperty(s, 'binaryType', { set() {} });
  sockets.push(s);
  return s;
};
window.WebSocket.OPEN = 1;
window.fetch = async () => { throw new Error('offline'); };

const ctx = dom.getInternalVMContext();
try { vm.runInContext(appjs, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run (client threw before it)'); process.exit(2); }

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };
const flush = () => new Promise((r) => setImmediate(r));
const $ = (id) => window.document.getElementById(id);
const footer = () => $('sidebar-status');

(async function run() {
  console.log('CSS cascade (jsdom applies no media queries, so check rule order):');
  const sheet = new JSDOM(`<style>${fs.readFileSync(WEB + 'app.css', 'utf8')}</style>`)
    .window.document.styleSheets[0];
  const top = Array.from(sheet.cssRules);
  const baseIdx = top.findIndex((r) => r.selectorText === '#statusbar');
  const base = top[baseIdx];
  check('base #statusbar is position: fixed (desktop unchanged)', !!base && base.style.position === 'fixed');
  const mobile = top
    .map((r, i) => ({ r, i }))
    .filter(({ r }) => r.media && /max-width:\s*720px/.test(r.media.mediaText));
  const hideAt = mobile.filter(({ r }) => Array.from(r.cssRules)
    .some((x) => x.selectorText === '#statusbar' && x.style.display === 'none'));
  check('a <=720px rule hides #statusbar', hideAt.length > 0);
  check('…and every such rule comes AFTER the base #statusbar rule, so it wins',
    hideAt.length > 0 && hideAt.every(({ i }) => i > baseIdx));
  const foot = mobile.flatMap(({ r }) => Array.from(r.cssRules))
    .find((x) => x.selectorText === '.sidebar-status');
  check('the <=720px sidebar footer is sticky, not fixed',
    !!foot && foot.style.position === 'sticky' && foot.style.display === 'flex');
  const footBase = top.find((r) => r.selectorText === '.sidebar-status');
  check('the sidebar footer is hidden above 720px', !!footBase && footBase.style.display === 'none');
  check('no mobile rule re-shows the fixed bar over an open session',
    !mobile.some(({ r }) => Array.from(r.cssRules).some((x) => /has-selection\)?\s*~\s*#statusbar/.test(x.selectorText || ''))));

  console.log('\nSidebar footer in the DOM:');
  T.uiConfig.webPasswordSet = true;
  T.renderStatusBar(); // what a config load does once it knows the password is set
  T.renderSidebar(); // cold start: skeleton path
  check('cold-start skeleton still ends with the footer', $('sidebar').lastElementChild === footer());
  T.sessionsLoaded = true;
  T.sessions = [{ id: 'a', name: 'one', kind: 'work', status: 'active' }];
  T.renderSidebar();
  check('a session-list repaint rebuilds the footer as #sidebar\'s last child', $('sidebar').lastElementChild === footer());
  check('only one footer after repeated repaints', window.document.querySelectorAll('#sidebar .sidebar-status').length === 1);
  check('footer shares the .statusbar look', footer().classList.contains('statusbar'));
  check('footer reads Connecting… before /rpc opens', footer().querySelector('.conn-label').textContent === 'Connecting…');
  check('footer carries the logout button on a signed-in remote session', !!footer().querySelector('.sb-logout'));
  check('the fixed #statusbar does too (desktop keeps it)', !!$('statusbar').querySelector('.sb-logout'));
  check('both logout buttons run the same handler',
    footer().querySelector('.sb-logout').onclick === $('statusbar').querySelector('.sb-logout').onclick);

  console.log('\nConnect updates the footer without a sidebar repaint:');
  const before = footer();
  sockets.filter((s) => /\/rpc$/.test(s.url)).pop().open();
  await flush();
  check('wsConnected', T.wsConnected === true);
  check('same footer node (no repaint needed)', footer() === before);
  check('footer reads Connected', footer().querySelector('.conn-label').textContent === 'Connected');
  check('footer dot is green (.connected)', footer().classList.contains('connected'));
  check('fixed bar reads Connected too', $('statusbar').querySelector('.conn-label').textContent === 'Connected');

  console.log('\nLoopback: no logout button in either copy:');
  T.uiConfig.webPasswordSet = false;
  T.renderStatusBar();
  check('footer has no logout', !footer().querySelector('.sb-logout'));
  check('fixed bar has no logout', !$('statusbar').querySelector('.sb-logout'));

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
