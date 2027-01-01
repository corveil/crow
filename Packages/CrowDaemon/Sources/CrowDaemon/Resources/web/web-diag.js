'use strict';
// Crow web UI — diagnostic logging to crowd (crow#1801).
//
// On an iPad the sidebar's particle crow sometimes freezes for good (its WebGL
// context was lost, brand-particles.js) and the UI starts to flicker. There is
// no inspector attached there, so this file sends crowd what the page can see
// about itself: a snapshot about every 60 s, and an event for each WebGL
// context loss, visibility change, pagehide/pageshow, online/offline and /rpc
// connect or drop. crowd appends them to ~/.local/share/crow/web-diag.jsonl
// (capped), and `crow web-diag tail` reads them back.
//
// Counts, ids and timings only: never prompts, transcript text, URLs or keys.
// The only frequent work is the stall check's timer, and only while someone is
// using the window. Events wait in a small buffer and go to crowd in batches over the
// existing /rpc socket; while it is down they wait (oldest dropped past the
// cap, and counted), and nothing here opens a socket of its own.
//
// Context losses are storm-proof (crow#1845): a canvas that loses its context
// over and over (a lose → restore loop ran 3,350 times in 20 s on an iPad)
// would otherwise push every other event out of the buffer and out of crowd's
// capped log. Per canvas (source and host) only the first loss is logged in
// full; later losses and restores are counted, reported per canvas in each
// periodic snapshot (`context_losses_by_host`), and a canvas that passes
// STORM_LOSSES in STORM_WINDOW_MS logs one `webgl_context_storm`.
//
// Sampling starts FIRST_SNAPSHOT_MS after the first /rpc open, not at load:
// there is nothing to send before then, and the boot path (or a web test whose
// fake socket never opens) sees no stall check and no RPC from this file.
window.crowDiag = (() => {
  const SNAPSHOT_MS = 60000;
  const FIRST_SNAPSHOT_MS = 5000;
  // A main-thread stall, by how late a timer fires. `longtask` isn't on Safari.
  const STALL_MS = 250;
  const TICK_MS = 50;
  const MAX_BUFFER = 300;
  const MAX_BATCH = 50;
  const UA_MAX = 512;
  const STORM_LOSSES = 20;
  const STORM_WINDOW_MS = 1000;
  // Distinct canvases tracked; past it, new ones share one overflow entry.
  const MAX_CANVASES = 20;

  function newClientId() {
    try {
      const b = new Uint8Array(6);
      crypto.getRandomValues(b);
      return Date.now().toString(36) + '-' + Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');
    } catch (_) {
      return Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10);
    }
  }
  const clientId = newClientId();
  const ua = String((navigator && navigator.userAgent) || '').slice(0, UA_MAX);

  let buffer = [];
  let dropped = 0;
  let inflight = false;
  // An older crowd without `web-diag` answers "method not found": stop
  // sending for this page load rather than retry every minute.
  let unsupported = false;
  let sampling = false;
  let snapshotTimer = 0;
  let startTimer = 0;
  // Totals since load, and per-snapshot deltas (reset by each periodic one).
  const totals = { context_losses: 0, ws_opens: 0, ws_drops: 0 };
  let counts = { sidebar_renders: 0, sidebar_rows_rebuilt: 0, chat_pages: 0, chat_resets: 0, chat_events: 0 };
  let agentRendersAtLast = 0;
  let stallCount = 0;
  let stallMax = 0;
  let watchedMs = 0;
  let tickTimer = 0;
  let lastTick = 0;
  // Per canvas, keyed `source` or `source host`: { lost, restored, storm,
  // windowStart, windowLosses }. Totals since load.
  const canvases = new Map();
  // The last periodic snapshot, carried by each canvas's first loss as
  // `before`: what the page looked like up to a minute ahead of it.
  let lastSnapshot = null;

  const msSinceLoad = () => Math.round(typeof performance !== 'undefined' && performance.now ? performance.now() : 0);

  function record(type, fields) {
    const ev = Object.assign({ type, ts: new Date().toISOString(), t: msSinceLoad() }, fields || {});
    if (buffer.length >= MAX_BUFFER) { buffer.shift(); dropped += 1; }
    buffer.push(ev);
    return ev;
  }

  function count(name, n) {
    counts[name] = (counts[name] || 0) + (typeof n === 'number' ? n : 1);
  }

  function viewKind() {
    if (typeof selectedBoard !== 'undefined' && selectedBoard) return 'board:' + selectedBoard;
    if (typeof location !== 'undefined' && /^#\/settings/.test(location.hash || '')) return 'settings';
    if (typeof agentView !== 'undefined' && agentView) return 'sdk';
    if (typeof chatViewActive !== 'undefined' && chatViewActive) return 'chat';
    if (typeof selectedId !== 'undefined' && selectedId) return 'terminal';
    return 'home';
  }

  function memory() {
    const m = typeof performance !== 'undefined' && performance.memory;
    if (!m) return null; // Chromium only
    return { used: m.usedJSHeapSize, total: m.totalJSHeapSize, limit: m.jsHeapSizeLimit };
  }

  // What the page looks like now. `reset` starts the next interval's deltas
  // (the periodic snapshot); a context-loss snapshot leaves them running.
  function snapshot(reset) {
    const d = document;
    const kids = (id) => { const n = d.getElementById(id); return n ? n.childElementCount : null; };
    const sidebar = d.getElementById('sidebar');
    let animations = null;
    let running = null;
    try {
      if (typeof d.getAnimations === 'function') {
        const list = d.getAnimations();
        animations = list.length;
        running = list.filter((a) => a.playState === 'running').length;
      }
    } catch (_) { animations = null; }
    const agentRenders = typeof agentRenderCount === 'number' ? agentRenderCount : 0;
    const s = {
      dom: d.getElementsByTagName('*').length,
      chat_log: kids('chat-log'),
      agent_log: kids('agent-log'),
      sidebar_rows: sidebar ? sidebar.querySelectorAll('.session-row').length : null,
      animations,
      animations_running: running,
      resting: window.crowMotion ? window.crowMotion.resting() : null,
      canvases: d.getElementsByTagName('canvas').length,
      brand_marks: window.crowBrand && typeof window.crowBrand.liveMarks === 'function' ? window.crowBrand.liveMarks() : null,
      sidebar_renders: counts.sidebar_renders,
      sidebar_rows_rebuilt: counts.sidebar_rows_rebuilt,
      chat_pages: counts.chat_pages,
      chat_resets: counts.chat_resets,
      chat_events: counts.chat_events,
      agent_renders: agentRenders - agentRendersAtLast,
      stalls: stallCount,
      stall_max_ms: Math.round(stallMax),
      stall_watch_ms: Math.round(watchedMs + (tickTimer ? pageTime() - lastTick : 0)),
      context_losses: totals.context_losses,
      context_losses_by_host: lossesByHost(),
      ws: typeof wsConnected === 'boolean' ? wsConnected : null,
      ws_opens: totals.ws_opens,
      ws_drops: totals.ws_drops,
      memory: memory(),
      view: {
        session_id: typeof selectedId !== 'undefined' ? (selectedId || null) : null,
        kind: viewKind(),
        sidebar_open: !!(sidebar && sidebar.offsetWidth > 0),
      },
      visibility: d.visibilityState || null,
      vw: window.innerWidth || 0,
      vh: window.innerHeight || 0,
      buffer_dropped: dropped,
    };
    if (reset) {
      counts = { sidebar_renders: 0, sidebar_rows_rebuilt: 0, chat_pages: 0, chat_resets: 0, chat_events: 0 };
      agentRendersAtLast = agentRenders;
      stallCount = 0;
      stallMax = 0;
      watchedMs = tickTimer ? lastTick - pageTime() : 0; // the tick under way is counted when it ends
    }
    return s;
  }

  // Send what's buffered, one batch at a time, over the /rpc socket when it is
  // already up. A failed batch goes back to the front and waits for the next
  // trigger (no retry loop).
  function flush() {
    if (unsupported || inflight || !buffer.length || typeof rpc !== 'function') return;
    if (typeof wsConnected === 'boolean' && !wsConnected) return;
    const batch = buffer.splice(0, MAX_BATCH);
    inflight = true;
    let ok = false;
    rpc('web-diag', { client_id: clientId, ua, events: batch }, { timeoutMs: 15000 })
      .then(() => { ok = true; }, (err) => {
        if (err && err.code === -32601) { unsupported = true; buffer = []; return; }
        buffer = batch.concat(buffer);
        while (buffer.length > MAX_BUFFER) { buffer.shift(); dropped += 1; }
      })
      .then(() => {
        inflight = false;
        if (ok && buffer.length) flush();
      });
  }

  function takeSnapshot() {
    lastSnapshot = record('snapshot', snapshot(true));
    flush();
  }

  // The stall check: a timer due every TICK_MS that arrives more than STALL_MS
  // late means the main thread was blocked, so a stall of STALL_MS + TICK_MS or
  // more is always caught and none is reported longer than it was. It runs only
  // while someone is using the window (motion.js), for two reasons: a permanent
  // requestAnimationFrame loop kept the page drawing at 60 fps, and a browser
  // slows down a covered window, which used to read as about 80 one-second
  // "stalls" a minute. `stall_watch_ms` says how long it ran, so no stalls in
  // an unused window doesn't read as a smooth one.
  const pageTime = () => (typeof performance !== 'undefined' ? performance.now() : 0);
  function tick() {
    const now = pageTime();
    const late = now - lastTick - TICK_MS;
    if (late > STALL_MS) { stallCount += 1; if (late > stallMax) stallMax = late; }
    watchedMs += now - lastTick;
    lastTick = now;
  }
  const inUse = () => document.visibilityState !== 'hidden' && !(window.crowMotion && window.crowMotion.resting());
  function startTicks() {
    if (!sampling || tickTimer || !inUse()) return;
    lastTick = pageTime();
    tickTimer = setInterval(tick, TICK_MS);
  }
  function stopTicks() {
    if (tickTimer) { clearInterval(tickTimer); watchedMs += pageTime() - lastTick; }
    tickTimer = 0;
  }
  if (window.crowMotion) window.crowMotion.onChange((resting) => { if (resting) stopTicks(); else startTicks(); });

  function start() {
    if (sampling) return;
    sampling = true;
    takeSnapshot();
    snapshotTimer = setInterval(takeSnapshot, SNAPSHOT_MS);
    startTicks();
  }

  function canvasEntry(source, host) {
    let key = host ? source + ' ' + host : String(source);
    if (!canvases.has(key) && canvases.size >= MAX_CANVASES) key = 'other';
    let c = canvases.get(key);
    if (!c) {
      c = { lost: 0, restored: 0, storm: false, windowStart: 0, windowLosses: 0 };
      canvases.set(key, c);
    }
    return c;
  }

  // { "brand .brand-mark.chat-working-mark": { lost, restored, storm } }, or
  // null before any canvas has lost its context.
  function lossesByHost() {
    if (!canvases.size) return null;
    const out = {};
    for (const [key, c] of canvases) out[key] = { lost: c.lost, restored: c.restored, storm: c.storm };
    return out;
  }

  // A WebGL context went away: `source` is 'brand' (a particle mark, by its
  // host) or 'xterm' (the terminal's WebGL renderer). A canvas's first loss
  // goes out at once with a snapshot of the moment and the last periodic one
  // (`before`); later losses are only counted, plus one `webgl_context_storm`
  // once they come STORM_LOSSES within STORM_WINDOW_MS.
  function contextLost(source, host) {
    totals.context_losses += 1;
    const c = canvasEntry(source, host);
    c.lost += 1;
    const now = msSinceLoad();
    if (!c.windowLosses || now - c.windowStart > STORM_WINDOW_MS) { c.windowStart = now; c.windowLosses = 0; }
    c.windowLosses += 1;
    if (c.lost === 1) {
      record('webgl_context_lost', {
        source,
        host: host || null,
        visibility: document.visibilityState || null,
        snapshot: snapshot(false),
        before: lastSnapshot,
      });
      flush();
    } else if (!c.storm && c.windowLosses >= STORM_LOSSES) {
      c.storm = true;
      record('webgl_context_storm', {
        source,
        host: host || null,
        losses: c.lost,
        restores: c.restored,
        window_losses: c.windowLosses,
        window_ms: now - c.windowStart,
      });
      flush();
    }
  }

  // A lost context came back. Only the first restore per canvas is logged;
  // the rest are counted with the losses.
  function contextRestored(source, host) {
    const c = canvasEntry(source, host);
    c.restored += 1;
    if (c.restored === 1) record('webgl_context_restored', { source, host: host || null, losses: c.lost });
  }

  // rpc.js: the /rpc socket opened or dropped (what the Disconnected cover
  // follows). `code` is a drop's close code: 4000 when the page gave up on a
  // link that answered nothing, so a false alarm can be told from a real close. Deferred a tick: an open is reported from inside rpcConnect(),
  // before its promise is stored, so an rpc() issued here would open a second
  // socket.
  function wsChanged(connected, code) {
    if (connected) totals.ws_opens += 1; else totals.ws_drops += 1;
    const ev = { connected: !!connected, opens: totals.ws_opens, drops: totals.ws_drops };
    if (!connected) ev.code = typeof code === 'number' ? code : null;
    record('ws', ev);
    if (!connected) return;
    if (!sampling && !startTimer) startTimer = setTimeout(() => { startTimer = 0; start(); }, FIRST_SNAPSHOT_MS);
    setTimeout(flush, 0);
  }

  function coverChanged(shown) {
    record('conn_cover', { shown: !!shown });
  }

  // Lifecycle. A hide may be the last chance to send (iOS can drop a
  // backgrounded page), so it flushes at once.
  document.addEventListener('visibilitychange', () => {
    const state = document.visibilityState || null;
    record('visibility', { state });
    if (state === 'hidden') { stopTicks(); flush(); } else startTicks();
  });
  window.addEventListener('pagehide', (e) => {
    record('pagehide', { persisted: !!(e && e.persisted) });
    flush();
  });
  window.addEventListener('pageshow', (e) => {
    record('pageshow', { persisted: !!(e && e.persisted) });
    if (e && e.persisted) flush();
  });
  window.addEventListener('online', () => { record('online', {}); flush(); });
  window.addEventListener('offline', () => { record('offline', {}); });

  let standalone = false;
  try {
    standalone = !!(navigator.standalone
      || (typeof matchMedia === 'function' && matchMedia('(display-mode: standalone)').matches));
  } catch (_) { standalone = false; }
  record('boot', {
    vw: window.innerWidth || 0,
    vh: window.innerHeight || 0,
    dpr: window.devicePixelRatio || 1,
    // iPadOS Safari reports a Mac user agent; touch points tell them apart.
    touch: (navigator && navigator.maxTouchPoints) || 0,
    standalone,
    visibility: document.visibilityState || null,
  });

  return {
    clientId,
    record,
    count,
    contextLost,
    contextRestored,
    wsChanged,
    coverChanged,
    snapshot,
    flush,
    start,
    // For web tests: the buffered events.
    pending: () => buffer.slice(),
    stop() { if (snapshotTimer) clearInterval(snapshotTimer); snapshotTimer = 0; stopTicks(); sampling = false; },
  };
})();
