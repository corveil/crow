'use strict';
// Crow web UI — the open session's composer keeps the keyboard (crow#1733).
//
// Dictation tools such as Wispr Flow paste into the focused text field. When
// they find none, they ask where to paste instead (#750). A session view put
// the caret in its composer only when it opened, so one click on the log, the
// status line, the Artifacts strip or the header moved focus to the page, and
// the speech had nowhere to land. The terminal never had this problem: xterm.js
// focuses its own textarea on any click in it.
//
// So the SDK view's composer (agent-view.js) and the Chat view's (chat.js)
// take focus back after a mouse or trackpad click anywhere in the open session
// (#detail, and the image viewer over it), with their caret where it was and
// without scrolling. Focus stays where the click put it when:
//   - the click landed in a text field, select or contenteditable element;
//   - it opened a menu, dialog, popover, the image viewer or the session
//     switcher, or a handler moved focus somewhere on purpose;
//   - it ended with text selected, so selecting and copying a reply work;
//   - it landed in an open question's panel, where bare digits pick options;
//   - it came from a key (a click with `detail` 0): a key that activates a
//     button keeps focus on it, so keyboard navigation keeps its place;
//   - the pointer is coarse or a finger, so a tap never raises a phone's
//     keyboard; or the view is a subagent's thread, which has no composer.
//
// The composer only borrows focus for the keys that read the log. A click on
// the log used to leave focus on the page, where ↑/↓, PageUp/PageDown,
// Home/End and Space scrolled it. Until the reader types, pastes or clicks in
// the box, those keys still scroll the session's log, so they neither move the
// caret nor recall an old message (Chat's ↑ in an empty box).
//
// Two safety nets catch what a click didn't. While focus sits on something in
// the session that isn't editable, ⌘V or Ctrl+V pastes into the composer at
// its caret (files still attach), and a printable key with no modifier types
// there. Space doesn't: it scrolls the page or presses the focused control. A
// bare digit while a question is open still picks an option.
//
// agent-view.js and chat.js ask `composerFocusOverlayOpen` before they focus
// their composer when a session opens, so both rules agree on what is open.
//
// The check runs one tick after the click, from a capture listener: several
// header controls stop their click from bubbling, and what a click opened or
// focused is only known once its handlers have run.

// The pointer that pressed last: 'mouse', 'pen' or 'touch'.
let composerFocusPointer = 'mouse';
// The composer a click gave focus back to, until the reader types, pastes or
// clicks in it, or focus leaves it: the log's scroll keys still scroll the log.
let composerFocusLent = null;
const COMPOSER_FOCUS_SCROLL_KEYS = ['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End'];
// Keys held for a chord or a capital: they don't end the loan.
const COMPOSER_FOCUS_MODIFIERS = ['Shift', 'Control', 'Alt', 'Meta', 'CapsLock', 'Fn'];

const COMPOSER_FOCUS_OVERLAYS = [
  '.text-prompt-backdrop', '.modal-dialog-backdrop', '.settings-backdrop', '.settings-overlay', '.ctx-menu',
].join(', ');
// Parts of the page that keep the focus a click gives them.
const COMPOSER_FOCUS_KEEPS = [
  'input', 'textarea', 'select', '[contenteditable]:not([contenteditable="false"])', 'video', 'audio',
  '#agent-question', '[role="menu"]', '[role="listbox"]', '[role="dialog"]', '[aria-modal="true"]',
  '[aria-haspopup]:not([aria-haspopup="false"])',
].join(', ');

// The open session's composer, or null: the SDK view's (none in a subagent's
// thread) or Chat's, while it is on screen and takes input.
function sessionComposer() {
  const app = document.getElementById('app');
  if (!app || !selectedId || selectedBoard) return null;
  let input = null;
  let kind = null;
  if (app.classList.contains('agent-active')) {
    if (typeof agentThreadShown === 'function' && agentThreadShown()) return null;
    input = document.getElementById('agent-input');
    kind = 'agent';
  } else if (app.classList.contains('chat-active')) {
    input = document.getElementById('chat-input');
    kind = 'chat';
  }
  if (!input || !input.isConnected || input.disabled || input.readOnly) return null;
  return { input, kind };
}

function composerFocusCoarse() {
  try { return !!(window.matchMedia && window.matchMedia('(pointer: coarse)').matches); } catch (_) { return false; }
}

function composerFocusEditable(node) {
  if (!node || node.nodeType !== 1) return false;
  if (node.tagName === 'INPUT' || node.tagName === 'TEXTAREA' || node.tagName === 'SELECT') return true;
  if (node.isContentEditable) return true;
  const ce = node.closest && node.closest('[contenteditable]');
  return !!ce && ce.getAttribute('contenteditable') !== 'false';
}

function composerFocusShown(node) {
  return !!node && !node.hidden && !(node.closest && node.closest('[hidden]'));
}

// A modal, Settings, a context menu, the session switcher, the image viewer,
// or a menu or dialog drawn in the page is open. The composers' open-time
// focus asks this too (agent-view.js agentMaybeFocus, chat.js
// maybeFocusChatInput).
function composerFocusOverlayOpen() {
  if (document.querySelector(COMPOSER_FOCUS_OVERLAYS)) return true;
  if (window.settingsIsOpen && window.settingsIsOpen()) return true;
  const sw = document.getElementById('session-switcher');
  if (sw && sw.isConnected && !sw.hidden) return true;
  const box = document.getElementById('lightbox');
  if (box && box.isConnected && !box.hidden) return true;
  for (const n of document.querySelectorAll('[role="menu"], [role="dialog"], [role="alertdialog"], [aria-modal="true"]')) {
    if (composerFocusShown(n)) return true;
  }
  return false;
}

// The click ended with text selected outside a text field: the reader is
// selecting, to copy.
function composerFocusSelecting() {
  const sel = window.getSelection ? window.getSelection() : null;
  if (!sel || sel.isCollapsed || !sel.rangeCount) return false;
  if (composerFocusEditable(document.activeElement)) return false;
  return String(sel).trim() !== '';
}

// Part of the open session: the header, the strips, the view, and the image
// viewer over them.
function composerFocusInSession(node) {
  if (!node || !node.closest) return false;
  return !!node.closest('#detail, #lightbox');
}

// Focus the composer with its caret where it was, without scrolling.
function composerFocusInput(input) {
  if (document.activeElement === input) return;
  const start = input.selectionStart;
  const end = input.selectionEnd;
  const dir = input.selectionDirection;
  try { input.focus({ preventScroll: true }); } catch (_) { input.focus(); }
  try {
    if (input.selectionStart !== start || input.selectionEnd !== end) input.setSelectionRange(start, end, dir || 'none');
  } catch (_) { /* ignore */ }
}

// ---------------------------------------------------------------------------
// A click anywhere in the session
// ---------------------------------------------------------------------------

function composerFocusOnPointerDown(e) {
  composerFocusPointer = e.pointerType || 'mouse';
  // A press in the box makes the box the reader's again.
  if (composerFocusLent && e.target === composerFocusLent) composerFocusLent = null;
}

function composerFocusOnClick(e) {
  // A key's click (Enter or Space on a button) and a script's have no count.
  if (!e.detail) return;
  if (composerFocusPointer === 'touch' || composerFocusPointer === 'pen') return;
  if (e.pointerType === 'touch' || e.pointerType === 'pen') return;
  if (composerFocusCoarse()) return;
  const target = e.target;
  if (!target || target.nodeType !== 1 || !composerFocusInSession(target)) return;
  if (target.closest(COMPOSER_FOCUS_KEEPS)) return;
  if (!sessionComposer()) return;
  setTimeout(() => composerFocusAfterClick(target), 0);
}

// After the click's handlers ran: back to the composer, unless the click
// opened something, focused something on purpose, or selected text.
function composerFocusAfterClick(target) {
  const c = sessionComposer();
  if (!c) return;
  const ae = document.activeElement;
  if (ae === c.input) return;
  // Focus is on the page, or on the control the click pressed. Anywhere else,
  // a handler put it there.
  if (ae && ae !== document.body && ae !== document.documentElement && !ae.contains(target)) return;
  if (composerFocusOverlayOpen()) return;
  // A toggle the click opened: the composer's options, Details, Tasks.
  const toggle = target.isConnected && target.closest('[aria-expanded]');
  if (toggle && toggle !== c.input && toggle.getAttribute('aria-expanded') === 'true') return;
  if (composerFocusSelecting()) return;
  // A click outside the composer still closes its `/` menu, as it did when
  // the click took focus away (agent-slash.js closes only on a lasting blur).
  const box = c.input.closest('#agent-composer, #chat-composer');
  if (!(box && box.contains(target))) composerFocusCloseMenu(c);
  composerFocusInput(c.input);
  composerFocusLent = document.activeElement === c.input ? c.input : null;
}

function composerFocusCloseMenu(c) {
  if (c.kind === 'agent' && typeof agentSlashClose === 'function') agentSlashClose();
  else if (c.kind === 'chat' && typeof closeChatMenu === 'function') closeChatMenu();
}

// ---------------------------------------------------------------------------
// The log's scroll keys, while a click lent the composer focus
// ---------------------------------------------------------------------------

function composerFocusScrollKey(e) {
  if (e.ctrlKey || e.metaKey || e.altKey) return false;
  // Space pages down, Shift+Space up, as on the page.
  if (e.key === ' ') return true;
  return !e.shiftKey && COMPOSER_FOCUS_SCROLL_KEYS.includes(e.key);
}

// Ahead of the composer's own keys (capture, on the document): a scroll key
// scrolls the log; any other key ends the loan and goes to the box as usual.
function composerFocusOnLentKeyDown(e) {
  const input = composerFocusLent;
  if (!input) return;
  if (e.target !== input || document.activeElement !== input || e.isComposing || e.keyCode === 229) {
    composerFocusLent = null;
    return;
  }
  if (!composerFocusScrollKey(e)) {
    if (!COMPOSER_FOCUS_MODIFIERS.includes(e.key)) composerFocusLent = null;
    return;
  }
  const c = sessionComposer();
  const log = c && c.input === input ? document.getElementById(c.kind === 'agent' ? 'agent-log' : 'chat-log') : null;
  if (!log) { composerFocusLent = null; return; }
  e.preventDefault();
  e.stopPropagation();
  composerFocusScrollLog(log, e);
}

// Scroll the log the way the browser does for a focused scroller: a line for
// an arrow, a page less a line for PageUp/PageDown and Space, the ends for
// Home and End.
function composerFocusScrollLog(log, e) {
  const line = 40;
  const page = Math.max(line, log.clientHeight - line);
  const max = Math.max(0, log.scrollHeight - log.clientHeight);
  let top = log.scrollTop;
  if (e.key === 'ArrowUp') top -= line;
  else if (e.key === 'ArrowDown') top += line;
  else if (e.key === 'PageUp' || (e.key === ' ' && e.shiftKey)) top -= page;
  else if (e.key === 'PageDown' || e.key === ' ') top += page;
  else if (e.key === 'Home') top = 0;
  else if (e.key === 'End') top = max;
  log.scrollTop = Math.min(max, Math.max(0, top));
}

// Focus left the box, or something went into it (dictation, a paste, a pick):
// the loan is over.
function composerFocusEndLoan(e) {
  if (composerFocusLent && e.target === composerFocusLent) composerFocusLent = null;
}

// ---------------------------------------------------------------------------
// Safety nets: paste and typing while focus is off the composer
// ---------------------------------------------------------------------------

// The composer, when focus sits on something in the session that isn't
// editable (or on the page itself) and nothing is open over the session.
function composerFocusStrayTarget() {
  const c = sessionComposer();
  if (!c || composerFocusCoarse()) return null;
  const ae = document.activeElement;
  if (ae === c.input) return null;
  if (ae && ae !== document.body && ae !== document.documentElement) {
    if (composerFocusEditable(ae) || !composerFocusInSession(ae)) return null;
    if (ae.closest('[role="menu"], [role="listbox"], [role="dialog"], [aria-modal="true"]')) return null;
  }
  if (composerFocusOverlayOpen()) return null;
  return c;
}

function composerFocusPasteChord(e) {
  return (e.metaKey || e.ctrlKey) && !e.altKey && (e.key === 'v' || e.key === 'V');
}

// A printable key with no modifier, or ⌘V/Ctrl+V: focus the composer before
// the key lands, so the browser types or pastes it there. Nothing is
// prevented: the key does what it would have done in the composer.
function composerFocusOnKeyDown(e) {
  if (e.defaultPrevented || e.isComposing || e.keyCode === 229) return;
  const paste = composerFocusPasteChord(e);
  if (!paste) {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    if (typeof e.key !== 'string' || [...e.key].length !== 1) return;
  }
  // Space scrolls the page or presses the focused button or fold, and no
  // message starts with one.
  if (e.key === ' ') return;
  const c = composerFocusStrayTarget();
  if (!c) return;
  // A bare digit picks an option of the open question (agent-requests.js).
  if (!paste && /^[1-9]$/.test(e.key) && c.kind === 'agent') {
    const panel = document.getElementById('agent-question');
    if (panel && !panel.hidden) return;
  }
  composerFocusInput(c.input);
}

// A paste that reached the page and not a text field (Edit → Paste with focus
// off the composer): the composer takes it as if it had been pasted there.
function composerFocusOnPaste(e) {
  if (e.defaultPrevented) return;
  if (composerFocusEditable(e.target)) return;
  const c = composerFocusStrayTarget();
  const data = e.clipboardData;
  if (!c || !data) return;
  const types = [...(data.types || [])];
  const text = typeof data.getData === 'function' ? data.getData('text/plain') || '' : '';
  if (c.kind === 'agent' && typeof agentComposerClipboardFiles === 'function' && typeof agentComposerAddFiles === 'function') {
    // The composer's own rule: files attach, whatever else came with them.
    const files = agentComposerClipboardFiles(data);
    if (files.length) {
      e.preventDefault();
      composerFocusInput(c.input);
      agentComposerAddFiles(files);
      return;
    }
  } else if (c.kind === 'chat' && typeof attachChatFiles === 'function') {
    // Chat's: a screenshot (files, no text) attaches; a text paste stays text.
    const files = [...(data.files || [])];
    if (files.length && !types.includes('text/plain')) {
      e.preventDefault();
      composerFocusInput(c.input);
      attachChatFiles(files);
      return;
    }
  }
  if (!text) return;
  e.preventDefault();
  composerInsertText(c.input, text);
}

// Insert `text` at the composer's caret. `insertText` keeps the browser's
// undo; where it isn't there, splice the value and say so with an input event.
function composerInsertText(input, text) {
  composerFocusInput(input);
  let done = false;
  try {
    done = document.activeElement === input && typeof document.execCommand === 'function'
      && document.execCommand('insertText', false, text);
  } catch (_) { done = false; }
  if (done) return;
  const start = typeof input.selectionStart === 'number' ? input.selectionStart : input.value.length;
  const end = typeof input.selectionEnd === 'number' ? input.selectionEnd : start;
  input.setRangeText(text, start, end, 'end');
  input.dispatchEvent(new Event('input', { bubbles: true }));
}

// ---------------------------------------------------------------------------
// The message boxes don't look like form fields (crow#1749)
// ---------------------------------------------------------------------------

// On an iPad, Chrome draws its Autofill strip (key, card, pin) over a focused
// text field it takes for a form field. No web API hides it for sure: Chrome
// ignores `autocomplete="off"` or honors it only in part. So, as #1263 did
// for the terminal's helper textarea, both composers are stamped to look less
// like one, and neither sits in a <form> (agent-view.js, chat.js). Best
// effort: the iPadOS keyboard bar is system chrome and stays.
//
// Not `autocomplete="new-password"`, `one-time-code` or `cc-*`: those swap in
// a different strip. Not `inputmode="none"`: that hides the keyboard.
//
// Spellcheck, autocorrect and autocapitalize go off only on a touch screen
// (an iPad reports touch points with a keyboard or trackpad attached too).
// They cost prose, and a Mac or the desktop app, which never shows the strip,
// keeps them.
const COMPOSER_MESSAGE_BOX_ATTRS = {
  autocomplete: 'off',
  'data-lpignore': 'true',
  'data-1p-ignore': '',
};
const COMPOSER_MESSAGE_BOX_TOUCH_ATTRS = {
  autocorrect: 'off',
  autocapitalize: 'off',
  spellcheck: 'false',
};

function composerTouchScreen() {
  try { return typeof navigator !== 'undefined' && (navigator.maxTouchPoints || 0) > 0; } catch (_) { return false; }
}

// `name` is the box's own: `crow-agent-message`, `crow-chat-message`.
function composerStampMessageBox(input, name) {
  if (!input || typeof input.setAttribute !== 'function') return;
  const attrs = Object.assign({}, COMPOSER_MESSAGE_BOX_ATTRS,
    composerTouchScreen() ? COMPOSER_MESSAGE_BOX_TOUCH_ATTRS : {});
  for (const [attr, value] of Object.entries(attrs)) input.setAttribute(attr, value);
  input.setAttribute('name', name);
}

if (typeof document !== 'undefined' && document.addEventListener) {
  document.addEventListener('pointerdown', composerFocusOnPointerDown, true);
  document.addEventListener('click', composerFocusOnClick, true);
  document.addEventListener('keydown', composerFocusOnLentKeyDown, true);
  document.addEventListener('focusout', composerFocusEndLoan, true);
  document.addEventListener('input', composerFocusEndLoan, true);
  document.addEventListener('paste', composerFocusEndLoan, true);
  // Bubble phase, after the question keys, the switcher's chord and the
  // composers' own handlers had their say.
  document.addEventListener('keydown', composerFocusOnKeyDown);
  document.addEventListener('paste', composerFocusOnPaste);
}
