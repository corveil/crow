const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1751: typing in the SDK view's or Chat's message box on an iPad in
// Safari moved the page, and Enter never sent with a hardware keyboard.
// composer-viewport.js, driven against a fake iPad (visualViewport, touch,
// rAF, ResizeObserver, a little fake layout) with the real
// xterm-addon-crow-viewport.js, whose keyboard test and pin it shares:
//
//   1. the box is sized on a hidden copy: never collapsed to `auto`, written
//      only when its height changes, and a log at its bottom isn't clamped
//      up while typing (the old way is run on the same model to show it was);
//   2. a log at its bottom stays there when what is under it changes height,
//      and a scroll the browser makes meanwhile doesn't read as the reader's;
//   3. with a box focused and a keyboard up, the view ends at the visible
//      area's bottom and the window stays at scrollTo(0, 0); one write per
//      frame; released when the keyboard goes or focus leaves; inert on the
//      desktop and for fields outside the views (the board pane, which is
//      sized too, is in layout.test.js: it needs a real layout);
//   4. Enter sends on a desktop and on an iPad with a hardware keyboard, is a
//      newline with an on-screen keyboard and on Android; Shift+Enter never
//      sends;
//   5. the real SDK view and Chat use all of it, and the suggestion chip
//      floats over the log instead of taking its height.

const ADDON_JS = path.join(__dirname,
  '../../CrowTerminal/Sources/CrowTerminal/Resources/xterm/xterm-addon-crow-viewport.js');
const ADDON = fs.readFileSync(ADDON_JS, 'utf8');
const MODULE = fs.readFileSync(path.join(WEB, 'composer-viewport.js'), 'utf8');

const IPAD_UA = 'Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1';
const ANDROID_UA = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Mobile Safari/537.36';
const DESKTOP_UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15';

const LAYOUT = 1024;   // the layout viewport: an iOS keyboard leaves it alone
const VIEW_TOP = 100;  // the views sit below the header
const LINE = 21;       // 16px × 1.35
const PAD = 18;        // 8px + 8px padding, 1px + 1px border

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
function eq(name, got, want) {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) console.log('    got ' + JSON.stringify(got) + ' want ' + JSON.stringify(want));
  check(name, ok);
}

// A device for jsdom. `ios`: an iPad's UA and touch points; `touch`: a
// coarse pointer; `ua` overrides the UA.
function device(window, o) {
  const ios = o.ios !== false && o.touch !== false && !o.ua;
  const touch = o.touch !== false;
  window.matchMedia = (q) => ({ media: q, matches: touch && /coarse/.test(q), addListener() {}, addEventListener() {} });
  Object.defineProperty(window.navigator, 'maxTouchPoints', { configurable: true, value: touch ? 5 : 0 });
  Object.defineProperty(window.navigator, 'platform', { configurable: true, value: ios ? 'iPad' : (touch ? 'Linux armv8l' : 'MacIntel') });
  Object.defineProperty(window.navigator, 'userAgent', { configurable: true, value: o.ua || (ios ? IPAD_UA : DESKTOP_UA) });

  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  const flush = () => { while (frames.length) frames.shift()(); };

  const listeners = {};
  const vv = {
    height: LAYOUT, offsetTop: 0, offsetLeft: 0, scale: 1,
    addEventListener: (t, fn) => { (listeners[t] = listeners[t] || []).push(fn); },
    removeEventListener: (t, fn) => { listeners[t] = (listeners[t] || []).filter((f) => f !== fn); },
  };
  if (o.visualViewport !== false) window.visualViewport = vv;
  Object.defineProperty(window.document.documentElement, 'clientHeight', { configurable: true, value: LAYOUT });

  const pageScrolls = [];
  window.scrollX = 0;
  window.scrollY = 0;
  window.scrollTo = (x, y) => {
    pageScrolls.push([x || 0, y || 0]);
    vv.offsetTop = 0; vv.offsetLeft = 0; window.scrollX = 0; window.scrollY = 0;
  };

  const observers = [];
  window.ResizeObserver = class {
    constructor(cb) { this.cb = cb; this.targets = []; observers.push(this); }
    observe(el) { this.targets.push(el); }
    unobserve() {}
    disconnect() { this.targets = []; }
  };
  const resized = () => observers.forEach((ob) => ob.targets.length && ob.cb(ob.targets.map((target) => ({ target }))));

  const emit = (type) => (listeners[type] || []).forEach((fn) => fn());
  return {
    vv, listeners, frames, flush, pageScrolls, resized, emit,
    // A keyboard of `px`, iOS-style: the visible area shrinks, the layout doesn't.
    keyboard: (px) => { vv.height = LAYOUT - px; emit('resize'); },
    // Safari chasing the caret: the visual viewport scrolled down.
    pan: (px) => { vv.offsetTop = px; window.scrollY = px; emit('scroll'); },
  };
}

// Fake layout for a textarea: its own height when one is set, else its text's
// (`auto`). Reading its scrollHeight is a forced layout: `onLayout` runs.
function layoutTextarea(window, ta, o) {
  const width = (o && o.width) || 300;
  ta.getBoundingClientRect = () => ({ top: 0, bottom: 0, left: 0, right: width, width, height: 0 });
  const lines = () => Math.max(1, String(ta.value).split('\n').length);
  Object.defineProperty(ta, 'scrollHeight', { configurable: true, get() {
    if (o && o.onLayout) o.onLayout();
    return lines() * LINE + PAD;
  } });
}

// The mirror: jsdom has no layout, so its scrollHeight is its text's lines.
function layoutMirror(window) {
  const proto = window.HTMLTextAreaElement.prototype;
  const own = Object.getOwnPropertyDescriptor(window.Element.prototype, 'scrollHeight');
  Object.defineProperty(proto, 'scrollHeight', { configurable: true, get() {
    if (this.id === 'composer-measure') {
      if (!(parseFloat(this.style.width) > 0)) return 0;
      return Math.max(1, String(this.value).split('\n').length) * LINE + PAD;
    }
    return own ? own.get.call(this) : 0;
  } });
}

// A log with a scrollTop the "browser" clamps, and a box under it.
function fakeLog(log, o) {
  const st = { top: 0, height: o.height || 2000 };
  Object.defineProperty(log, 'scrollHeight', { configurable: true, get: () => st.height });
  Object.defineProperty(log, 'clientHeight', { configurable: true, get: () => o.clientHeight() });
  const max = () => Math.max(0, st.height - o.clientHeight());
  Object.defineProperty(log, 'scrollTop', { configurable: true,
    get: () => st.top,
    set: (v) => { const next = Math.max(0, Math.min(v, max())); if (next !== st.top) { st.top = next; if (o.onScroll) o.onScroll(); } } });
  return { clamp() { const next = Math.min(st.top, max()); if (next !== st.top) { st.top = next; if (o.onScroll) o.onScroll(); } }, max, st };
}

const fromBottom = (log) => log.scrollHeight - log.scrollTop - log.clientHeight;

// The module (and the addon it shares) in a bare page.
function unitWorld(o) {
  const opts = o || {};
  const dom = new JSDOM(`<!doctype html><html><head></head><body>
    <header><input id="elsewhere"></header>
    <div id="agent-view"><div id="agent-log"></div><textarea id="agent-input" rows="1"></textarea></div>
    <div id="chat-view"><div id="chat-log"></div><textarea id="chat-input" rows="1"></textarea></div>
  </body></html>`, { runScripts: 'outside-only', url: 'http://localhost/', pretendToBeVisual: true });
  const { window } = dom;
  const d = device(window, opts);
  layoutMirror(window);
  for (const id of ['agent-view', 'chat-view']) {
    const view = window.document.getElementById(id);
    view.getBoundingClientRect = () => ({ top: VIEW_TOP, bottom: LAYOUT, left: 0, right: 800, width: 800, height: LAYOUT - VIEW_TOP });
    Object.defineProperty(view, 'clientHeight', { configurable: true, get: () => (opts.hidden ? 0 : LAYOUT - VIEW_TOP) });
  }
  const ctx = dom.getInternalVMContext();
  if (opts.addon !== false) vm.runInContext(ADDON, ctx, { filename: 'xterm-addon-crow-viewport.js' });
  vm.runInContext(MODULE + `
;globalThis.__m = { composerFitHeight, composerPinLog, composerEnterSends, composerHardwareKeyboard,
  composerViewportInit, get vv() { return composerViewport.vv; } };`, ctx, { filename: 'composer-viewport.js' });
  const M = ctx.__m;
  const $ = (id) => window.document.getElementById(id);
  const focus = (id) => { $(id).focus(); $(id).dispatchEvent(new window.FocusEvent('focusin', { bubbles: true })); };
  const blur = (id) => { $(id).blur(); window.document.dispatchEvent(new window.FocusEvent('focusout', { bubbles: true })); };
  return Object.assign({ window, M, $, focus, blur, doc: window.document }, d);
}

// The real client, as index.html loads it, with the addon ahead of it.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  ensureAgentDom: () => ensureAgentDom(),
  ensureChatDom: () => ensureChatDom(),
  agentSuggestionRender: () => agentSuggestionRender(),
  get agentView() { return agentView; },
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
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
    alertModal = function () {};
  },
  chatSends: [],
  stubChatSend() { sendChatMessage = function () { globalThis.__t.chatSends.push(1); }; },
  setRpc(fn) { rpc = fn; },
  setSubscribe(fn) { subscribeAgentEvents = fn; },
};
`;
const CSS = fs.readFileSync(path.join(WEB, 'agent-view.css'), 'utf8');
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
const SDK_ID = 'sess-sdk';
const sdkRow = () => ({ id: SDK_ID, name: 'sdk-one', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: '/wt/a',
  agent_runner: { state: 'running', connected: true, runner_id: 'r1', turn_state: 'idle', pending_requests: [], stop: null, context: null, model: null },
  agent_queue: { paused: false, pause_reason: null, entries: [] },
  agent_options: { model: null, effort: null, permission_mode: 'default' } });
const tick = () => new Promise((r) => setImmediate(r));
async function settle() { for (let i = 0; i < 15; i++) await tick(); }

function clientWorld(o) {
  const opts = o || {};
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.clearInterval = () => {};
  window.setTimeout = () => 0;
  window.clearTimeout = () => {};
  window.HTMLElement.prototype.scrollIntoView = function () {};
  const d = device(window, opts);
  layoutMirror(window);
  const ctx = dom.getInternalVMContext();
  vm.runInContext(ADDON, ctx, { filename: 'xterm-addon-crow-viewport.js' });
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.calls = [];
  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = { sessionId, handlers, items: new Map(), awaiting: true, closed: false, unsubscribe() { stream.closed = true; } };
    T.streams.push(stream);
    return stream;
  });
  T.server = { sessions: [sdkRow()] };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') return { sessions: T.server.sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'get-config') return { config: JSON.stringify({}) };
    if (method === 'send') return { sent: true, route: 'sdk' };
    return {};
  });
  T.sessions = T.server.sessions;
  T.sessionsLoaded = true;
  T.window = window;
  T.doc = window.document;
  T.$ = (id) => window.document.getElementById(id);
  T.sends = () => T.calls.filter((c) => c.method === 'send').length;
  return Object.assign(T, d);
}

function enter(window, target, init) {
  const e = new window.KeyboardEvent('keydown', Object.assign({ key: 'Enter', bubbles: true, cancelable: true }, init || {}));
  target.dispatchEvent(e);
  return e;
}

(async () => {
  // -------------------------------------------------------------------------
  console.log('1. The box is sized on a hidden copy:');
  {
    const W = unitWorld();
    const input = W.$('agent-input');
    const writes = [];
    let layouts = 0;
    layoutTextarea(W.window, input, { onLayout: () => { layouts++; } });
    const style = input.style;
    const desc = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(style), 'height');
    Object.defineProperty(style, 'height', { configurable: true,
      get() { return desc.get.call(style); },
      set(v) { writes.push(v); desc.set.call(style, v); } });

    input.value = 'one line';
    W.M.composerFitHeight(input);
    eq('one line: one row tall', input.style.height, (LINE + PAD) + 'px');
    input.value = 'one line, longer';
    W.M.composerFitHeight(input);
    eq('the same height again: nothing written', writes.length, 1);
    input.value = 'one\ntwo\nthree';
    W.M.composerFitHeight(input);
    eq('three lines: three rows', input.style.height, (3 * LINE + PAD) + 'px');
    input.value = new Array(20).fill('x').join('\n');
    W.M.composerFitHeight(input);
    eq('twenty lines: capped at 160px', input.style.height, '160px');
    check('the box was never collapsed to auto', !writes.includes('auto'));
    eq('nor laid out to measure it', layouts, 0);
    const m = W.$('composer-measure');
    check('the copy is out of sight, unfocusable and hidden from readers',
      !!m && m.tabIndex === -1 && m.readOnly && m.getAttribute('aria-hidden') === 'true' && m.style.visibility === 'hidden');
    eq('it takes the box\'s width', m.style.width, '300px');
    eq('and holds no text between measures', m.value, '');
    W.M.composerFitHeight(input, 'a suggestion\non two lines');
    eq('a suggestion is measured in the box\'s place, the box left empty of it',
      [input.style.height, input.value.includes('suggestion')], [(2 * LINE + PAD) + 'px', false]);
  }

  console.log('…so a log at its bottom isn\'t clamped up while typing:');
  {
    // The box under the log: its set height; `auto` is one row (rows=1).
    const run = (useNew) => {
      const W = unitWorld();
      const input = W.$('agent-input');
      const log = W.$('agent-log');
      const boxHeight = () => (input.style.height === 'auto' || !input.style.height
        ? LINE + PAD : parseFloat(input.style.height));
      // Reading the box's scrollHeight is a forced layout: the log clamps.
      let logModel = null;
      layoutTextarea(W.window, input, { onLayout: () => logModel && logModel.clamp() });
      logModel = fakeLog(log, { clientHeight: () => 800 - boxHeight() });
      input.value = 'one\ntwo\nthree\nfour\nfive\nsix';
      input.style.height = (6 * LINE + PAD) + 'px';
      log.scrollTop = log.scrollHeight; // at the bottom
      input.value += 'x'; // a keystroke
      if (useNew) W.M.composerFitHeight(input);
      else { input.style.height = 'auto'; input.style.height = Math.min(input.scrollHeight, 160) + 'px'; }
      return fromBottom(log);
    };
    const old = run(false);
    check('(the old way, collapsing the box, left a six-line draft\'s log ' + old + 'px up: past 80, "↓ Latest")', old > 80);
    eq('the new way: still at the bottom', run(true), 0);
  }
  console.log('2. A log at its bottom stays there:');
  {
    const W = unitWorld();
    const log = W.$('agent-log');
    let boxHeight = 39;
    let pinned = true;
    const scrolls = [];
    const model = fakeLog(log, { clientHeight: () => 800 - boxHeight, onScroll: () => scrolls.push(fromBottom(log)) });
    const pin = W.M.composerPinLog(log, () => pinned);
    check('one pin per log', W.M.composerPinLog(log, () => pinned) === pin);
    log.scrollTop = log.scrollHeight;
    boxHeight = 81; // the box grows by two lines
    check('between the change and the observer, scrolls are the browser\'s', pin.resizing());
    W.resized();
    eq('pinned: back at the bottom', fromBottom(log), 0);
    check('and the change is seen', !pin.resizing());
    boxHeight = 39; // the chip goes, the box shrinks: the browser clamps
    model.clamp();
    W.resized();
    eq('shrinking under it: still at the bottom', fromBottom(log), 0);
    pinned = false;
    log.scrollTop = 500;
    boxHeight = 160;
    W.resized();
    eq('scrolled up: left where the reader put it', log.scrollTop, 500);
  }

  // -------------------------------------------------------------------------
  console.log('3. On an iPad, the view ends where the visible area ends:');
  {
    const W = unitWorld();
    check('subscribes to visualViewport on a touch screen', !!W.M.vv
      && (W.listeners.resize || []).length === 1 && (W.listeners.scroll || []).length === 1);
    const view = W.$('agent-view');
    W.focus('agent-input');
    W.flush();
    eq('focused, no keyboard: untouched', view.style.maxHeight, '');
    W.keyboard(400);
    W.flush();
    eq('a 400px keyboard: the view ends at its top', view.style.maxHeight, (LAYOUT - 400 - VIEW_TOP) + 'px');
    check('marked, so the box drops the home-indicator inset', view.classList.contains('composer-keyboard'));
    const before = W.pageScrolls.length;
    W.pan(180);
    eq('Safari chasing the caret is scrolled back at once, before the frame',
      [W.pageScrolls.length - before, W.frames.length > 0], [1, true]);
    W.flush();
    eq('and the view keeps its height (the stale pan is not counted)', view.style.maxHeight, (LAYOUT - 400 - VIEW_TOP) + 'px');
    for (let i = 0; i < 6; i++) { W.vv.height = LAYOUT - 400 - i * 10; W.emit('resize'); }
    eq('a burst of viewport events: one frame', W.frames.length, 1);
    W.flush();
    eq('sized once, to the last of them', view.style.maxHeight, (LAYOUT - 450 - VIEW_TOP) + 'px');
    W.keyboard(60);
    W.flush();
    eq('a hardware keyboard\'s bar covering 60px: the view ends above it', view.style.maxHeight, (LAYOUT - 60 - VIEW_TOP) + 'px');
    W.keyboard(0);
    W.flush();
    eq('keyboard gone: the stylesheet\'s height again', [view.style.maxHeight, view.classList.contains('composer-keyboard')], ['', false]);
    W.keyboard(400);
    W.flush();
    W.blur('agent-input');
    W.flush();
    eq('focus leaves the box: released', view.style.maxHeight, '');
    W.vv.scale = 2;
    W.focus('agent-input');
    W.flush();
    eq('pinch-zoomed: left alone', view.style.maxHeight, '');
    W.vv.scale = 1;
    W.focus('chat-input');
    W.flush();
    eq('Chat\'s box: Chat\'s view sized the same way', W.$('chat-view').style.maxHeight, (LAYOUT - 400 - VIEW_TOP) + 'px');
    eq('…and the SDK view released', view.style.maxHeight, '');
    W.blur('chat-input');
    W.focus('elsewhere');
    const pans = W.pageScrolls.length;
    W.pan(120);
    W.flush();
    eq('a field outside the views: nothing sized, nothing pinned',
      [W.$('chat-view').style.maxHeight, view.style.maxHeight, W.pageScrolls.length - pans], ['', '', 0]);
  }
  {
    const W = unitWorld({ hidden: true });
    W.focus('agent-input');
    W.keyboard(400);
    W.flush();
    eq('a hidden view is not sized', W.$('agent-view').style.maxHeight, '');
  }
  {
    const W = unitWorld({ touch: false });
    W.focus('agent-input');
    W.keyboard(400);
    W.flush();
    check('desktop (the app\'s WKWebView has visualViewport too): inert',
      !W.M.vv && !(W.listeners.resize || []).length && W.$('agent-view').style.maxHeight === '');
  }
  {
    const W = unitWorld({ visualViewport: false });
    check('no visualViewport: inert', !W.M.vv);
  }
  {
    const W = unitWorld({ addon: false });
    check('without the terminal\'s viewport addon: inert', !W.M.vv);
  }

  // -------------------------------------------------------------------------
  console.log('4. Enter:');
  {
    const key = (W, init) => new W.window.KeyboardEvent('keydown', Object.assign({ key: 'Enter' }, init || {}));
    const desk = unitWorld({ touch: false });
    check('desktop: Enter sends', desk.M.composerEnterSends(key(desk)));
    check('desktop: Shift+Enter is a newline', !desk.M.composerEnterSends(key(desk, { shiftKey: true })));
    check('desktop: Enter while composing (IME) doesn\'t send', !desk.M.composerEnterSends(key(desk, { isComposing: true })));
    check('desktop: other keys don\'t send', !desk.M.composerEnterSends(new desk.window.KeyboardEvent('keydown', { key: 'a' })));
    const ipad = unitWorld();
    ipad.focus('agent-input');
    check('iPad, hardware keyboard (nothing keyboard-sized on screen): Enter sends',
      ipad.M.composerHardwareKeyboard() && ipad.M.composerEnterSends(key(ipad)));
    check('iPad, hardware keyboard: Shift+Enter is a newline', !ipad.M.composerEnterSends(key(ipad, { shiftKey: true })));
    ipad.keyboard(60);
    check('iPad, hardware keyboard with its shortcut bar: Enter sends', ipad.M.composerEnterSends(key(ipad)));
    ipad.keyboard(400);
    check('iPad, on-screen keyboard: Enter is a newline',
      !ipad.M.composerHardwareKeyboard() && !ipad.M.composerEnterSends(key(ipad)));
    ipad.pan(250);
    check('…even while Safari has scrolled the visible area', !ipad.M.composerEnterSends(key(ipad)));
    const android = unitWorld({ ua: ANDROID_UA });
    check('Android (the layout shrinks with its keyboard, so it never looks covered): Enter is a newline',
      !android.M.composerEnterSends(key(android)));
    const noAddon = unitWorld({ addon: false });
    check('touch without the viewport addon: Enter is a newline', !noAddon.M.composerEnterSends(key(noAddon)));
  }

  // -------------------------------------------------------------------------
  console.log('5. The SDK view uses it:');
  {
    const T = clientWorld();
    await T.selectSession(SDK_ID);
    await settle();
    const stream = T.streams[T.streams.length - 1];
    stream.awaiting = false;
    stream.handlers.onSync(stream);
    T.flush();
    await settle();
    const input = T.$('agent-input');
    const log = T.$('agent-log');
    check('the view is open', !!input && !!log);
    check('its log is pinned', !!log.__composerPin);
    T.agentView.stuck = true;
    let under = 120;
    fakeLog(log, { clientHeight: () => 700 - under });
    log.scrollTop = log.scrollHeight;
    under = 200; // the box grows, a tray opens
    T.resized();
    eq('stuck: still at the bottom after what is under the log grows', fromBottom(log), 0);
    under = 140;
    log.dispatchEvent(new T.window.Event('scroll'));
    check('a scroll mid-change doesn\'t unstick it, and "↓ Latest" stays hidden',
      T.agentView.stuck && T.$('agent-jump').hidden);
    T.resized();
    log.dispatchEvent(new T.window.Event('scroll'));
    check('after the change, scrolls are the reader\'s again', T.agentView.stuck);

    input.focus();
    input.dispatchEvent(new T.window.FocusEvent('focusin', { bubbles: true }));
    const view = T.$('agent-view');
    view.getBoundingClientRect = () => ({ top: VIEW_TOP, bottom: LAYOUT, left: 0, right: 800, width: 800, height: 0 });
    Object.defineProperty(view, 'clientHeight', { configurable: true, value: LAYOUT - VIEW_TOP });
    T.keyboard(380);
    T.flush();
    eq('focused with the on-screen keyboard: the view ends at it', view.style.maxHeight, (LAYOUT - 380 - VIEW_TOP) + 'px');
    input.value = 'hello';
    let e = enter(T.window, input);
    await settle();
    eq('on-screen keyboard: Enter is a newline', [e.defaultPrevented, T.sends()], [false, 0]);
    T.keyboard(0);
    T.flush();
    e = enter(T.window, input);
    await settle();
    eq('hardware keyboard: Enter sends', [e.defaultPrevented, T.sends()], [true, 1]);
    input.value = 'more';
    e = enter(T.window, input, { shiftKey: true });
    await settle();
    eq('hardware keyboard: Shift+Enter is a newline', [e.defaultPrevented, T.sends()], [false, 1]);

    const chip = T.$('agent-suggestion-chip');
    const rule = (CSS.match(/\.agent-suggestion-chip \{[^}]*\}/) || [''])[0];
    check('the suggestion chip floats over the log, out of the layout', /position: absolute/.test(rule));
    T.agentView.suggestion = { text: 'Run the tests', turn_id: 't1' };
    input.value = '';
    const root = T.$('agent-view');
    root.getBoundingClientRect = () => ({ top: VIEW_TOP, bottom: 900, left: 0, right: 800, width: 800, height: 800 });
    log.getBoundingClientRect = () => ({ top: VIEW_TOP, bottom: 790, left: 0, right: 800, width: 800, height: 690 });
    T.agentSuggestionRender();
    eq('shown just above what sits under the log', [chip.hidden, chip.style.bottom], [false, '118px']);
  }

  console.log('…and so does Chat:');
  {
    const T = clientWorld();
    T.ensureChatDom();
    T.stubChatSend();
    const input = T.$('chat-input');
    check('Chat\'s log is pinned', !!T.$('chat-log').__composerPin);
    input.focus();
    input.dispatchEvent(new T.window.FocusEvent('focusin', { bubbles: true }));
    input.value = 'hi';
    let e = enter(T.window, input);
    eq('hardware keyboard: Enter sends', [e.defaultPrevented, T.chatSends.length], [true, 1]);
    T.keyboard(400);
    e = enter(T.window, input);
    eq('on-screen keyboard: Enter is a newline', [e.defaultPrevented, T.chatSends.length], [false, 1]);
    const log = T.$('chat-log');
    let under = 100;
    fakeLog(log, { clientHeight: () => 600 - under });
    log.scrollTop = log.scrollHeight;
    log.dispatchEvent(new T.window.Event('scroll'));
    under = 180;
    T.resized();
    eq('at its bottom, it stays there as the box grows', fromBottom(log), 0);
    log.scrollTop = 100;
    log.dispatchEvent(new T.window.Event('scroll'));
    under = 120;
    T.resized();
    eq('scrolled up, it stays put', log.scrollTop, 100);
  }

  console.log('index.html and crowd load it:');
  {
    const index = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');
    check('after the viewport addon, before both views',
      index.indexOf('/xterm/xterm-addon-crow-viewport.js') < index.indexOf('/composer-viewport.js')
      && index.indexOf('/composer-viewport.js') < index.indexOf('/chat.js')
      && index.indexOf('/composer-viewport.js') < index.indexOf('/agent-view.js'));
    const assets = fs.readFileSync(path.join(WEB, '../../StaticAssets.swift'), 'utf8');
    check('crowd serves it', assets.includes('"composer-viewport.js"'));
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
