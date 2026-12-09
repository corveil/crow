const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// agent-stream.js (crow#1620): a session's live SDK events over /rpc. The real
// client scripts run in a jsdom VM with `rpc` replaced by a fake whose answers
// the test settles by hand, and push frames delivered through rpc.js's own
// `onAgentStreamFrame` entry point. Covers dedupe, the text-delta offset check,
// gaps, resubscribe on reset and on socket reopen, a snapshot then live
// frames, frames that arrive before the subscribe's answer, the backoff
// retry of a subscribe that failed, and the sync signal (crow#1626).
const epilogue = `
;globalThis.__t = {
  subscribeAgentEvents, onAgentStreamFrame, setWsConnected, agentStreams,
  set rpc(v){ rpc = v; },
  set onServerChanged(v){ onServerChanged = v; },
  set refreshBoard(v){ refreshBoard = v; },
};
`;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="sidebar"></div><div id="board"></div><div id="header"></div>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
// Timers run only when the test says so; `delays` keeps what each asked for.
const timers = [];
const delays = [];
window.setTimeout = (fn, ms) => { timers.push(fn); delays.push(ms); return delays.length; };
window.clearTimeout = () => {};
window.setInterval = () => 0;
window.requestAnimationFrame = () => 0;
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}

// Every rpc call waits until the test answers it.
const calls = [];
T.rpc = (method, params) => new Promise((resolve, reject) => { calls.push({ method, params, resolve, reject }); });
T.onServerChanged = () => {};
T.refreshBoard = () => {};
const tick = () => new Promise((r) => setImmediate(r));
const subscribes = () => calls.filter((c) => c.method === 'agent-events-subscribe');
const lastSubscribe = () => subscribes().at(-1);

const SID = 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA';
const OTHER = 'BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB';
const item = (id, text, status = 'running') => ({
  item_id: id, turn_id: 't1', kind: 'assistant_message', status, text,
});
const eventFrame = (seq, prev, event) => ['agent-event', {
  session_id: SID, session_seq: seq, prev_session_seq: prev, event: Object.assign({ session_seq: seq }, event),
}];
const deliver = ([method, params]) => T.onAgentStreamFrame(method, params);

(async () => {
  const seen = { events: [], snapshots: [], resets: [], errors: [] };
  const stream = T.subscribeAgentEvents(SID, {
    onEvent: (e) => seen.events.push(e),
    onSnapshot: (s) => seen.snapshots.push(s),
    onReset: (r) => seen.resets.push(r),
    onError: (e) => seen.errors.push(e),
  });

  console.log('snapshot, then live');
  check('the first subscribe carries no cursor',
    subscribes().length === 1 && lastSubscribe().params.session_id === SID
      && !('after_session_seq' in lastSubscribe().params));
  lastSubscribe().resolve({
    session_id: SID, mode: 'snapshot', high_water: 5, pruned_through: 0,
    snapshot: { items: [{ item: item('a', 'He'), ordinal: 1 }], has_more_before: false },
  });
  await tick();
  check('the snapshot reaches the view', seen.snapshots.length === 1);
  check('the cursor is the snapshot\'s high-water mark', stream.cursor === 5);
  check('the snapshot\'s items are held', stream.items.get('a').text === 'He');
  deliver(eventFrame(6, 5, { type: 'turn.started', payload: { turn_id: 't2' } }));
  check('a live event after the snapshot is applied', seen.events.length === 1 && stream.cursor === 6);

  console.log('dedupe');
  deliver(eventFrame(6, 5, { type: 'turn.started', payload: { turn_id: 't2' } }));
  deliver(eventFrame(4, 3, { type: 'turn.started', payload: { turn_id: 't0' } }));
  check('frames at or below the cursor are dropped', seen.events.length === 1 && stream.cursor === 6);
  T.onAgentStreamFrame('agent-event', {
    session_id: OTHER, session_seq: 7, prev_session_seq: 6, event: { type: 'turn.started', payload: {} },
  });
  check('a frame for another session is ignored', seen.events.length === 1 && stream.cursor === 6);

  console.log('text deltas');
  deliver(['agent-text-delta', {
    session_id: SID, session_seq: 8, prev_session_seq: 6, item_id: 'a', offset: 2, text: 'llo',
  }]);
  check('a delta at the held length extends the item', stream.items.get('a').text === 'Hello');
  const fromDelta = seen.events.at(-1);
  check('the view gets the item.upserted the delta stands for',
    fromDelta.type === 'item.upserted' && fromDelta.delta === true && fromDelta.payload.text === 'Hello'
      && fromDelta.payload.status === 'running' && fromDelta.session_seq === 8);
  check('the cursor moves past a coalesced gap in session_seq', stream.cursor === 8);
  const before = subscribes().length;
  deliver(['agent-text-delta', {
    session_id: SID, session_seq: 9, prev_session_seq: 8, item_id: 'a', offset: 3, text: '!',
  }]);
  check('a delta at the wrong offset is not applied', stream.items.get('a').text === 'Hello');
  check('a delta at the wrong offset resubscribes from the cursor',
    subscribes().length === before + 1 && lastSubscribe().params.after_session_seq === 8);

  console.log('frames that beat the answer, and a replay');
  deliver(eventFrame(10, 9, { type: 'item.upserted', payload: item('a', 'Hello world') }));
  check('a frame before the answer waits', stream.cursor === 8 && stream.items.get('a').text === 'Hello');
  lastSubscribe().resolve({
    session_id: SID, mode: 'replay', high_water: 9, pruned_through: 0,
    events: [{ session_seq: 9, type: 'item.delta', payload: { item_id: 'a', turn_id: 't1', stream: 'text', text: '!' } }],
  });
  await tick();
  check('the replay is applied, then the waiting frame',
    stream.cursor === 10 && stream.items.get('a').text === 'Hello world');
  check('every event reached the view once, in order',
    seen.events.map((e) => e.session_seq).join(',') === '6,8,9,10');

  console.log('gaps');
  const beforeGap = subscribes().length;
  deliver(eventFrame(13, 12, { type: 'turn.completed', payload: { turn_id: 't2' } }));
  check('a frame whose prev_session_seq is not the cursor resubscribes',
    subscribes().length === beforeGap + 1 && lastSubscribe().params.after_session_seq === 10);
  check('the frame after the gap is not applied yet', stream.cursor === 10);
  lastSubscribe().resolve({ session_id: SID, mode: 'replay', high_water: 13, pruned_through: 0, events: [
    { session_seq: 11, type: 'turn.completed', payload: { turn_id: 't1' } },
    { session_seq: 12, type: 'turn.started', payload: { turn_id: 't3' } },
    { session_seq: 13, type: 'turn.completed', payload: { turn_id: 't2' } },
  ] });
  await tick();
  check('the replay fills the gap', stream.cursor === 13
    && seen.events.map((e) => e.session_seq).join(',') === '6,8,9,10,11,12,13');

  console.log('reset');
  deliver(['agent-events-reset', { session_id: SID, reason: 'backlog' }]);
  check('a backlog reset reaches the view', seen.resets.at(-1) === 'backlog');
  check('a backlog reset resubscribes from the cursor', lastSubscribe().params.after_session_seq === 13);
  lastSubscribe().resolve({ session_id: SID, mode: 'replay', high_water: 13, pruned_through: 0, events: [] });
  await tick();
  deliver(['agent-events-reset', { session_id: SID, reason: 'too_large' }]);
  check('a too-large reset resubscribes for a snapshot', !('after_session_seq' in lastSubscribe().params));
  lastSubscribe().resolve({
    session_id: SID, mode: 'snapshot', high_water: 20, pruned_through: 0,
    snapshot: { items: [{ item: item('b', 'big', 'completed'), ordinal: 2 }], has_more_before: true },
  });
  await tick();
  check('the snapshot replaces the held items',
    stream.cursor === 20 && stream.items.size === 1 && stream.items.get('b').text === 'big');

  console.log('socket reopen');
  T.setWsConnected(true);
  timers.splice(0).forEach((fn) => fn());
  const beforeDrop = subscribes().length;
  T.setWsConnected(false);
  T.setWsConnected(true);
  timers.splice(0).forEach((fn) => fn());
  check('a reopened socket resubscribes from the cursor',
    subscribes().length === beforeDrop + 1 && lastSubscribe().params.after_session_seq === 20);
  // The old socket's answer never comes; the new one does.
  lastSubscribe().resolve({ session_id: SID, mode: 'replay', high_water: 21, pruned_through: 0,
    events: [{ session_seq: 21, type: 'notice', payload: { level: 'info', code: 'x', text: 'y' } }] });
  await tick();
  check('events missed while the socket was down are replayed', stream.cursor === 21);

  console.log('errors, retries and unsubscribe');
  timers.splice(0);
  const busy = () => new Error('Too many requests in flight on this connection');
  deliver(['agent-events-reset', { session_id: SID, reason: 'backlog' }]);
  lastSubscribe().reject(busy());
  await tick();
  check('a failed subscribe reaches onError', seen.errors.length === 1);
  check('a failed subscribe is tried again after a second', timers.length === 1 && delays.at(-1) === 1000);
  check('frames after a failed subscribe still apply in order',
    (deliver(eventFrame(22, 21, { type: 'turn.started', payload: { turn_id: 't9' } })), stream.cursor === 22));
  let beforeRetry = subscribes().length;
  timers.splice(0).forEach((fn) => fn());
  check('the retry subscribes from the cursor',
    subscribes().length === beforeRetry + 1 && lastSubscribe().params.after_session_seq === 22);
  lastSubscribe().reject(busy());
  await tick();
  check('a second failure waits twice as long', seen.errors.length === 2 && delays.at(-1) === 2000);
  timers.splice(0).forEach((fn) => fn());
  lastSubscribe().resolve({ session_id: SID, mode: 'replay', high_water: 22, pruned_through: 0, events: [] });
  await tick();
  check('a subscribe that answers starts the wait over', stream.retries === 0 && stream.retryTimer == null);

  deliver(['agent-events-reset', { session_id: SID, reason: 'backlog' }]);
  lastSubscribe().reject(busy());
  await tick();
  check('after a success the first wait is a second again', delays.at(-1) === 1000 && stream.retryTimer != null);
  // A gap resubscribes at once, and the waiting retry is dropped.
  deliver(eventFrame(30, 29, { type: 'turn.started', payload: { turn_id: 't11' } }));
  beforeRetry = subscribes().length;
  timers.splice(0).forEach((fn) => fn());
  check('a resubscribe for another reason cancels the waiting retry', subscribes().length === beforeRetry);
  lastSubscribe().reject(busy());
  await tick();
  check('a retry is waiting', stream.retryTimer != null);
  stream.unsubscribe();
  check('unsubscribe tells crowd', calls.at(-1).method === 'agent-events-unsubscribe'
    && calls.at(-1).params.session_id === SID);
  calls.at(-1).resolve({ ok: true });
  beforeRetry = subscribes().length;
  timers.splice(0).forEach((fn) => fn());
  check('unsubscribe cancels the waiting retry', subscribes().length === beforeRetry);
  const count = seen.events.length;
  deliver(eventFrame(23, 22, { type: 'turn.started', payload: { turn_id: 't10' } }));
  check('an unsubscribed stream ignores frames', seen.events.length === count && !T.agentStreams.has(SID));

  console.log('a permanent error (crow#1677)');
  {
    const GONE = 'DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD';
    const errors = [];
    const s = T.subscribeAgentEvents(GONE, { onError: (e) => errors.push(e) });
    timers.splice(0);
    const never = new Error('Session g has never run on the SDK runtime, so it has no agent events.');
    never.code = -32000;
    never.data = { retry: false };
    const before = subscribes().length;
    lastSubscribe().reject(never);
    await tick();
    check('a permanent error reaches onError with its data',
      errors.length === 1 && errors[0].data && errors[0].data.retry === false);
    check('a permanent error waits for no retry', s.retryTimer == null && timers.length === 0);
    timers.splice(0).forEach((fn) => fn());
    check('nothing subscribes again on a timer', subscribes().length === before);
    // A reopened socket may be a restarted crowd: it tries once more.
    T.setWsConnected(false);
    T.setWsConnected(true);
    timers.splice(0).forEach((fn) => fn());
    check('a reopened socket still tries it once',
      subscribes().filter((c) => c.params.session_id === GONE).length === 2);
    s.unsubscribe();
  }

  console.log('sync (crow#1626)');
  {
    const SYNC = 'CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC';
    const log = [];
    const s = T.subscribeAgentEvents(SYNC, {
      onEvent: (e, st) => log.push(['event', e.session_seq, st.awaiting]),
      onSnapshot: (snap, st) => log.push(['snapshot', st.awaiting]),
      onSync: (st) => log.push(['sync', st.awaiting]),
    });
    const frame = (seq, prev) => ['agent-event', { session_id: SYNC, session_seq: seq, prev_session_seq: prev,
      event: { session_seq: seq, type: 'turn.started', payload: { turn_id: 't' + seq } } }];
    // A frame that beats the answer waits, then applies before sync.
    T.onAgentStreamFrame(...frame(3, 2));
    lastSubscribe().resolve({ session_id: SYNC, mode: 'replay', high_water: 2, events: [
      { session_seq: 1, type: 'turn.started', payload: { turn_id: 'a' } },
      { session_seq: 2, type: 'turn.started', payload: { turn_id: 'b' } },
    ] });
    await tick();
    check('replayed events arrive while the stream is awaiting',
      JSON.stringify(log.slice(0, 2)) === JSON.stringify([['event', 1, true], ['event', 2, true]]));
    check('the queued frame applies next, then the stream syncs once',
      JSON.stringify(log.slice(2)) === JSON.stringify([['event', 3, false], ['sync', false]]));
    log.length = 0;
    T.onAgentStreamFrame(...frame(4, 3));
    check('a live frame does not sync again', JSON.stringify(log) === JSON.stringify([['event', 4, false]]));
    // A queued frame that shows a gap resubscribes: only that answer syncs.
    log.length = 0;
    T.onAgentStreamFrame('agent-events-reset', { session_id: SYNC, reason: 'lagging' });
    T.onAgentStreamFrame(...frame(9, 8));
    lastSubscribe().resolve({ session_id: SYNC, mode: 'replay', high_water: 4, events: [] });
    await tick();
    check('no sync while a gap has the stream subscribing again', !log.some((l) => l[0] === 'sync'));
    lastSubscribe().resolve({ session_id: SYNC, mode: 'snapshot', high_water: 9,
      snapshot: { items: [], has_more_before: false } });
    await tick();
    check('the snapshot that follows syncs', JSON.stringify(log.slice(-2)) === JSON.stringify([['snapshot', true], ['sync', false]]));
    s.unsubscribe();
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
