const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// A link that dies without closing anything (rpc.js, linkTick): the page finds
// out by asking a quiet socket, and lets go of it. The real client scripts run
// on a clock the test moves, against a fake crowd whose link it can slow down,
// stall or cut. Cut means what it means outside: nothing arrives, and nothing
// says so.
const source = loadClientSource() + `
;globalThis.__t = {
  rpc: (m, p, o) => rpc(m, p, o), rpcState, subscribeAgentEvents, connectTerminalWs,
  get wsConnected() { return wsConnected; },
  get termWs() { return termWs; },
  setTerm(t) { term = t; },
  setTerminal(t) { activeTerminal = t; },
  get replayWait() { return replayWait; },
  withAllScrollback: (fn) => withAllScrollback(fn),
};
`;

let pass = 0, fail = 0;
const check = (name, ok, got) => {
  if (ok) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name + (got === undefined ? '' : ' (got ' + JSON.stringify(got) + ')')); }
};
const flush = async () => { for (let i = 0; i < 4; i++) await new Promise((r) => setImmediate(r)); };

function open() {
  const dom = new JSDOM(`<!doctype html><html><body>
      <div id="sidebar"></div><div id="board"></div><div id="header"></div><div id="conn-cover" hidden></div>
    </body></html>`, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  const ctx = dom.getInternalVMContext();
  const p = {
    window, sockets: [], now: Date.UTC(2027, 0, 1), hidden: false,
    cut: false,       // nothing crosses the link, either way
    connect: 30,      // ms until a socket opens
    latency: 30,      // ms from a request to its answer
    uplink: Infinity, // characters a ms; what is sent later waits behind it
    busy: false,      // handlers hang; a ping is still answered
    knowsPing: true,  // false: a crowd from before `ping`
  };

  // --- clock and timers
  const timers = new Map();
  let ids = 0;
  const add = (fn, ms, every) => { timers.set(++ids, { at: p.now + Math.max(ms || 0, 0), fn, every }); return ids; };
  window.setTimeout = (fn, ms) => add(fn, ms);
  window.setInterval = (fn, ms) => add(fn, ms, Math.max(ms, 1));
  window.clearTimeout = window.clearInterval = (id) => { timers.delete(id); };
  window.requestAnimationFrame = () => 0;
  ctx.__now = () => p.now;
  vm.runInContext('Date.now = () => __now();', ctx);
  // Runs every timer that comes due, in order, as a page that is awake does.
  p.run = async (ms) => {
    await flush();
    const end = p.now + ms;
    for (;;) {
      let next = null;
      for (const [id, t] of timers) if (t.at <= end && (!next || t.at < next.t.at)) next = { id, t };
      if (!next) break;
      p.now = Math.max(p.now, next.t.at);
      if (next.t.every) next.t.at = p.now + next.t.every; else timers.delete(next.id);
      next.t.fn();
      await flush();
    }
    p.now = end;
  };
  // The page is frozen: the clock moves and no timer runs until it ends. Then
  // each interval runs once, not once for every time it missed.
  p.sleep = (ms) => { p.now += ms; };
  p.until = async (cond, max) => {
    const from = p.now;
    while (!cond() && p.now - from < max) await p.run(100);
    return cond() ? p.now - from : Infinity;
  };

  // --- crowd, at the other end of the link
  Object.defineProperty(window.document, 'hidden', { get: () => p.hidden });
  Object.defineProperty(window.document, 'visibilityState', { get: () => (p.hidden ? 'hidden' : 'visible') });
  window.WebSocket = class {
    constructor(url) {
      this.url = url; this.readyState = 0; this.sent = []; this.closes = 0;
      this.lost = p.cut; // a connect started on a dead link stays lost
      p.sockets.push(this);
      add(() => {
        if (this.lost || this.readyState !== 0) return;
        this.readyState = 1;
        if (this.onopen) this.onopen();
      }, p.connect);
    }
    send(data) {
      if (typeof data !== 'string') return;
      const msg = JSON.parse(data);
      this.sent.push(msg);
      if (this.lost || msg.id == null) return;
      this.gone = Math.max(this.gone || 0, p.now) + data.length / p.uplink; // when it has left
      if (msg.method === 'ping') {
        this.say(p.knowsPing ? { id: msg.id, result: {} } : { id: msg.id, error: { code: -32601, message: 'Unknown method: ping' } });
      } else if (!p.busy) {
        this.say({ id: msg.id, result: msg.method === 'agent-events-subscribe'
          ? { mode: 'snapshot', high_water: 41, snapshot: { items: [] } } : {} });
      }
    }
    // What was on its way when the link went, or comes after, never arrives.
    say(msg, after = p.latency + Math.max(0, (this.gone || 0) - p.now)) {
      add(() => { if (!this.lost && this.readyState === 1) this.hear(JSON.stringify(msg)); }, after);
    }
    hear(data) { if (this.onmessage) this.onmessage({ data }); }
    close() { this.closes++; this.readyState = 2; } // and no onclose: nobody answers
  };
  window.WebSocket.OPEN = 1;
  p.cutLink = () => { p.cut = true; p.sockets.forEach((s) => { s.lost = true; }); };
  p.heal = () => { p.cut = false; };
  p.rpcs = () => p.sockets.filter((s) => s.url.endsWith('/rpc'));
  p.rpc = () => p.rpcs().at(-1);
  p.pings = () => p.rpcs().reduce((n, s) => n + s.sent.filter((m) => m.method === 'ping').length, 0);
  p.event = (target, type) => target.dispatchEvent(new window.Event(type));
  p.show = (hidden) => { p.hidden = hidden; p.event(window.document, 'visibilitychange'); };
  window.fetch = async () => { throw new Error('offline'); };
  const get = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => get(id) || window.document.createElement('div');

  vm.runInContext(source, ctx, { filename: 'app.js' });
  p.T = ctx.__t;
  p.covered = () => !get('conn-cover').hidden;
  p.end = () => window.close();
  return p;
}

// A page that has been open on a good link for a while.
async function settled() {
  const p = open();
  await p.run(20000);
  return p;
}

(async () => {
  console.log('A good link:');
  {
    const p = await settled();
    await p.run(120000);
    check('carries no pings: the polls are answer enough', p.pings() === 0, p.pings());
    check('keeps its one socket', p.rpcs().length === 1 && p.T.wsConnected);
    check('has proved quick', p.T.rpcState.ws.quick);
    p.end();
  }

  console.log('\nA link that dies without a word:');
  {
    const p = await settled();
    const errors = [];
    const SID = 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA';
    p.T.subscribeAgentEvents(SID, {});
    await p.run(1000);
    p.cutLink();
    p.T.rpc('set-status', { session_id: SID, status: 'paused' }).catch((e) => errors.push(e));
    const old = p.rpc();
    const took = await p.until(() => !p.T.wsConnected, 60000);
    check('the page says so within 16 s', took >= 9000 && took <= 16000, took);
    await p.run(3000);
    check('the cover goes up after its grace', p.covered());
    check('the old socket was closed', old.closes === 1);
    const drop = p.window.crowDiag.pending().find((e) => e.type === 'ws' && !e.connected);
    check('the diagnostic log says the page gave up on it', !!drop && drop.code === 4000, drop);
    check('the call in flight is refused as "may have landed"', errors.length === 1 && errors[0].rpcClosed === true);

    p.heal();
    const back = await p.until(() => p.T.wsConnected, 60000);
    check('it connects again once the link is back', back <= 12000, back);
    check('the cover comes down', !p.covered());
    await p.run(1000);
    const again = p.rpc().sent;
    check('the board and the sessions are read again', ['list-sessions', 'list-sessions-live', 'list-tickets'].every((m) => again.some((x) => x.method === m)));
    const sub = again.filter((m) => m.method === 'agent-events-subscribe');
    check('the live events go on from the cursor', sub.length === 1 && sub[0].params.after_session_seq === 41, sub);
    check('the lost write is not sent again', !p.rpcs().some((s) => s !== old && s.sent.some((m) => m.method === 'set-status')));
    const ids = p.rpcs().flatMap((s) => s.sent.map((m) => m.id));
    check('no request id is used twice', new Set(ids).size === ids.length);
    old.hear(JSON.stringify({ id: 1, result: {} }));
    check('the old socket can say nothing more', old.onmessage === null && p.T.wsConnected);
    p.end();
  }

  console.log('\nA slow link, where one big reply looks like silence:');
  {
    const p = open();
    p.connect = 4000;
    p.latency = 30000; // the first answer comes after 30 s
    await p.run(600000);
    check('a page that hasn’t seen the link be quick waits', p.rpcs().length === 1 && p.T.wsConnected, p.rpcs().length);
    check('and never takes it for a quick one', !p.T.rpcState.ws.quick);
    p.end();
  }
  {
    const p = open();
    p.latency = 7000; // the boards take 7 s to come
    await p.run(60000);
    p.latency = 25000; // and one that grew takes 25 s
    await p.run(60000);
    check('a link that was slow at the start is not taken for dead later', p.rpcs().length === 1 && p.T.wsConnected, p.rpcs().length);
    p.end();
  }
  {
    const p = await settled();
    check('(a quick link)', p.T.rpcState.ws.quick);
    p.latency = 25000; // and then every answer takes 25 s
    await p.run(600000);
    check('a link that turns slow is taken for dead once, not over and over', p.rpcs().length === 2, p.rpcs().length);
    check('and is live', p.T.wsConnected);
    p.end();
  }

  console.log('\nA big message on a slow uplink:');
  {
    const p = await settled();
    const sock = p.rpc();
    p.uplink = 40; // 320 kbps: a million characters take 25 s to leave
    let got = null;
    p.T.rpc('set-config', { text: 'x'.repeat(1000000) }).then(() => { got = 'ok'; }, (e) => { got = e.message; });
    await p.run(27000);
    check('the message gets its answer', got === 'ok', got);
    check('on the socket it was sent on', p.rpcs().length === 1 && p.rpc() === sock && p.T.wsConnected, p.rpcs().length);
    p.end();
  }
  {
    const p = await settled();
    p.T.rpc('set-config', { text: 'x'.repeat(100000) });
    await p.run(10);
    check('sending one takes the short limit away', !p.T.rpcState.ws.quick);
    await p.run(10000);
    check('and a quick answer brings it back', p.T.rpcState.ws.quick);
    p.end();
  }

  console.log('\nA busy crowd:');
  for (const knowsPing of [true, false]) {
    const p = await settled();
    p.busy = true;
    p.knowsPing = knowsPing;
    await p.run(120000);
    check((knowsPing ? 'two minutes' : 'the same from a crowd without `ping`') + ' with no call answered: the socket stays',
      p.rpcs().length === 1 && p.T.wsConnected && p.pings() > 5, [p.rpcs().length, p.pings()]);
    p.end();
  }

  console.log('\nSleep:');
  {
    const p = await settled();
    p.sleep(3600000);
    await p.run(50);
    check('waking asks at once', p.pings() === 1, p.pings());
    await p.run(30000);
    check('a good link survives an hour’s sleep', p.rpcs().length === 1 && p.T.wsConnected);

    // Asleep with a ping already out and unanswered: the time asleep is not held against the link.
    p.busy = true;
    p.latency = 8000;
    await p.until(() => p.T.rpcState.ws.pingedAt != null, 20000);
    p.sleep(600000);
    p.busy = false;
    p.latency = 30;
    await p.run(5000);
    check('so does a sleep with a ping out', p.rpcs().length === 1 && p.T.wsConnected);

    p.cutLink();
    p.sleep(3600000);
    const took = await p.until(() => !p.T.wsConnected, 60000);
    check('a link that died asleep is found in about 9 s', took <= 10000, took);
    p.end();
  }

  console.log('\nA hidden tab, its timers slowed to one a minute:');
  {
    const p = await settled();
    p.show(true);
    for (let i = 0; i < 30; i++) { p.sleep(60000); await p.run(50); }
    check('half an hour on a good link: the socket stays', p.rpcs().length === 1 && p.T.wsConnected);
    const before = p.pings();
    p.show(false);
    check('coming back asks at once', p.pings() === before + 1);
    await p.run(20000);
    check('and keeps the good socket', p.rpcs().length === 1 && p.T.wsConnected);

    p.show(true);
    p.cutLink();
    let minutes = 0;
    while (p.T.wsConnected && minutes < 30) { p.sleep(60000); await p.run(50); minutes++; }
    check('a dead link is found while hidden, in some minutes', minutes <= 7, minutes);
    p.end();
  }
  {
    const p = await settled();
    p.show(true);
    p.cutLink();
    p.sleep(60000);
    p.show(false);
    const took = await p.until(() => !p.T.wsConnected, 60000);
    check('coming back to a dead link finds it in about 9 s', took <= 10000, took);
    p.end();
  }

  console.log('\nNetwork changes:');
  {
    const p = await settled();
    p.event(p.window, 'offline');
    check('the browser says offline: ask now', p.pings() === 1);
    await p.run(20000);
    check('this machine’s own crowd answers, and nothing happens', p.rpcs().length === 1 && p.T.wsConnected);
    p.cutLink();
    await p.until(() => !p.T.wsConnected, 60000);
    const from = p.rpcs().length;
    await p.run(120000);
    const tries = p.rpcs().length - from;
    check('with no link, a connect that hangs is given up and tried again', tries >= 5 && tries <= 8, tries);
    p.heal();
    await p.run(4000);
    p.event(p.window, 'online');
    const back = await p.until(() => p.T.wsConnected, 60000);
    check('the browser says online: connect now, not when the hanging try ends', back <= 1500, back);
    p.end();
  }

  console.log('\nThe terminal’s socket, over the same link:');
  {
    const p = await settled();
    p.T.setTerm({ write() {}, reset() {}, buffer: null });
    p.T.connectTerminalWs();
    await p.run(1000);
    const first = p.T.termWs;
    check('(it is open)', first.readyState === 1);
    p.cutLink();
    await p.until(() => !p.T.wsConnected, 60000);
    check('goes when /rpc finds the link dead', first.closes === 1);
    await p.run(45000); // its own retries are seconds apart by now
    p.heal();
    await p.until(() => p.T.wsConnected, 60000);
    await p.run(1200);
    check('is back with /rpc', p.T.termWs !== first && p.T.termWs.readyState === 1, p.T.termWs.readyState);

    const second = p.T.termWs;
    await p.run(20000);
    p.rpc().lost = true; // only /rpc's connection dies
    for (let i = 0; i < 40 && p.T.wsConnected; i++) { second.hear(''); await p.run(1000); }
    check('stays if it brought something meanwhile', !p.T.wsConnected && second.closes === 0 && p.T.termWs === second);
    p.end();
  }

  // A shell's history can be megabytes in one message, so its socket is silent
  // until all of it is here.
  console.log('\nThe terminal’s socket, with a history replay on its way:');
  {
    const p = await settled();
    const buf = { baseY: 0, viewportY: 0, cursorY: 0 };
    p.T.setTerm({ rows: 40, cols: 120, reset() {}, buffer: { active: buf }, write(data, cb) { if (cb) cb(); } });
    p.T.setTerminal({ id: 't1', window: 7, agent_surface: false });
    const asks = (ws) => ws.sent.filter((m) => m.type === 'select-window');
    const land = (ws, lines) => { // crowd's answer, all at once
      buf.baseY = buf.viewportY = lines;
      if (ws.onmessage) ws.onmessage({ data: p.window.Uint8Array.from(Buffer.from('\x1b[H\x1b[2J\x1b[3Jhistory')).buffer });
    };
    p.T.connectTerminalWs();
    await p.run(1000);
    const first = p.T.termWs;
    land(first, 2000);
    buf.viewportY = 500;
    let searched = 0;
    p.T.withAllScrollback(() => { searched++; });
    check('(the whole history was asked for)', asks(first).length === 2 && asks(first)[1].lines === undefined && !!p.T.replayWait);
    await p.run(90000);
    check('90 s of silence is not a dead link while /rpc answers', p.T.termWs === first && first.closes === 0 && !!p.T.replayWait);

    p.cutLink();
    await p.until(() => !p.T.wsConnected, 60000);
    check('a dead link takes the socket and the wait with it', first.closes === 1 && p.T.replayWait === null);
    land(first, 50000);
    check('what the old socket still had is not drawn as the new one’s', p.T.replayWait === null && searched === 0);
    buf.baseY = 2000; buf.viewportY = 500;

    await p.run(45000);
    p.heal();
    await p.until(() => p.T.wsConnected, 60000);
    await p.run(1200);
    const second = p.T.termWs;
    check('the new socket asks once, for the lines around the reader',
      second !== first && asks(second).length === 1 && asks(second)[0].lines === 3500, asks(second));
    await p.run(30000);
    check('  ... and doesn’t ask again while it waits', asks(second).length === 1 && p.T.termWs === second);
    land(second, 3500);
    check('  ... and the wait ends when it lands', p.T.replayWait === null && searched === 0);
    p.end();
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(2); });
