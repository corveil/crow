const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// CROW-934: a shell's local history against tmux's. xterm holds less than the
// pane does for two reasons: the attach asks only for the newest 2,000 lines, so
// typing isn't stuck behind megabytes of history on a slow link, and tmux
// collapses redraws for a slow client, so live output arrives with lines missing
// (measured 337 of 20000 for a browser-paced reader). Both are repaired by asking
// crowd for a replay (`select-window` → `capture-pane`), and each way of asking
// has its own brake here.
//
// The harness fakes BOTH timers and the clock, and sends every frame through the
// real `writeTerminalFrame`, because every bug found in review so far has lived
// across a timer boundary on the frame path (#935).
const epilogue = `
;globalThis.__t = {
  maybeHydrateScrollback(){ return maybeHydrateScrollback(); },
  writeTerminalFrame(d){ return writeTerminalFrame(d); },
  resetScrollbackSync(){ return resetScrollbackSync(); },
  requestReplay(lines){ return requestReplay(lines); },
  attachReplayLines(){ return attachReplayLines(); },
  scrollLocal(n){ return scrollLocal(n); },
  withAllScrollback(fn){ return withAllScrollback(fn); },
  handleTerminalKey(e){ return handleTerminalKey(e); },
  showTerminalMenu(e){ return showTerminalMenu(e); },
  set term(v){ term = v; },
  set termWs(v){ termWs = v; },
  set searchAddon(v){ searchAddon = v; },
  set textPrompt(v){ textPrompt = v; },
  set showNoticeToast(v){ showNoticeToast = v; },
  set activeTerminal(v){ activeTerminal = v; },
  get scrollbackDirty(){ return scrollbackDirty; },
  get scrollbackPartial(){ return scrollbackPartial; },
  get replayWait(){ return replayWait; },
  ATTACH_REPLAY_LINES, REPLAY_WAIT_MAX_MS, HYDRATE_MIN_INTERVAL_MS, HYDRATE_SCROLL_IDLE_MS,
};
`;
const appjs = loadClientSource() + epilogue;

const dom = new JSDOM(
  `<!doctype html><html><body><div id="terminal"></div></body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.WebSocket.OPEN = 1;
window.TextEncoder = TextEncoder;
window.setInterval = () => 0;
window.requestAnimationFrame = () => 0;

// Fake clock + timers. Timers carry their due time so `advance` can fire only
// what has actually come due — the deadline cases depend on that ordering.
let fakeNow = 1e6;
window.Date.now = () => fakeNow;
let timerSeq = 1;
const timers = new Map();
window.setTimeout = (fn, ms) => { const id = timerSeq++; timers.set(id, { fn, due: fakeNow + (ms || 0) }); return id; };
window.clearTimeout = (id) => { timers.delete(id); };
function advance(ms) {
  fakeNow += ms;
  for (const [id, t] of [...timers.entries()]) {
    if (t.due <= fakeNow) { timers.delete(id); t.fn(); }
  }
}

const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(appjs, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run (app.js threw before it)'); process.exit(2); }

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };

// ---- Fakes -----------------------------------------------------------------

const ROWS = 40;
const CLEAR = '\x1b[H\x1b[2J\x1b[3J';
const bytes = (s) => window.Uint8Array.from(Buffer.from(s, 'latin1')).buffer;

// `baseY` is how many lines have scrolled off the top; `viewportY` is where the
// user is looking, 0 == the very top, baseY == the live edge. A replay frame sets
// `baseY` to what `pane` holds, capped at the lines the page asked for. `moves`
// counts calls that would move the viewport: the bookkeeping must never make one.
let sends, fake, pane;
let notices = [];
T.showNoticeToast = (text) => notices.push(text);
const wrap = window.document.createElement('div');
wrap.id = 'terminal-wrap';
window.document.body.appendChild(wrap);

function setup({ agentSurface = false, usesAltScreen = false, baseY = 0, viewportY = baseY,
                 readyState = 1, window: win = 7, history = 20000 } = {}) {
  sends = [];
  notices = [];
  timers.clear();
  pane = history;
  fake = {
    rows: ROWS, cols: 120,
    buffer: { active: { baseY, viewportY, cursorY: 5 } },
    moves: 0,
    scrollToTop() { this.moves++; },
    scrollToBottom() { this.moves++; },
    scrollLines() { this.moves++; },
    registerMarker(offset) {
      const b = this.buffer.active;
      const mark = { line: b.baseY + b.cursorY + offset, isDisposed: false, dispose() { this.isDisposed = true; } };
      this.marks.push(mark);
      return mark;
    },
    marks: [],
    getSelection() { return ''; },
    // xterm keeps the cursor's row and moves it to the top.
    clear() { const b = this.buffer.active; b.baseY = b.viewportY = b.cursorY = 0; },
    selectAll() { this.selectedAll = (this.selectedAll || 0) + 1; },
    // Live output repaints the screen, and xterm drops the markers on rows it erases.
    write(data, cb) {
      if (data[0] !== 0x1b) this.marks.forEach((m) => { if (m.line >= this.buffer.active.baseY) m.dispose(); });
      if (cb) cb();
    },
  };
  T.term = fake;
  T.termWs = { readyState, send(s) { sends.push(JSON.parse(s)); } };
  T.activeTerminal = win === null ? null
    : { id: 't1', window: win, agent_surface: agentSurface, uses_alternate_screen: usesAltScreen };
  T.resetScrollbackSync();
}
const selects = () => sends.filter((m) => m.type === 'select-window');
const asked = () => selects()[selects().length - 1];

// crowd answers the last request. The reader stays where they were, measured
// from the live edge (replay-scroll.test.js covers that part).
function land() {
  const b = fake.buffer.active;
  const up = b.baseY - b.viewportY;
  const want = asked().lines;
  b.baseY = Math.min(pane, want === undefined ? Infinity : want);
  b.viewportY = Math.max(0, b.baseY - up);
  T.writeTerminalFrame(bytes(CLEAR + 'history'));
}
// Live output: one socket message, and one onScroll per line pushed.
function output(lines) {
  pane += lines;
  T.writeTerminalFrame(bytes('output\r\n'));
  const b = fake.buffer.active;
  for (let i = 0; i < lines; i++) {
    const atEdge = b.viewportY >= b.baseY;
    b.baseY += 1;
    if (atEdge) b.viewportY = b.baseY;
    T.maybeHydrateScrollback();
  }
}
// A burst tmux thinned: the pane scrolled `lines`, the page's buffer grew by `got`.
function burst(lines, got) { pane += lines - got; output(got); }
// Typing: output that scrolls nothing.
function echo() { T.writeTerminalFrame(bytes('x')); }
function scrollTo(viewportY) { fake.buffer.active.viewportY = viewportY; T.maybeHydrateScrollback(); }
const edge = () => fake.buffer.active.baseY;

// What onopen does for a shell with a long history.
function attach(opts) {
  setup(opts);
  T.requestReplay(T.attachReplayLines());
  land();
}

// ---- Attach ----------------------------------------------------------------

console.log('an attach asks a shell for its newest lines only');
{
  attach();
  check('the newest 2,000', selects().length === 1 && asked().window === 7 && asked().lines === 2000);
  check('  ... and knows there is more', T.scrollbackPartial === true);
  attach({ history: 300 });
  check('a short history came whole, so there is nothing more to fetch', T.scrollbackPartial === false);
  scrollTo(0);
  advance(1000);
  check('  ... and going to the top asks for nothing', selects().length === 1);
}
{
  setup({ agentSurface: true });
  check('an agent gets everything: it never fetches later (CROW-1048)', T.attachReplayLines() === undefined);
  setup({ baseY: 2000, viewportY: 2000 });
  check('a shell at the live edge asks for the newest 2,000 lines', T.attachReplayLines() === 2000);
  setup({ baseY: 50000, viewportY: 45000 });
  check('a reader further up asks for 2,000 more than that, not for everything', T.attachReplayLines() === 7000);
}

// ---- Nothing for a reader at the live edge ---------------------------------

console.log('\n  at the live edge');
{
  attach();
  for (let i = 0; i < 5; i++) { output(100); advance(6000); }
  check('commands with long output fetch nothing', selects().length === 1);
}

// ---- The top ---------------------------------------------------------------

console.log('\n  reaching the top');
{
  attach();
  scrollTo(1000);
  advance(1000);
  check('scrolling up through replayed lines fetches nothing', selects().length === 1);
  scrollTo(0);
  check('the top of a cut-off history fetches all of it', selects().length === 2 && asked().lines === undefined);
  check('  ... and says so on screen', wrap.classList.contains('history-loading'));
  for (let i = 0; i < 500; i++) T.maybeHydrateScrollback();
  check('  ... once, however often xterm reports the position', selects().length === 2);
  advance(60000);
  check('  ... even when it takes a minute to arrive', selects().length === 2);
  land();
  check('then the whole history is here', T.scrollbackPartial === false && edge() === 20000);
  check('  ... and the note is gone', !wrap.classList.contains('history-loading'));
  check('the bookkeeping never moved the viewport', fake.moves === 0);
  scrollTo(0);
  advance(10000);
  check('the top of a whole history asks for nothing', selects().length === 2);
}
{
  // Parked at the top while a build prints. xterm reports `viewportY === 0` for
  // every line; one capture per line was the #935 loop.
  attach();
  scrollTo(0);
  land();
  scrollTo(0);
  for (let i = 0; i < 200; i++) { output(1); advance(100); }
  check('a reader parked at the top of a busy shell triggers no more captures', selects().length === 2);
}
{
  attach();
  output(3); // dirty, so leaving the live edge heals
  scrollTo(edge() - 3);
  check('a heal is on its way', selects().length === 2 && asked().lines === 2000);
  scrollTo(0);
  check('reaching the top meanwhile does not ask twice at once', selects().length === 2);
  fake.buffer.active.viewportY = 0;
  const b = fake.buffer.active;
  b.baseY = 2000;
  T.writeTerminalFrame(bytes(CLEAR));
  check('  ... and fetches the rest when the heal lands', selects().length === 3 && asked().lines === undefined);
}
{
  setup({ readyState: 3 /* CLOSED */ });
  T.requestReplay(2000);
  check('a closed socket asks for nothing', selects().length === 0);
  setup({ window: null });
  T.requestReplay(2000);
  check('nor does a tab without a window', selects().length === 0);
}

// ---- Holes in live output --------------------------------------------------

console.log('\n  scrolling up into live output');
{
  attach();
  output(300);
  scrollTo(edge() - 3);
  check('leaving the live edge fetches the newest lines again', selects().length === 2 && asked().lines === 2000);
  land();
  output(1);
  scrollTo(edge() - 200);
  advance(2 * T.HYDRATE_MIN_INTERVAL_MS);
  check('rows that came from a replay have no holes, so reading them fetches nothing', selects().length === 2);
}
{
  attach();
  output(5000);
  advance(10000);
  scrollTo(edge() - 4000);
  check('a reader further up than 2,000 lines gets enough to keep their place',
    asked().lines === 4000 + ROWS);
}
{
  // CROW-1026: the debounce re-arms on every scroll and every line pushed.
  attach();
  output(300);
  scrollTo(edge() - 3);
  land();
  scrollTo(edge()); // back down
  output(300);
  scrollTo(edge() - 3);
  check('a second heal within 5 s waits', selects().length === 2);
  advance(T.HYDRATE_MIN_INTERVAL_MS);
  check('  ... and then runs by itself', selects().length === 3);
}
{
  attach();
  output(300);
  scrollTo(edge() - 3);
  // The reply is overtaken by nothing: what was sent before it is inside it.
  T.writeTerminalFrame(bytes('sent before the capture'));
  land();
  check('output sent before the replay is in the replay', T.scrollbackDirty === false);
  T.writeTerminalFrame(bytes('sent after\r\n'));
  check('output sent after it may have holes', T.scrollbackDirty === true);
}
{
  // Ctrl-C on a slow link: crowd drops the output it still holds, sends CAN, and
  // tmux draws the screen again. The dropped lines are only in the pane.
  const CAN = '\x18';
  const skip = (lines) => { pane += lines; T.writeTerminalFrame(bytes(CAN)); };
  attach();
  skip(13000);
  check('output dropped on Ctrl-C counts as missing, whatever is drawn next', T.scrollbackDirty === true);
  scrollTo(edge() - 3);
  check('  ... and a look up fetches the newest lines', selects().length === 2 && asked().lines === 2000);
  skip(500);
  land();
  T.writeTerminalFrame(bytes(CAN));
  check('a drop while that fetch runs counts as well', T.scrollbackDirty === true);
  scrollTo(edge());
  scrollTo(edge() - 3);
  advance(T.HYDRATE_MIN_INTERVAL_MS);
  check('  ... and is fetched on the next look', selects().length === 3);
  land();
  scrollTo(0);
  check('the top still fetches everything', selects().length === 4 && asked().lines === undefined);
  land();
  check('  ... with no line left out', edge() === pane);
}
{
  // A reader part of the way up who scrolls down onto the gap.
  attach();
  scrollTo(1000);
  T.writeTerminalFrame(bytes('\x18'));
  output(3);
  advance(20000);
  check('a reader above the gap is left alone', selects().length === 1);
  scrollTo(edge() - ROWS + 1);
  advance(T.HYDRATE_SCROLL_IDLE_MS);
  check('  ... until the gap is in view', selects().length === 2 && asked().lines === 2000);
}
{
  // tmux repainted the whole burst in place: nothing to scroll, so no onScroll.
  attach({ history: 0 });
  burst(5000, 0);
  T.scrollLocal(3);
  check('scrolling down with no history here fetches nothing', selects().length === 1);
  T.scrollLocal(-3);
  check('looking up with no history here fetches it', selects().length === 2 && asked().lines === 2000);
  T.scrollLocal(-3);
  check('  ... once', selects().length === 2);
  land();
  T.scrollLocal(-3);
  check('  ... and then there is something to scroll', selects().length === 2 && edge() === 2000);
  attach({ history: 0 });
  burst(5000, 0);
  T.handleTerminalKey({ type: 'keydown', key: 'PageUp', shiftKey: true });
  check('Shift+PageUp does the same', selects().length === 2);
  attach({ history: 0 });
  T.scrollLocal(-3);
  check('a pane with no output since the replay has none to fetch', selects().length === 1);
  menu('Clear');
  output(0);
  T.scrollLocal(-3);
  check('what the menu cleared stays cleared', selects().length === 1);
  setup({ agentSurface: true });
  output(0);
  T.scrollLocal(-3);
  check('an agent never fetches this way either (CROW-1048)', selects().length === 0);
}
for (const usesAltScreen of [true, false]) {
  // CROW-1048: a capture injected onto a painted TUI stacks its idle chrome.
  const kind = usesAltScreen ? 'alt-buffer agent' : 'inline agent (Cursor, a Manager)';
  setup({ agentSurface: true, usesAltScreen, baseY: 500 });
  output(50);
  scrollTo(100);
  advance(1000);
  scrollTo(0);
  advance(1000);
  check(`${kind} never fetches mid-session`, selects().length === 0);
}
{
  // Kind-scoped flag on a plain shell in a Claude session: still a shell.
  attach({ usesAltScreen: true });
  scrollTo(0);
  check('a plain shell in a Claude session still fetches', selects().length === 2);
}
{
  // #1047: a timer armed on a shell must not capture once it is an agent.
  attach();
  output(300);
  fake.buffer.active.viewportY = edge() - 3;
  T.maybeHydrateScrollback();
  land();
  output(300);
  scrollTo(100);
  const n = selects().length;
  T.activeTerminal = { id: 't1', window: 7, agent_surface: true, uses_alternate_screen: false };
  advance(20000);
  check('a pending timer skips a surface that became an agent', selects().length === n);
}

// ---- At the top with lines missing below (#2099 review) ---------------------

console.log('\n  the top of a buffer with holes fetches everything, also during the cooldown');
{
  attach({ history: 300 }); // came whole, so nothing is marked as cut off
  output(100);
  scrollTo(edge() - 3);
  land();
  scrollTo(edge());
  burst(20000, 3);
  scrollTo(0);
  check('within 5 s of a heal it waits', selects().length === 2);
  advance(T.HYDRATE_MIN_INTERVAL_MS);
  check('  ... then fetches it all by itself', selects().length === 3 && asked().lines === undefined);
  land();
  check('  ... and the buffer holds the pane', edge() === 20400 && T.scrollbackPartial === false);

  // Parked at the top of a shell that keeps printing (#935).
  scrollTo(0);
  for (let i = 0; i < 20; i++) { output(50); advance(T.HYDRATE_MIN_INTERVAL_MS); }
  check('staying there while it prints asks for nothing more', selects().length === 3);
  scrollTo(500);
  scrollTo(0);
  check('coming back to it does', selects().length === 4 && asked().lines === undefined);
}
{
  attach({ history: 300 });
  output(100);
  scrollTo(edge() - 3);
  land();
  scrollTo(edge());
  burst(20000, 3);
  scrollTo(0);
  scrollTo(edge());
  advance(60000);
  check('leaving the top during the wait calls it off', selects().length === 2);
}
{
  attach({ history: 300 });
  echo();
  scrollTo(0);
  advance(60000);
  check('typing alone leaves no holes, so the top asks for nothing', selects().length === 1);
}

// ---- Search, select all ----------------------------------------------------

console.log('\n  search and select all work on the whole history');
{
  let ran = 0;
  attach();
  T.withAllScrollback(() => { ran = edge(); });
  check('the rest is fetched first', ran === 0 && selects().length === 2 && asked().lines === undefined);
  land();
  check('  ... then it runs on every line', ran === 20000);
  T.withAllScrollback(() => { ran = 'again'; });
  check('with everything here it runs at once', ran === 'again' && selects().length === 2);

  echo();
  ran = 0;
  T.withAllScrollback(() => { ran = 'typed'; });
  check('and still does after typing, which scrolls nothing (#2099 review)', ran === 'typed' && selects().length === 2);

  attach({ history: 0 });
  output(5000);
  ran = 0;
  T.withAllScrollback(() => { ran = edge(); });
  check('live output may have lines missing, so it is fetched again first', ran === 0 && asked().lines === undefined);
  T.withAllScrollback(() => { ran += 1; });
  land();
  check('  ... once for two searches', ran === 5001 && selects().length === 2);

  setup();
  T.requestReplay(T.attachReplayLines());
  ran = 0;
  T.withAllScrollback(() => { ran = edge(); });
  check('during the first replay it waits for that one', selects().length === 1);
  land();
  check('  ... then asks for the rest', selects().length === 2 && ran === 0);
  land();
  check('  ... then runs', ran === 20000);

  ran = 0;
  attach();
  T.withAllScrollback(() => { ran += 1; });
  advance(T.REPLAY_WAIT_MAX_MS);
  check('a replay that never comes does not swallow the search', ran === 1 && T.replayWait === null);
  check('  ... and the reader is told that lines are missing', notices.length === 1 && /only the lines already here/.test(notices[0]));
  T.withAllScrollback(() => { ran += 1; });
  check('  ... and the page has not forgotten it: the next one asks again', ran === 1 && selects().length === 3 && asked().lines === undefined);
  advance(T.REPLAY_WAIT_MAX_MS);

  attach();
  scrollTo(0);
  advance(T.REPLAY_WAIT_MAX_MS);
  check('a top fetch that never comes says nothing: nobody asked', notices.length === 0);
  for (let i = 0; i < 50; i++) output(1);
  check('  ... and is asked for again once, not per line', selects().length === 3);

  attach();
  scrollTo(0);
  advance(T.REPLAY_WAIT_MAX_MS);
  fake.buffer.active.baseY = 2000;
  T.writeTerminalFrame(bytes(CLEAR));
  check('a replay that comes after the page gave up does not count as all of it', T.scrollbackPartial === true);

  ran = 0;
  attach();
  T.withAllScrollback(() => { ran += 1; });
  T.resetScrollbackSync();
  check('a tab switch or a dropped socket does', ran === 0 && T.replayWait === null);

  setup({ agentSurface: true, usesAltScreen: true });
  T.requestReplay(T.attachReplayLines()); // crowd never answers this for the alt buffer
  T.withAllScrollback(() => { ran += 1; });
  check('an agent searches what it has, at once', ran === 1);
}
{
  const key = (o) => ({ type: 'keydown', metaKey: false, ctrlKey: false, altKey: false, shiftKey: false,
    prevented: 0, preventDefault() { this.prevented++; }, stopPropagation() {}, ...o });
  Object.defineProperty(window.navigator, 'platform', { value: 'MacIntel', configurable: true });
  attach();
  let e = key({ key: 'a', metaKey: true });
  check('⌘A fetches the rest first', T.handleTerminalKey(e) === false && e.prevented === 1 && selects().length === 2);
  land();
  check('  ... then selects all of it', fake.selectedAll === 1);
  e = key({ key: 'a', metaKey: true });
  check('with everything here ⌘A is xterm’s own', T.handleTerminalKey(e) === true && e.prevented === 0);
  attach();
  e = key({ key: 'a', ctrlKey: true });
  check('Ctrl+A still goes to the shell', T.handleTerminalKey(e) === true && selects().length === 1);
}

// ---- What may have lines missing (#2099 review) -----------------------------

console.log('\n  only output that leaves the cursor’s row can have lines missing');
{
  // Messages recorded from tmux, for bash and zsh.
  const after = (...frames) => {
    attach({ history: 300 });
    frames.forEach((f) => T.writeTerminalFrame(bytes(f)));
    return T.scrollbackDirty;
  };
  const typing = {
    'a character': ['a'],
    'several': ['\bab', 'cde'],
    'UTF-8, cut anywhere': ['\xc3', '\xa9'],
    'backspace in bash': ['\x1b[?2026h\b\x1b[K\x1b[?2026l'],
    'backspace in zsh': ['\b \b'],
    'an insert in the middle': ['Zg\b'],
    'Ctrl-U in zsh': ['\x1b[3G        \x1b[3G'],
    'a coloured word': ['\x1b[32mls\x1b(B\x1b[m'],
    'the bell': ['\x07'],
  };
  for (const [name, frames] of Object.entries(typing)) check(`not ${name}`, after(...frames) === false);
  const moved = {
    'Enter': ['\r\n', '$ '],
    'Ctrl-L at a two-line prompt': ['\x1b[?2026h\r\x1b[J\x1b[H\x1b[K~/proj\r\n$ \x1b[?2026l'],
    'a scroll': ['\x1b[13S'],
    'a move to another row': ['\x1b[7dx'],
    '  ... by both coordinates, whichever row that is': ['\x1b[7;1Hx'],
    'an erase below': ['\x1b[J'],
    'a sequence cut off by the end of a message': ['\x1b[1', '3S'],
    'a sequence nobody listed': ['\x1bM'],
  };
  for (const [name, frames] of Object.entries(moved)) check(`${name}`, after(...frames) === true);

  // Ctrl-L, 20,000 lines, Ctrl-L: the screen and the cursor are where they were.
  attach({ history: 300 });
  burst(20000, 3);
  T.writeTerminalFrame(bytes(moved['Ctrl-L at a two-line prompt'][0]));
  let ran = 0;
  T.withAllScrollback(() => { ran = edge(); });
  check('the same prompt on a clean screen does not hide a burst before it', ran === 0 && asked().lines === undefined);
  land();
  check('  ... and Select all gets every line', ran === 20300);
}

// ---- Clear (#2099 review) --------------------------------------------------

console.log('\n  what the user cleared does not come back by itself');
function menu(label) {
  T.showTerminalMenu({ preventDefault() {}, clientX: 0, clientY: 0 });
  [...window.document.querySelectorAll('.ctx-item')].find((i) => i.textContent === label).click();
}
{
  attach({ history: 300 });
  menu('Clear');
  echo();
  menu('Select all');
  check('Select all after Clear and a character takes what is on screen', fake.selectedAll === 1 && selects().length === 1);
  output(60);
  menu('Select all');
  check('  ... and after a command that scrolled', fake.selectedAll === 2 && selects().length === 1);
  check('  ... and says that lines may be missing, which it did not before any scrolled',
    notices.length === 1 && /may be missing/.test(notices[0]));
  const e = { type: 'keydown', key: 'a', metaKey: true, preventDefault() {}, stopPropagation() {} };
  check('  ... and so does ⌘A', T.handleTerminalKey(e) === false && fake.selectedAll === 3
    && selects().length === 1 && notices.length === 2);

  attach(); // older lines left out
  menu('Clear');
  echo();
  menu('Select all');
  check('the same when older lines were never fetched', fake.selectedAll === 1 && selects().length === 1);

  output(300);
  advance(60000);
  check('nothing is fetched at the live edge either', selects().length === 1);
  scrollTo(0);
  check('looking up at output with holes repairs the newest lines', selects().length === 2 && asked().lines === 2000);
  land();
  menu('Select all');
  check('  ... and from then on the buffer is the pane’s again', selects().length === 3 && asked().lines === undefined);
}

// ---- ⌘F --------------------------------------------------------------------

console.log('\n  a search runs on every line, and downloads only when some may be missing');
async function findKey(hit) {
  const at = [];
  T.searchAddon = { findNext() { at.push(edge()); return hit(edge()); } };
  T.textPrompt = () => Promise.resolve('needle');
  T.handleTerminalKey({ type: 'keydown', key: 'f', metaKey: true, ctrlKey: false, altKey: false, shiftKey: false,
    preventDefault() {}, stopPropagation() {} });
  await new Promise((r) => setImmediate(r));
  return at;
}
async function findTests() {
  attach();
  let at = await findKey(() => true);
  check('older lines left out: they are fetched first', at.length === 0 && asked().lines === undefined);
  land();
  check('  ... then searched', at.length === 1 && at[0] === 20000);

  at = await findKey(() => true);
  check('with every line here it costs nothing', at.length === 1 && selects().length === 2);
  burst(500, 3);
  at = await findKey(() => true);
  check('all here but for holes: a match may not be the next one, so they are filled first',
    at.length === 0 && selects().length === 3 && asked().lines === undefined);
  land();
  check('  ... then it searches once', at.length === 1 && at[0] === 20500);

  menu('Clear');
  output(60);
  at = await findKey(() => false);
  check('after Clear it searches what is here, and says that lines may be missing',
    at.length === 1 && selects().length === 3 && notices.length === 1);
}

findTests().then(() => {
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
});
