'use strict';
// Crow web UI — the SDK view's and Chat's message boxes on an iPad or iPhone
// (crow#1751). Typing in either box moved the page:
//
//   1. With the on-screen keyboard up, Safari scrolled the whole page to keep
//      the caret in view, because `body` (100dvh) doesn't shrink for the
//      keyboard and the box sat under it. Each change of the box's height
//      scrolled it again, so the page bobbed while typing.
//   2. Sizing the box collapsed it to `auto` on every keystroke. That made the
//      log above it taller for a moment, Safari clamped the log's scrollTop,
//      and the box growing back left the log scrolled up. Past 80px that read
//      as the reader scrolling away: the log stopped following and showed
//      "↓ Latest". Safari has no CSS scroll anchoring to cover for it.
//   3. Enter made a newline on any touch screen, an iPad with a Magic Keyboard
//      included, so drafts grew several lines tall and set off 2.
//
// This file holds the fix for both boxes, so the two can't drift:
//
//   - composerFitHeight: the box's height, measured on a hidden copy, so the
//     box itself never collapses; it's written only when it changes.
//   - composerPinLog: a log that was at its bottom stays there when anything
//     below it (the box, the suggestion chip, the attachment tray, the queue,
//     a request bar, the keyboard) changes its height.
//   - composerViewport*: while a box in either view has focus and something
//     covers the bottom of the page, the view ends where the visible area
//     ends and the window stays at scrollTo(0, 0). The keyboard test, the pin
//     and the threshold are the terminal's own (CrowViewportAddon, CROW-988,
//     CROW-1263), shared from its namespace.
//     The board pane (New, the Inbox, the boards' own fields) ends there too.
//     It scrolls, so the field being typed in is also brought into view.
//   - composerCrowded: on a phone the session's header and Artifacts strip can
//     fill what the keyboard leaves, with the box pushed under it. They hide
//     while a box, or the terminal, is being typed in and has too little room.
//   - composerEnterSends: the one Enter rule.

const COMPOSER_BOX_MAX_HEIGHT = 160;

// ---------------------------------------------------------------------------
// The box's height, without collapsing the box
// ---------------------------------------------------------------------------

// What decides how the text wraps and how tall it is.
const COMPOSER_MIRROR_STYLES = [
  'boxSizing', 'fontFamily', 'fontSize', 'fontWeight', 'fontStyle', 'fontVariant',
  'fontStretch', 'letterSpacing', 'wordSpacing', 'lineHeight', 'textTransform',
  'textIndent', 'tabSize', 'whiteSpace', 'wordBreak', 'overflowWrap',
  'paddingTop', 'paddingRight', 'paddingBottom', 'paddingLeft',
  'borderTopWidth', 'borderRightWidth', 'borderBottomWidth', 'borderLeftWidth',
  'borderTopStyle', 'borderRightStyle', 'borderBottomStyle', 'borderLeftStyle',
];

let composerMirror = null;

function composerMirrorBox() {
  if (composerMirror && composerMirror.isConnected) return composerMirror;
  const m = document.createElement('textarea');
  m.id = 'composer-measure';
  m.rows = 1;
  m.readOnly = true;
  m.tabIndex = -1;
  m.setAttribute('aria-hidden', 'true');
  m.setAttribute('autocomplete', 'off');
  // Out of sight, out of the layout of anything else, and height 0 so its
  // scrollHeight is the text's own height.
  m.style.cssText = 'position:fixed;top:0;left:-10000px;visibility:hidden;pointer-events:none;'
    + 'height:0;min-height:0;max-height:none;overflow:hidden;resize:none;z-index:-1;';
  document.body.appendChild(m);
  composerMirror = m;
  return m;
}

// The height `input` needs for `text` (its value by default), up to `max`.
// Null when the box has no layout box to copy (hidden, or a test's jsdom).
function composerMeasureHeight(input, text, max) {
  const rect = input.getBoundingClientRect ? input.getBoundingClientRect() : null;
  const width = rect ? rect.width : 0;
  if (!(width > 0) || typeof getComputedStyle !== 'function') return null;
  const m = composerMirrorBox();
  const cs = getComputedStyle(input);
  for (const prop of COMPOSER_MIRROR_STYLES) m.style[prop] = cs[prop];
  m.style.width = width + 'px';
  m.value = text == null ? input.value : text;
  const height = Math.min(m.scrollHeight, max == null ? COMPOSER_BOX_MAX_HEIGHT : max);
  m.value = '';
  return height;
}

// Sizes the box to its text. `text` measures something else in its place
// (the suggestion shown as a placeholder, agent-suggestion.js).
function composerFitHeight(input, text, max) {
  if (!input) return;
  let height = composerMeasureHeight(input, text, max);
  if (height == null) {
    // Nothing on screen to move: the old way. Hidden boxes, and jsdom.
    if (text != null) {
      const value = input.value;
      input.value = text;
      height = Math.min(input.scrollHeight, max == null ? COMPOSER_BOX_MAX_HEIGHT : max);
      input.value = value;
    } else {
      input.style.height = 'auto';
      height = Math.min(input.scrollHeight, max == null ? COMPOSER_BOX_MAX_HEIGHT : max);
    }
  }
  if (text != null && !(height > 0)) return;
  const next = height + 'px';
  // Only a real change: every write is a layout change Safari may scroll for.
  if (input.style.height !== next) input.style.height = next;
}

// ---------------------------------------------------------------------------
// A log at its bottom stays there
// ---------------------------------------------------------------------------

// `isPinned()` says whether the reader was at the bottom before the change:
// the SDK view's `agentView.stuck`, Chat's last scroll. Returns
// `{ resizing() }`: true between a change of the log's height and the
// observer's re-pin, when a scroll event is the browser clamping scrollTop,
// not the reader. The log's scroll handler leaves its pin alone then.
function composerPinLog(log, isPinned) {
  if (!log) return null;
  if (log.__composerPin) return log.__composerPin;
  const pin = { height: log.clientHeight, resizing: () => false };
  log.__composerPin = pin;
  if (typeof ResizeObserver !== 'function') return pin;
  pin.resizing = () => log.clientHeight !== pin.height;
  const observer = new ResizeObserver(() => {
    const height = log.clientHeight;
    if (height === pin.height) return;
    pin.height = height;
    if (!height) return; // hidden: nothing to scroll until it shows again
    let pinned = false;
    try { pinned = !!isPinned(); } catch (_) { pinned = false; }
    if (pinned) log.scrollTop = log.scrollHeight;
  });
  observer.observe(log);
  pin.observer = observer;
  return pin;
}

// ---------------------------------------------------------------------------
// The views end where the visible area ends
// ---------------------------------------------------------------------------

const COMPOSER_BOARD_ID = 'board';
const COMPOSER_VIEW_IDS = ['agent-view', 'chat-view', COMPOSER_BOARD_ID];
const COMPOSER_VIEW_MIN_HEIGHT = 120;
// Room for a request bar, the box with its buttons, and a line of the log.
const COMPOSER_CROWDED_BELOW = 290;

const composerViewport = {
  vv: null,
  pending: false,
  // view element → the inline max-height found there, put back on release.
  applied: new Map(),
  // The board's field last brought into view, so a reader who then scrolls
  // away from it isn't pulled back.
  revealed: null,
  // The page's height with no keyboard, at this width (composerPageHeight).
  // `short`: a field has focus and the page itself has shrunk by a keyboard.
  tall: { width: 0, height: 0, short: false },
};

function composerViewportNs() {
  const ns = typeof window !== 'undefined' ? window.CrowViewportAddon : null;
  return ns && typeof ns.viewportGeometry === 'function' && typeof ns.pinViewport === 'function' ? ns : null;
}

// The terminal, when it is what is being typed in. Its own addon sizes it.
function composerViewportFocusedTerminal() {
  const ae = document.activeElement;
  const wrap = document.getElementById('terminal-wrap');
  return ae && ae.tagName === 'TEXTAREA' && wrap && wrap.contains(ae) ? wrap : null;
}

// The tallest the page has been at this width. Chrome on Android shrinks the
// page itself for its keyboard (CROW-988), which nothing else tells us.
//
// Turned with that keyboard up, the page is short from the start at its new
// width, and its full height there isn't known. So a keyboard still counts as
// up until the page grows by a keyboard's height; growing by less is a bar.
function composerPageHeight() {
  const { clientWidth: width, clientHeight: height } = document.documentElement;
  const min = composerKeyboardMin();
  const tall = composerViewport.tall;
  const ae = document.activeElement;
  const typing = !!ae && (ae.tagName === 'TEXTAREA' || ae.tagName === 'INPUT' || ae.isContentEditable);
  if (tall.width !== width) {
    tall.height = tall.short && typing ? height + 2 * min - 1 : height;
    tall.width = width;
  } else {
    tall.height = Math.max(tall.height, height);
  }
  tall.short = typing && tall.height - height >= min;
  return tall.height;
}

// Hides what is above `view` in the pane (agent-view.css) when the keyboard
// leaves it too little room, and brings it back otherwise. Measured with it
// shown, so the answer doesn't flip with the class.
function composerCrowded(view, g) {
  const app = document.getElementById('app');
  if (!app) return;
  const was = app.classList.contains('composer-crowded');
  app.classList.remove('composer-crowded');
  const crowded = !!view && !!g && view.id !== COMPOSER_BOARD_ID
    && composerPageHeight() - composerViewport.vv.height >= composerKeyboardMin()
    && g.visibleBottom - view.getBoundingClientRect().top < COMPOSER_CROWDED_BELOW;
  app.classList.toggle('composer-crowded', crowded);
  // The terminal's addon may have measured this frame already.
  if (crowded !== was && view && view.id === 'terminal-wrap' && typeof composerViewport.vv.dispatchEvent === 'function') {
    composerViewport.vv.dispatchEvent(new Event('resize'));
  }
}

function composerKeyboardMin() {
  const ns = composerViewportNs();
  return ns && typeof ns.KEYBOARD_MIN_OCCLUSION === 'number' ? ns.KEYBOARD_MIN_OCCLUSION : 120;
}

// The view (SDK, Chat or board) holding the focused field, or null.
function composerViewportFocusedView() {
  const ae = document.activeElement;
  if (!ae || ae === document.body) return null;
  if (!(ae.tagName === 'TEXTAREA' || ae.tagName === 'INPUT' || ae.isContentEditable)) return null;
  for (const id of COMPOSER_VIEW_IDS) {
    const view = document.getElementById(id);
    if (view && view.contains(ae)) return view;
  }
  return null;
}

function composerViewportRelease(view) {
  if (!composerViewport.applied.has(view)) return;
  view.style.maxHeight = composerViewport.applied.get(view);
  composerViewport.applied.delete(view);
  composerViewport.revealed = null;
  view.classList.remove('composer-keyboard');
}

// Scrolls the board just enough to show the field being typed in: New's whole
// box, with Start, when that fits above the keyboard, else the field alone.
function composerViewportReveal(board, field) {
  // A menu fixed to the window (New's model switcher) doesn't scroll with it.
  for (let n = field; n && n !== board; n = n.parentElement) {
    if (getComputedStyle(n).position === 'fixed') return;
  }
  const gap = 8;
  const pane = board.getBoundingClientRect();
  const box = field.closest('.qs-box');
  let r = (box || field).getBoundingClientRect();
  if (box && r.height > pane.height - 2 * gap) r = field.getBoundingClientRect();
  let by = Math.max(0, r.bottom - (pane.bottom - gap));
  if (r.top - by < pane.top + gap) by = r.top - (pane.top + gap);
  if (by) board.scrollTop += by;
}

function composerViewportApply() {
  const ns = composerViewportNs();
  const vv = composerViewport.vv;
  const view = ns && vv ? composerViewportFocusedView() : null;
  for (const el of Array.from(composerViewport.applied.keys())) {
    if (el !== view) composerViewportRelease(el);
  }
  if (!view) {
    const terminal = ns && vv && !(vv.scale > 1.01) ? composerViewportFocusedTerminal() : null;
    composerCrowded(terminal, terminal && ns.viewportGeometry(ns.pinViewport()));
    return;
  }
  const pinned = ns.pinViewport();
  const g = ns.viewportGeometry(pinned);
  // Pinch-zoomed: the visible area is a magnified part of the page, not what
  // a keyboard left. Leave the layout alone.
  const zoomed = typeof vv.scale === 'number' && vv.scale > 1.01;
  // A box has focus, so anything covering the page's bottom (the keyboard,
  // its bars, the hardware keyboard's shortcut bar) is in the way of what is
  // being typed. Hidden view: nothing to size.
  if (!g || zoomed || g.keyboardHeight < 1 || view.clientHeight < 1) {
    composerViewportRelease(view);
    composerCrowded(zoomed || view.clientHeight < 1 ? null : view, g);
    return;
  }
  composerCrowded(view, g);
  const available = Math.round(g.visibleBottom - view.getBoundingClientRect().top);
  const next = Math.max(available, COMPOSER_VIEW_MIN_HEIGHT) + 'px';
  if (!composerViewport.applied.has(view)) composerViewport.applied.set(view, view.style.maxHeight);
  view.classList.add('composer-keyboard');
  const resized = view.style.maxHeight !== next;
  if (resized) view.style.maxHeight = next;
  const field = document.activeElement;
  if (view.id === COMPOSER_BOARD_ID && (resized || composerViewport.revealed !== field)) {
    composerViewport.revealed = field;
    composerViewportReveal(view, field);
  }
}

// One apply per frame: the keyboard and its bars animate in as a burst of
// viewport events.
function composerViewportSchedule() {
  if (composerViewport.pending) return;
  composerViewport.pending = true;
  const raf = typeof requestAnimationFrame === 'function' ? requestAnimationFrame : (fn) => setTimeout(fn, 16);
  raf(() => {
    composerViewport.pending = false;
    composerViewportApply();
  });
}

// Subscribes once, on a touch screen with `visualViewport` only: the desktop
// app's WKWebView has `visualViewport` too and no keyboard (CROW-1045).
function composerViewportInit() {
  if (composerViewport.vv) return true;
  if (typeof window === 'undefined' || typeof document === 'undefined') return false;
  const vv = window.visualViewport;
  const ns = composerViewportNs();
  if (!vv || !ns || typeof ns.keyboardCapable !== 'function' || !ns.keyboardCapable()) return false;
  composerViewport.vv = vv;
  composerPageHeight();
  const onChange = () => {
    composerPageHeight();
    // Pin now, not next frame: a chased offsetTop left for a frame is the jump.
    if (composerViewportFocusedView()) ns.pinViewport();
    composerViewportSchedule();
  };
  vv.addEventListener('resize', onChange);
  vv.addEventListener('scroll', onChange);
  document.addEventListener('focusin', onChange);
  document.addEventListener('focusout', () => composerViewportSchedule());
  return true;
}

// ---------------------------------------------------------------------------
// Enter
// ---------------------------------------------------------------------------

function composerCoarsePointer() {
  try { return !!(window.matchMedia && window.matchMedia('(pointer: coarse)').matches); } catch (_) { return false; }
}

// An iPad or iPhone typing on a hardware keyboard. A page can't ask, so read
// it off the screen: a box has focus (a key just came from it) and the
// visible area hasn't shrunk by a keyboard's height. Apple only: Chrome on
// Android resizes the layout with the keyboard (CROW-988), so there the
// visible area never looks shrunk.
function composerHardwareKeyboard() {
  const ns = composerViewportNs();
  if (!ns || typeof window === 'undefined' || !window.visualViewport) return false;
  if (typeof ns.isAppleTouchDevice !== 'function' || !ns.isAppleTouchDevice()) return false;
  const g = ns.viewportGeometry(false);
  return !!g && g.keyboardHeight < composerKeyboardMin();
}

// Does this keydown send the message? Enter sends and Shift+Enter is a
// newline, except with an on-screen keyboard, which has no Shift habit:
// there Enter is a newline and the button sends. An iPad with a hardware
// keyboard is a pointer:coarse device that sends. Callers add their own
// modifiers (⌘/Ctrl+Enter queues in the SDK view, agent-composer.js).
function composerEnterSends(e) {
  if (!e || e.key !== 'Enter' || e.shiftKey || e.isComposing) return false;
  return !composerCoarsePointer() || composerHardwareKeyboard();
}

composerViewportInit();
