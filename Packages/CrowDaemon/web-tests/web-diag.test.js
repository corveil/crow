const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// crow#1801: the web client's diagnostic log (web-diag.js). Runs the REAL
// classic client under jsdom with controllable timers, a manual rAF, a fake
// /rpc socket that opens and records what it is sent, and a fake WebGL context
// so the particle marks mount. Checks:
// - nothing is sampled or sent before the first /rpc open;
// - every event carries type, ts and t, and each batch client_id and ua;
// - the periodic snapshot's counts (DOM, sidebar rows, canvases, rebuilds,
//   chat pages) and its deltas resetting per snapshot;
// - batching (at most 50 events a call, the rest after the reply), a failed
//   batch going back to the front, and the buffer cap;
// - a WebGL context loss on the sidebar mark is logged at once with a snapshot,
//   and the mark doesn't call preventDefault() (crow#1845: that asked the
//   browser for a restore the mark never uses and drove a lose/restore loop);
// - a burst of losses on one canvas is one detailed event, one storm event and
//   a per-canvas count in the next snapshot, and leaves other events alone;
// - the stall check, and that a hidden or unused window's gap is not a stall;
// - lifecycle events (visibility, pagehide/pageshow, online/offline);
// - no payload content: a chat message's text never reaches a batch.

const epilogue = `
;globalThis.__t = {
  renderSidebar(){ lastSidebarSig = null; renderSidebar(); },
  setSessions(list){ sessions = list; sessionsLoaded = true; },
  applyChatPage(st, res){ applyChatPage(st, res); },
  newChatState(){ return newChatState('s-1', false); },
};
`;
const source = loadClientSource() + epilogue;

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };

function recorder() {
  const make = () => new Proxy(function () {}, {
    get(target, k) {
      if (typeof k !== 'string') return undefined;
      if (/^[A-Z0-9_]+$/.test(k)) return 1;
      return () => make();
    },
  });
  return make();
}

function boot() {
  const dom = new JSDOM(
    `<!doctype html><html><head></head><body>
       <div id="app"><div id="sidebar"></div><div id="board"></div><div id="header"></div>
       <div id="detail-empty"><div class="empty-brand brand-mark" id="empty-brand"><img src="/brand.svg" alt=""></div></div>
       <div id="chat-log"></div></div>
     </body></html>`,
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;

  let timerSeq = 0;
  const timers = [];
  window.setTimeout = (fn, ms) => { timers.push({ id: ++timerSeq, fn, ms: ms || 0 }); return timerSeq; };
  window.clearTimeout = (id) => { const i = timers.findIndex((t) => t.id === id); if (i >= 0) timers.splice(i, 1); };
  const intervals = [];
  window.setInterval = (fn, ms) => { intervals.push({ fn, ms }); return intervals.length; };
  window.clearInterval = (id) => { if (intervals[id - 1]) intervals[id - 1].cleared = true; };
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  window.cancelAnimationFrame = () => {};
  window.matchMedia = () => ({ matches: false, addEventListener() {} });
  Object.defineProperty(window.HTMLElement.prototype, 'clientWidth', { get() { return 120; } });
  Object.defineProperty(window.HTMLElement.prototype, 'clientHeight', { get() { return 120; } });
  window.WebGLRenderingContext = function () {};
  window.HTMLCanvasElement.prototype.getContext = function (type) { return type === 'webgl' ? recorder() : null; };

  // Fake /rpc socket: opens when asked (`open()`), records sends, and answers
  // `web-diag` from `reply` (ok by default).
  const sockets = [];
  const sent = [];
  const state = { reply: 'ok', autoAnswer: true };
  window.WebSocket = function () {
    const s = {
      send(d) {
        const msg = JSON.parse(d);
        sent.push(msg);
        if (!state.autoAnswer) { s.held = (s.held || []).concat(msg); return; }
        s.answer(msg);
      },
      answer(msg) {
        const body = state.reply === 'ok' || msg.method !== 'web-diag'
          ? { jsonrpc: '2.0', id: msg.id, result: msg.method === 'web-diag' ? { accepted: (msg.params.events || []).length, dropped: 0 } : {} }
          : state.reply === 'missing'
            ? { jsonrpc: '2.0', id: msg.id, error: { code: -32601, message: 'Method not found' } }
            : { jsonrpc: '2.0', id: msg.id, error: { code: -32000, message: 'disk full' } };
        if (s._onmessage) s._onmessage({ data: JSON.stringify(body) });
      },
      close() { if (s._onclose) s._onclose({}); },
    };
    Object.defineProperty(s, 'onopen', { set(fn) { s._onopen = fn; } });
    Object.defineProperty(s, 'onmessage', { set(fn) { s._onmessage = fn; } });
    Object.defineProperty(s, 'onclose', { set(fn) { s._onclose = fn; } });
    Object.defineProperty(s, 'onerror', { set(fn) { s._onerror = fn; } });
    sockets.push(s);
    return s;
  };

  // The client wires handlers onto index.html nodes this fixture doesn't carry.
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(source, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  const fireTimersAt = (ms) => {
    const hits = timers.filter((t) => t.ms === ms);
    hits.forEach((t) => { timers.splice(timers.indexOf(t), 1); t.fn(); });
    return hits.length;
  };
  const open = () => { for (const s of sockets) if (s._onopen && !s.opened) { s.opened = true; s._onopen(); } };
  const diagCalls = () => sent.filter((m) => m.method === 'web-diag');
  const diagEvents = () => diagCalls().flatMap((m) => m.params.events);
  return { window, T, diag: window.crowDiag, timers, intervals, frames, sockets, sent, state, fireTimersAt, open, diagCalls, diagEvents };
}

const settle = () => new Promise((r) => setImmediate(r));

(async () => {
  console.log('\nBefore the first /rpc open nothing is sampled or sent:');
  {
    const b = boot();
    check('crowDiag is exposed', !!b.diag && typeof b.diag.record === 'function');
    const pending = b.diag.pending();
    const bootEv = pending.find((e) => e.type === 'boot');
    check('a boot event is buffered', !!bootEv);
    check('boot carries ts, t, touch points and the viewport',
      !!bootEv && typeof bootEv.ts === 'string' && typeof bootEv.t === 'number'
      && 'touch' in bootEv && 'vw' in bootEv && 'dpr' in bootEv);
    check('no web-diag call yet', b.diagCalls().length === 0);
    check('no snapshot interval yet', !b.intervals.some((i) => i.ms === 60000));
    check('no sampling timer before the socket opens', !b.timers.some((t) => t.ms === 5000));
  }

  console.log('\nFirst open → a snapshot 5 s later, sent in a batch:');
  {
    const b = boot();
    b.open();
    await settle();
    check('the open is logged as a ws event', b.diag.pending().some((e) => e.type === 'ws' && e.connected === true));
    check('sampling is armed at 5 s', b.timers.some((t) => t.ms === 5000));
    b.fireTimersAt(0); // the deferred flush after the open
    await settle();
    // After the open's resync (its list-sessions answer here is empty).
    b.T.setSessions([
      { id: 'sess-1', name: 'crow-1', status: 'active', kind: 'work', agent_kind: 'claude-code', activity: 'idle', repo: 'corveil/crow', branch: 'feature/a', links: [] },
      { id: 'sess-2', name: 'crow-2', status: 'active', kind: 'work', agent_kind: 'claude-code', activity: 'idle', repo: 'corveil/crow', branch: 'feature/b', links: [] },
    ]);
    b.T.renderSidebar();
    const before = b.diagEvents().length;
    b.fireTimersAt(5000);
    await settle();
    check('a 60 s snapshot interval runs', b.intervals.some((i) => i.ms === 60000));
    check('the stall check is armed', b.intervals.some((i) => i.ms === 50));
    const calls = b.diagCalls();
    check('a web-diag batch went out', calls.length >= 1 && b.diagEvents().length > before);
    const call = calls[calls.length - 1];
    check('the batch carries client_id and ua',
      typeof call.params.client_id === 'string' && /^[A-Za-z0-9_-]{1,64}$/.test(call.params.client_id)
      && typeof call.params.ua === 'string');
    check('every event has a type, ts and t',
      b.diagEvents().every((e) => typeof e.type === 'string' && typeof e.ts === 'string' && typeof e.t === 'number'));
    const snap = b.diagEvents().find((e) => e.type === 'snapshot');
    check('the snapshot counts the DOM', !!snap && snap.dom > 10);
    const rows = b.window.document.querySelectorAll('#sidebar .session-row').length;
    check('…the sidebar rows', !!snap && rows >= 2 && snap.sidebar_rows === rows);
    check('…the canvases and the live particle marks',
      !!snap && snap.canvases >= 2 && Array.isArray(snap.brand_marks) && snap.brand_marks.includes('#brand-img'));
    check('…the chat log', !!snap && snap.chat_log === 0);
    check('…sidebar rebuilds since load', !!snap && snap.sidebar_renders >= 1);
    check('…the current view', !!snap && snap.view && snap.view.kind === 'home' && 'sidebar_open' in snap.view);
    check('…visibility, socket state and stalls',
      !!snap && snap.visibility === 'visible' && snap.ws === true && snap.stalls === 0 && 'stall_max_ms' in snap);
    check('…memory is null off Chromium', !!snap && snap.memory === null);
    check('the buffer is empty once sent', b.diag.pending().length === 0);

    // Deltas reset per periodic snapshot.
    b.T.renderSidebar();
    b.T.applyChatPage(b.T.newChatState(), { reset: true, cursor: 3, events: [
      { kind: 'user', text: 'SECRET-PROMPT-TEXT do the thing', ts: '2026-12-20T10:00:00Z' },
      { kind: 'assistant', text: 'SECRET-REPLY-TEXT ok', ts: '2026-12-20T10:00:01Z' },
    ] });
    b.intervals.find((i) => i.ms === 60000).fn();
    await settle();
    const snaps = b.diagEvents().filter((e) => e.type === 'snapshot');
    const second = snaps[snaps.length - 1];
    check('the next snapshot counts one rebuild since the last', second.sidebar_renders === 1);
    check('…and the chat page, its reset and its events',
      second.chat_pages === 1 && second.chat_resets === 1 && second.chat_events === 2);
    check('…and sees the chat log grow', second.chat_log >= 2);
    b.intervals.find((i) => i.ms === 60000).fn();
    await settle();
    const third = b.diagEvents().filter((e) => e.type === 'snapshot').pop();
    check('a quiet interval reports zero deltas',
      third.sidebar_renders === 0 && third.chat_pages === 0 && third.chat_events === 0);
    const wire = JSON.stringify(b.sent.filter((m) => m.method === 'web-diag'));
    check('no chat text reaches a batch', !wire.includes('SECRET-PROMPT-TEXT') && !wire.includes('SECRET-REPLY-TEXT'));
  }

  console.log('\nBatching, failure and the buffer cap:');
  {
    const b = boot();
    b.open();
    await settle();
    b.fireTimersAt(0);
    await settle();
    const base = b.diagCalls().length;
    for (let i = 0; i < 120; i++) b.diag.record('probe', { i });
    b.diag.flush();
    await settle(); await settle(); await settle(); await settle();
    const calls = b.diagCalls().slice(base);
    check('120 events go out in batches of at most 50', calls.length === 3 && calls.every((c) => c.params.events.length <= 50));
    // The page's own events (jsdom fires `pageshow` after load) can land among them.
    const order = calls.flatMap((c) => c.params.events).filter((e) => e.type === 'probe').map((e) => e.i);
    check('…in order, each once', order.length === 120 && order.every((v, k) => v === k));

    b.state.reply = 'error';
    b.diag.record('kept', {});
    b.diag.flush();
    await settle(); await settle();
    check('a failed batch goes back to the buffer', b.diag.pending().some((e) => e.type === 'kept'));
    const after = b.diagCalls().length;
    await settle(); await settle();
    check('…with no retry loop', b.diagCalls().length === after);

    for (let i = 0; i < 400; i++) b.diag.record('flood', { i });
    check('the buffer holds at most 300', b.diag.pending().length === 300);
    check('…and counts what it dropped', b.diag.snapshot(false).buffer_dropped >= 101);
    check('…keeping the newest', b.diag.pending().pop().i === 399);
  }

  console.log('\nAn older crowd without web-diag: stop sending:');
  {
    const b = boot();
    b.open();
    await settle();
    b.fireTimersAt(0);
    await settle();
    b.state.reply = 'missing';
    b.diag.record('one', {});
    b.diag.flush();
    await settle(); await settle();
    const calls = b.diagCalls().length;
    b.diag.record('two', {});
    b.diag.flush();
    await settle(); await settle();
    check('after "method not found" no further web-diag call', b.diagCalls().length === calls);
  }

  console.log('\nWhile /rpc is down events wait; nothing opens a socket:');
  {
    const b = boot();
    const sockets = b.sockets.length;
    b.diag.record('offline-probe', {});
    b.diag.flush();
    await settle();
    check('no web-diag call while disconnected', b.diagCalls().length === 0);
    check('no new socket opened by the flush', b.sockets.length === sockets);
    check('the event is still buffered', b.diag.pending().some((e) => e.type === 'offline-probe'));
  }

  console.log('\nA WebGL context loss is logged at once with a snapshot:');
  {
    const b = boot();
    b.T.renderSidebar();
    b.open();
    await settle();
    b.fireTimersAt(0);
    await settle();
    const host = b.window.document.getElementById('brand-img');
    const canvas = host && host.querySelector('canvas');
    check('the sidebar mark mounted a canvas', !!canvas);
    const ev = new b.window.Event('webglcontextlost', { cancelable: true });
    canvas.dispatchEvent(ev);
    await settle();
    const lost = b.diagEvents().find((e) => e.type === 'webgl_context_lost');
    check('a webgl_context_lost event was sent without waiting for a snapshot', !!lost);
    check('…naming the brand mark by host', !!lost && lost.source === 'brand' && lost.host === '#brand-img');
    check('…with visibility and a snapshot of the moment',
      !!lost && lost.visibility === 'visible' && lost.snapshot && lost.snapshot.dom > 0 && lost.snapshot.context_losses === 1);
    check('…in which the lost mark no longer draws',
      !!lost && Array.isArray(lost.snapshot.brand_marks) && !lost.snapshot.brand_marks.includes('#brand-img'));
    check('the mark does not ask for a restore (no preventDefault)', !ev.defaultPrevented);
    check('the mark still falls back to the static crow', !host.classList.contains('live'));
    check('…and leaves the live marks', !b.window.crowBrand.liveMarks().includes('#brand-img'));
    b.diag.contextLost('xterm', null);
    await settle();
    check('the xterm renderer reports as source xterm',
      b.diagEvents().some((e) => e.type === 'webgl_context_lost' && e.source === 'xterm'));
  }

  console.log('\nA lose/restore storm on one canvas is one detailed event plus counts (crow#1845):');
  {
    const b = boot();
    b.T.renderSidebar();
    b.open();
    await settle();
    b.fireTimersAt(0);
    await settle();
    b.fireTimersAt(5000); // the first periodic snapshot
    await settle();
    const host = b.window.document.getElementById('brand-img');
    const canvas = host && host.querySelector('canvas');
    check('the sidebar mark mounted a canvas', !!canvas);
    b.diag.record('marker-before', {});
    let prevented = 0;
    for (let i = 0; i < 100; i++) {
      const lost = new b.window.Event('webglcontextlost', { cancelable: true });
      canvas.dispatchEvent(lost);
      if (lost.defaultPrevented) prevented += 1;
      canvas.dispatchEvent(new b.window.Event('webglcontextrestored'));
    }
    b.diag.record('marker-after', {});
    b.diag.flush();
    for (let i = 0; i < 6; i++) await settle();
    check('no loss in the burst was preventDefault()ed', prevented === 0);
    const evs = b.diagEvents().concat(b.diag.pending());
    const lost = evs.filter((e) => e.type === 'webgl_context_lost');
    const restored = evs.filter((e) => e.type === 'webgl_context_restored');
    const storms = evs.filter((e) => e.type === 'webgl_context_storm');
    check('100 losses log one detailed webgl_context_lost', lost.length === 1);
    check('…which carries the last periodic snapshot as `before`',
      !!lost[0] && lost[0].before && lost[0].before.type === 'snapshot' && lost[0].before.dom > 0);
    check('100 restores log one webgl_context_restored', restored.length === 1);
    check('one webgl_context_storm naming the canvas',
      storms.length === 1 && storms[0].source === 'brand' && storms[0].host === '#brand-img'
      && storms[0].window_losses >= 20);
    check('events around the burst are kept',
      evs.some((e) => e.type === 'marker-before') && evs.some((e) => e.type === 'marker-after'));
    check('nothing was dropped from the buffer', b.diag.snapshot(false).buffer_dropped === 0);
    b.intervals.find((i) => i.ms === 60000).fn();
    await settle();
    const snap = b.diagEvents().filter((e) => e.type === 'snapshot').pop();
    const row = snap && snap.context_losses_by_host && snap.context_losses_by_host['brand #brand-img'];
    check('the next snapshot counts the canvas losses and restores',
      !!row && row.lost === 100 && row.restored === 100 && row.storm === true);
    check('…and the page total', snap.context_losses === 100);
  }

  console.log('\nPer canvas: each canvas gets its own first detailed loss:');
  {
    const b = boot();
    b.diag.contextLost('brand', '.brand-mark.chat-working-mark');
    b.diag.contextLost('brand', '.brand-mark.chat-working-mark');
    b.diag.contextLost('brand', '#brand-img');
    b.diag.contextLost('xterm', null);
    b.diag.contextLost('xterm', null);
    const lost = b.diag.pending().filter((e) => e.type === 'webgl_context_lost');
    check('one detailed loss per canvas', lost.length === 3);
    check('…with no `before` until a periodic snapshot ran', lost.every((e) => e.before === null));
    check('a few losses are not a storm', !b.diag.pending().some((e) => e.type === 'webgl_context_storm'));
    const by = b.diag.snapshot(false).context_losses_by_host;
    check('the counts are per canvas',
      by['brand .brand-mark.chat-working-mark'].lost === 2 && by['brand #brand-img'].lost === 1 && by.xterm.lost === 2);
    check('no losses → context_losses_by_host is null', boot().diag.snapshot(false).context_losses_by_host === null);
  }

  console.log('\nThe stall check (a 50 ms timer, only while the window is in use):');
  {
    const b = boot();
    let now = 1000;
    b.window.performance.now = () => now;
    const ticks = () => b.intervals.filter((i) => i.ms === 50 && !i.cleared);
    // The tick due 50 ms from now arrives after `ms`.
    const tick = (ms) => { now += ms; ticks().forEach((i) => i.fn()); };
    const ticking = () => ticks().length;
    b.diag.start();
    b.diag.snapshot(true);
    tick(50); tick(52);
    tick(434); // blocked for 384 ms past its due time
    tick(50); tick(234); // 184 ms late: not a stall
    let s = b.diag.snapshot(true);
    check('one tick over 250 ms late counts as one stall', s.stalls === 1);
    check('…with its length', s.stall_max_ms === 384);
    check('…and the time it watched', s.stall_watch_ms === 820);
    s = b.diag.snapshot(true);
    check('the counts reset per snapshot', s.stalls === 0 && s.stall_max_ms === 0 && s.stall_watch_ms === 0);

    tick(50);
    b.window.document.hasFocus = () => false;
    b.window.dispatchEvent(new b.window.Event('blur'));
    check('an unfocused window has no stall timer', ticking() === 0);
    check('the snapshot says it is at rest', b.diag.snapshot(false).resting === true);
    now += 60000;
    b.window.dispatchEvent(new b.window.Event('focus'));
    check('one timer again on focus', ticking() === 1);
    tick(50);
    s = b.diag.snapshot(true);
    check('a throttled, unused minute is not a stall, and was not watched', s.stalls === 0 && s.stall_watch_ms === 100);

    Object.defineProperty(b.window.document, 'visibilityState', { configurable: true, get: () => 'hidden' });
    b.window.document.dispatchEvent(new b.window.Event('visibilitychange'));
    check('a hidden page has no stall timer', ticking() === 0);
    now += 9000;
    b.window.document.hasFocus = () => true;
    Object.defineProperty(b.window.document, 'visibilityState', { configurable: true, get: () => 'visible' });
    b.window.document.dispatchEvent(new b.window.Event('visibilitychange'));
    tick(50);
    s = b.diag.snapshot(true);
    check('the gap across a hide is not a stall', s.stalls === 0 && s.stall_watch_ms === 50);
    check('the hide and show are logged',
      b.diag.pending().filter((e) => e.type === 'visibility').map((e) => e.state).join(',') === 'hidden,visible');
    b.diag.stop();
    check('stop() clears the timer', ticking() === 0);
  }

  console.log('\nLifecycle events:');
  {
    const b = boot();
    const pagehide = new b.window.Event('pagehide');
    pagehide.persisted = true;
    b.window.dispatchEvent(pagehide);
    const pageshow = new b.window.Event('pageshow');
    pageshow.persisted = false;
    b.window.dispatchEvent(pageshow);
    b.window.dispatchEvent(new b.window.Event('offline'));
    b.window.dispatchEvent(new b.window.Event('online'));
    const types = b.diag.pending().map((e) => e.type + (e.persisted !== undefined ? ':' + e.persisted : ''));
    check('pagehide with persisted', types.includes('pagehide:true'));
    check('pageshow with persisted', types.includes('pageshow:false'));
    check('offline and online', types.includes('offline') && types.includes('online'));
  }

  console.log('\n' + pass + ' passed, ' + fail + ' failed');
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(2); });
