const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// Board reads, and the open release's, carry the digest of the reply the client
// holds, and crowd answers `unchanged` instead of sending it again
// (RPCReplyDigest.swift). What
// must hold: `unchanged` gives back the very content whose digest went out,
// never the caller's own copy of it, and never anything from an earlier socket.
const epilogue = `
;globalThis.__t = { rpc(m, p, o){ return rpc(m, p, o); }, rpcState, RPC_DIGEST_METHODS, RPC_MAX_HELD,
  doubt() { linkDoubt(rpcState.ws); },
  expire() { sessionDead = true; clearPageDataOnExpiry(); } };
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
  Object.defineProperty(s, 'onopen', { set(fn) { s._onopen = fn; if (fn) fn(); } });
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

  console.log('\nA read with params (release-get):');
  const card = (n) => ({ release: { id: n, card: {} } });
  c = await call('release-get', { release: 'a' });
  check('goes out with its params and a digest', c.req.params.release === 'a' && c.req.params.if_digest === '');
  await c.reply({ digest: 'a1', result: card('a') });
  c = await call('release-get', { release: 'b' });
  check('another release is another reply', c.req.params.release === 'b' && c.req.params.if_digest === '');
  await c.reply({ digest: 'b1', result: card('b') });
  c = await call('release-get', { release: 'a' });
  check('each sends its own digest', c.req.params.if_digest === 'a1');
  await c.reply({ digest: 'a1', unchanged: true, result: {} });
  check('and unchanged gives its own release back', c.result.release.id === 'a');
  c = await call('release-get', { release: 'a' });
  await c.reply({ error: { code: -32602, message: 'its file is damaged' } });
  check('a read that fails is an error, whatever is held', c.error && c.error.message === 'its file is damaged');
  const asked = { release: 'b' };
  c = await call('release-get', asked);
  check('the caller\'s own params stay as they were', Object.keys(asked).join() === 'release');
  await c.reply({ digest: 'b2', result: card('b') });

  console.log('\nOnly a few are held:');
  const held = () => cur().heldReplies;
  for (let i = 0; i < 20; i++) {
    c = await call('release-get', { release: 'r' + i });
    await c.reply({ digest: 'r' + i, result: card('r' + i) });
    c = await call('list-tickets'); // a board is read all the time
    await c.reply({ digest: 'd3', unchanged: true, result: {} });
  }
  check('no more than the limit', held().size === T.RPC_MAX_HELD && T.RPC_MAX_HELD === 8);
  check('a reply in use stays', c.req.params.if_digest === 'd3' && c.result.issues[0].number === 3);
  c = await call('release-get', { release: 'a' });
  check('one that went is read whole', c.req.params.if_digest === '');
  await c.reply({ digest: 'a1', result: card('a') });
  const slow = await call('release-get', { release: 'a' });
  for (let i = 0; i < 20; i++) {
    c = await call('release-get', { release: 's' + i });
    await c.reply({ digest: 's' + i, result: card('s' + i) });
  }
  await slow.reply({ digest: 'a1', unchanged: true, result: {} });
  check('a call keeps what it was sent with, even when that goes', slow.result.release.id === 'a');
  c = await call('list-tickets');
  await c.reply({ digest: 'd3', result: board(3) });

  console.log('\nEverything else is as it was:');
  c = await call('get-session', { session_id: 'x' });
  check('a method off the list sends no digest', !('if_digest' in c.req.params));
  await c.reply({ result: { ok: 1 } });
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

  console.log('\nThe login expires:');
  c = await call('release-get', { release: 'a' });
  await c.reply({ digest: 'a1', result: card('a') });
  // The link went silent with a write under way: that socket waits for its
  // answer beside another one, with what it holds.
  const silent = cur();
  T.rpc('send', { text: 'x' }).catch(() => {});
  await flush();
  T.doubt();
  c = await call('release-get', { release: 'a' });
  check('the other socket starts from nothing', cur() !== silent && c.req.params.if_digest === '' && silent.heldReplies.size > 0);
  await c.reply({ digest: 'a1', result: card('a') });
  const same = await call('release-get', { release: 'a' });
  const fresh = await call('release-get', { release: 'b' });
  check('something is held', held().size > 0 && T.rpcState.pending.get(same.req.id).held);
  T.expire();
  check('nothing stays held, on the silent one either', held().size === 0 && silent.heldReplies.size === 0 && [...T.rpcState.pending.values()].every((w) => !w.held));
  await same.reply({ digest: 'a1', unchanged: true, result: {} });
  check('an unchanged on its way brings nothing back', !same.result.release);
  await fresh.reply({ digest: 'b1', result: card('b') });
  check('nor is a whole reply kept', held().size === 0);

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
