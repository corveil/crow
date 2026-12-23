const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource } = require('./load-client');

// Remote web access is off while no web password is set: crowd answers a remote
// /auth/check with 403. A remote tab that was open when the password was removed
// must take that as final, as it does a 401, and say what to do about it. Loads the
// REAL client scripts into a jsdom built from the REAL index.html body, like
// disconnect-cover.test.js, which covers the 401.
const epilogue = `
;globalThis.__t = {
  get sessionDead() { return sessionDead; },
  get sessions() { return sessions; },
  set sessions(v) { sessions = v; },
  rpc(m) { return rpc(m); },
  uiConfig,
  DISCONNECT_COVER_GRACE_MS,
};
`;
const appjs = loadClientSource() + epilogue;

const html = fs.readFileSync(WEB + 'index.html', 'utf8');
const body = html.slice(html.indexOf('<body'), html.lastIndexOf('</body>') + '</body>'.length)
  .replace(/<script[\s\S]*?<\/script>/g, '');
// Remote host: loopback never probes /auth/check.
const dom = new JSDOM(`<!doctype html><html>${body}</html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'https://crow.example.test/' });
const { window } = dom;

// --- controllable timers ----------------------------------------------------
let timerSeq = 0;
const timers = [];
window.setTimeout = (fn, ms) => { timers.push({ id: ++timerSeq, fn, ms: ms || 0 }); return timerSeq; };
window.clearTimeout = (id) => { const i = timers.findIndex((t) => t.id === id); if (i >= 0) timers.splice(i, 1); };
window.setInterval = () => 0;
window.requestAnimationFrame = () => 0;
function fireTimersAt(ms) {
  const hits = timers.filter((t) => t.ms === ms);
  hits.forEach((t) => { timers.splice(timers.indexOf(t), 1); t.fn(); });
  return hits.length;
}

// --- fake /rpc socket: opened and closed by the test ------------------------
const sockets = [];
window.WebSocket = function (url) {
  const s = {
    url, sent: [], closed: false, readyState: 0,
    send(d) { this.sent.push(JSON.parse(d)); },
    open() { this.readyState = 1; if (this._onopen) this._onopen(); },
    close(code) {
      if (this.closed) return;
      this.closed = true; this.readyState = 3;
      if (this._onclose) this._onclose({ code: code || 1006, reason: '', wasClean: false });
    },
  };
  Object.defineProperty(s, 'onopen', { set(fn) { s._onopen = fn; } });
  Object.defineProperty(s, 'onmessage', { set(fn) { s._onmessage = fn; } });
  Object.defineProperty(s, 'onclose', { set(fn) { s._onclose = fn; } });
  Object.defineProperty(s, 'onerror', { set(fn) { s._onerror = fn; } });
  Object.defineProperty(s, 'binaryType', { set() {} });
  sockets.push(s);
  return s;
};
window.WebSocket.OPEN = 1;
let authStatus = 204;
let authBody = '';
let probes = 0;
window.fetch = async (url) => {
  if (String(url).startsWith('/auth/check')) { probes++; return { status: authStatus, ok: authStatus < 300, json: async () => JSON.parse(authBody) }; }
  throw new Error('offline');
};

const ctx = dom.getInternalVMContext();
try { vm.runInContext(appjs, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run (client threw before it)'); process.exit(2); }

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };
const flush = () => new Promise((r) => setImmediate(r));
const $ = (id) => window.document.getElementById(id);
const rpcSockets = () => sockets.filter((s) => /\/rpc$/.test(s.url));
const curRpc = () => rpcSockets()[rpcSockets().length - 1];
const GRACE = T.DISCONNECT_COVER_GRACE_MS;

const drop = async () => { curRpc().close(); for (let i = 0; i < 5; i++) await flush(); };

(async function run() {
  await flush();
  curRpc().open();
  await flush();
  // What the tab's config reads once the password is gone. The probe must not
  // depend on it, or this tab would reconnect forever.
  T.uiConfig.webPasswordSet = false;
  T.sessions = [{ id: 'a', name: 'secret-session' }];

  console.log("A drop keeps reconnecting on a 204, a 502, or a 403 that isn't crowd's:");
  for (const [status, body] of [[204, ''], [502, ''], [403, '<h1>Forbidden</h1>'], [403, '{"error":"denied"}']]) {
    authStatus = status;
    authBody = body;
    const before = rpcSockets().length;
    await drop();
    check(status + ': session not dead', T.sessionDead === false);
    fireTimersAt(1000); // rpc.js reconnect backoff
    await flush();
    check(status + ': reconnected', rpcSockets().length === before + 1);
    curRpc().open();
    await flush();
  }

  console.log("\nCrowd's own 403 is final:");
  authStatus = 403;
  authBody = '{"error":"remote_access_off","message":"Remote access is off: no web password is set."}';
  const socketsBefore = rpcSockets().length;
  const probesBefore = probes;
  await drop();
  check('the probe ran though webPasswordSet is false', probes === probesBefore + 1);
  check('sessionDead', T.sessionDead === true);
  fireTimersAt(1000);
  fireTimersAt(GRACE);
  await flush();
  check('no reconnect', rpcSockets().length === socketsBefore);
  let rejected = null;
  try { await T.rpc('list-sessions'); } catch (e) { rejected = e.message; }
  check('rpc() fails fast, saying why', /remote access is off/.test(rejected || ''));
  check('…without opening a socket', rpcSockets().length === socketsBefore);
  check('page data cleared', T.sessions.length === 0);

  console.log('\nThe message replaces "Session expired":');
  const scrim = $('session-scrim');
  check('scrim shown', !scrim.hidden);
  check('title', scrim.querySelector('.scrim-title').textContent === 'Remote access is off');
  check('message names the command', /no web password.*crow web-password set/.test(scrim.querySelector('.scrim-msg').textContent));
  check('message says a password alone is not enough at an http:// address',
    /http:\/\/.*won’t help here.*only through an HTTPS proxy/.test(scrim.querySelector('.scrim-msg').textContent));
  check('scrim label for screen readers', scrim.querySelector('.scrim-card').getAttribute('aria-label') === 'Remote access is off');
  check('scrim button reloads instead of logging in', $('scrim-login').textContent === 'Reload');
  const bar = $('statusbar');
  check('status bar label', bar.querySelector('.conn-label').textContent === 'Remote access is off');
  check('status bar offers Reload, not Log in', bar.querySelector('.statusbar-actions').textContent === 'Reload');

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(2); });
