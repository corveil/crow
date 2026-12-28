const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// Board reads carry the digest of the reply the client holds, and crowd answers
// `unchanged` instead of sending the board again (RPCReplyDigest.swift). What
// must hold: `unchanged` gives back the very content whose digest went out,
// never the caller's own copy of it, and never anything from an earlier socket.
const epilogue = `
;globalThis.__t = { rpc(m, p, o){ return rpc(m, p, o); }, rpcState, RPC_DIGEST_METHODS };
`;
const dom = new JSDOM('<!doctype html><html><body><div id="sidebar"></div><div id="board"></div></body></html>',
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
const { window } = dom;
const timers = [];
window.setTimeout = (fn, ms) => { timers.push({ fn, ms: ms || 0 }); return timers.length; };
window.clearTimeout = () => {};
window.setInterval = () => 0;
window.requestAnimationFrame = () => 0;
window.fetch = () => new Promise(() => {});
const sockets = [];
window.WebSocket = function () {
  const s = {
    readyState: 1, sent: [],
    send(x) { this.sent.push(JSON.parse(x)); },
    close(code) { this._onclose && this._onclose({ code }); },
    deliver(msg) { this._onmessage({ data: JSON.stringify(msg) }); },
  };
  Object.defineProperty(s, 'onopen', { set(fn) { s._onopen = fn; fn(); } });
  Object.defineProperty(s, 'onmessage', { set(fn) { s._onmessage = fn; } });
  Object.defineProperty(s, 'onclose', { set(fn) { s._onclose = fn; } });
  Object.defineProperty(s, 'onerror', { set() {} });
  sockets.push(s);
  return s;
};
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };
const flush = () => new Promise((r) => setTimeout(r, 0));
const cur = () => sockets[sockets.length - 1];

// Sends one call and returns { req, reply(msg), result } for it.
async function call(method, params, opts) {
  const p = T.rpc(method, params, opts);
  const c = { result: undefined, error: null };
  c.done = p.then((r) => { c.result = r; }, (e) => { c.error = e; });
  await flush();
  const ws = cur();
  c.req = ws.sent[ws.sent.length - 1];
  c.reply = async (msg) => { ws.deliver(Object.assign({ jsonrpc: '2.0', id: c.req.id }, msg)); await c.done; };
  return c;
}
const board = (n) => ({ issues: [{ number: n }], loading: true });

(async function run() {
  console.log('A board read says what it holds:');
  let c = await call('list-tickets');
  check('the first read opts in with an empty digest', c.req.params.if_digest === '');
  await c.reply({ digest: 'd1', result: board(1) });
  check('and gets the board', c.result.issues[0].number === 1);
  const first = c.result;
  first.loading = false; // what clearDaemonRefreshFlag does to the board it was given

  c = await call('list-tickets');
  check('the next read sends that digest', c.req.params.if_digest === 'd1');
  await c.reply({ digest: 'd1', unchanged: true, result: {} });
  check('unchanged gives the board back', c.result.issues && c.result.issues[0].number === 1);
  check('as crowd sent it, not as the caller changed it', c.result.loading === true);
  check('in a new object', c.result !== first && c.result.issues !== first.issues);

  console.log('\nTwo reads in flight:');
  const a = await call('list-tickets');
  const b = await call('list-tickets');
  await a.reply({ digest: 'd2', result: board(2) });
  await b.reply({ digest: 'd1', unchanged: true, result: {} });
  check('unchanged means the digest that request sent, not the newest reply', b.result.issues[0].number === 1);
  c = await call('list-tickets');
  check('the newest whole reply is the one held', c.req.params.if_digest === 'd2');
  await c.reply({ digest: 'd3', result: board(3) });
  check('a changed board arrives whole', c.result.issues[0].number === 3);

  console.log('\nA reply past its deadline:');
  let late = null;
  c = await call('list-reviews', undefined, { onLate: (r) => { late = r; } });
  await c.reply({ digest: 'r1', result: { reviews: [7] } });
  c = await call('list-reviews', undefined, { onLate: (r) => { late = r; } });
  timers.filter((t) => t.ms === 60000).forEach((t) => t.fn());
  await c.done;
  check('the call timed out', c.error && c.error.rpcTimeout === true);
  await c.reply({ digest: 'r1', unchanged: true, result: {} });
  check('a late unchanged still carries the content', late && late.reviews[0] === 7);

  console.log('\nEverything else is as it was:');
  c = await call('get-session', { session_id: 'x' });
  check('a method off the list sends no digest', !('if_digest' in c.req.params));
  await c.reply({ result: { ok: 1 } });
  c = await call('list-tickets', { some: 'param' });
  check('nor does a call with params', !('if_digest' in c.req.params) && c.req.params.some === 'param');
  await c.reply({ result: board(9) });
  c = await call('list-sessions-live');
  await c.reply({ error: { code: -32000, message: 'no' } });
  check('an error rejects', c.error && c.error.message === 'no');

  console.log('\nA crowd from before digests:');
  c = await call('version-update-get');
  await c.reply({ result: { status: { state: 'current' } } });
  check('its plain reply works', c.result.status.state === 'current');
  c = await call('version-update-get');
  check('and nothing is held for it', c.req.params.if_digest === '');
  await c.reply({ result: { status: null } });

  console.log('\nA new socket starts from nothing:');
  const old = sockets.length;
  c = await call('list-tickets'); // dropped mid-reply
  check('a digest was held before the drop', c.req.params.if_digest === 'd3');
  cur().close(1006);
  await c.done;
  check('the call in flight fails', c.error && c.error.rpcClosed === true);
  c = await call('list-tickets');
  check('the reconnect opened a new socket', sockets.length === old + 1);
  check('and sends no digest from the old one', c.req.params.if_digest === '');
  await c.reply({ digest: 'n1', result: board(4) });
  check('so it reads the board whole', c.result.issues[0].number === 4);

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
