const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1733: the open session's composer keeps the keyboard (composer-focus.js),
// so a dictation tool that pastes into the focused text field (Wispr Flow) still
// lands in it after a click elsewhere in the session. Runs the real client
// scripts under jsdom with a fake `subscribeAgentEvents` and a stubbed rpc, and
// checks, in the SDK view:
//   - a mouse click on the log (a reply, its empty space), the status line, the
//     Artifacts strip, the header or the image viewer gives focus back to the
//     composer, with its caret where it was;
//   - focus stays put when the click lands in a text field, opens a menu, a
//     modal or the image viewer, ends with text selected, lands in an open
//     question's panel, comes from a key (detail 0), comes from a finger, or
//     when a handler focused something else; a subagent's thread has no
//     composer to go back to;
//   - on a coarse pointer nothing changes;
//   - the safety nets: a paste with focus off the composer goes into it at its
//     caret (files attach), ⌘V and printable keys move focus there first, Space
//     on a button and a bare digit in an open question keep their meaning;
// and the same rule in the Chat view's composer for a terminal session, and
// nothing in the terminal itself.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  get agentDrafts() { return agentDrafts; },
  artifactsBySession,
  renderArtifactsStrip: () => renderArtifactsStrip(),
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  uiConfig,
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
  },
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
  <div id="lightbox" hidden><img id="lightbox-img" alt=""><video id="lightbox-video" controls hidden></video></div>
  <div id="session-switcher" hidden></div>
</body></html>`;

const SDK = { id: 'sess-sdk', name: 'sdk-one', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: '/wt/a' };
const TERM = { id: 'sess-term', name: 'term-one', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'terminal', worktree_path: '/wt/c' };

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
const tick = () => new Promise((r) => setImmediate(r));
async function settle() { for (let i = 0; i < 15; i++) await tick(); }

// One client in its own jsdom. Zero-delay timers queue until `flushTimers`;
// longer ones never run. `opts.chatView` turns the Chat view on.
function load(opts) {
  const o = opts || {};
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  if (o.chatView) window.localStorage.setItem('crow.chat.view', '1');
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.clearInterval = () => {};
  const timers = [];
  window.setTimeout = (fn, ms) => { if (!ms) timers.push(fn); return 0; };
  window.clearTimeout = () => {};
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  const media = { coarse: false };
  window.matchMedia = (q) => ({ matches: /coarse/.test(q) ? media.coarse : false, addListener() {}, addEventListener() {} });
  window.HTMLElement.prototype.scrollIntoView = function () {};
  // The image viewer stops its video on close; jsdom plays no media.
  window.HTMLMediaElement.prototype.pause = function () {};
  window.HTMLMediaElement.prototype.load = function () {};

  const ctx = dom.getInternalVMContext();
  // chat.js loads markdown-it with a <script> tag, which jsdom won't run.
  vm.runInContext(fs.readFileSync(path.join(WEB, 'markdown-it.min.js'), 'utf8'), ctx, { filename: 'markdown-it.min.js' });
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.ctx = ctx;
  T.media = media;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  T.flushTimers = () => { const run = timers.splice(0); for (const fn of run) fn(); };
  T.run = (code) => vm.runInContext(code, ctx);

  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = { sessionId, handlers, items: new Map(), awaiting: true, closed: false,
      unsubscribe() { stream.closed = true; } };
    T.streams.push(stream);
    return stream;
  });
  T.calls = [];
  T.server = { sessions: [SDK, TERM] };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') return { sessions: T.server.sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'list-chat-commands') {
      return { supported: true, commands: [{ name: 'deploy', kind: 'skill', scope: 'project', description: 'Ship it' }] };
    }
    if (method === 'get-config') return { config: JSON.stringify({ chatView: { enabled: !!o.chatView } }) };
    if (method === 'get-session-transcript') {
      return { supported: true, reset: true, events: [], cursor: 1, path: '/t.jsonl', terminal_id: 'TERM-1' };
    }
    return {};
  });
  T.sessions = T.server.sessions.slice();
  T.sessionsLoaded = true;
  T.uiConfig.chatViewEnabled = !!o.chatView;
  T.stream = () => T.streams[T.streams.length - 1];
  return T;
}

function replay(stream, events) {
  stream.awaiting = true;
  for (const e of events) {
    if (e.type === 'item.upserted') stream.items.set(e.payload.item_id, e.payload);
    stream.handlers.onEvent(e, stream);
  }
  stream.awaiting = false;
  stream.handlers.onSync(stream);
}

let seq = 0;
const at = (ms) => new Date(Date.UTC(2026, 11, 11, 12, 0, 0) + ms).toISOString();
const ev = (type, payload, ms) => ({ type, session_seq: ++seq, at: at(ms || 0), payload });
const TURN = 'turn-1';
const CONVERSATION = [
  ev('turn.started', { turn_id: TURN, status: 'running' }, 0),
  ev('item.upserted', { item_id: 'u1', turn_id: TURN, kind: 'user_message', status: 'completed', text: 'Hello', delivery: 'start' }),
  ev('item.upserted', { item_id: 'a1', turn_id: TURN, kind: 'assistant_message', status: 'completed', text: 'A reply you can copy.' }),
  ev('turn.completed', { turn_id: TURN, status: 'completed', duration_ms: 1000 }, 1000),
];
const QUESTIONS = [
  { id: 'q1', header: 'Color', question: 'Which color?', multi_select: false,
    options: [{ label: 'Red' }, { label: 'Blue' }, { label: 'Green' }] },
];
function questionEvents() {
  const item = { item_id: 'ask1', turn_id: 'turn-2', kind: 'tool_call', status: 'waiting', started_at: at(2000),
    tool_name: 'AskUserQuestion', tool_kind: 'question', input: { questions: QUESTIONS } };
  const req = { request_id: 'req-ask1', item_id: 'ask1', turn_id: 'turn-2', kind: 'user_input', status: 'pending',
    response_capability: { type: 'live', supports_feedback: false }, created_at: at(2000),
    tool_name: 'AskUserQuestion', questions: QUESTIONS };
  return [ev('turn.started', { turn_id: 'turn-2', status: 'running' }, 2000), ev('item.upserted', item, 2000),
    ev('request.opened', req, 2000)];
}

// A mouse or trackpad click: a press, then a click with a count, then the
// click's handlers' tick.
function click(T, node, opts) {
  const o = opts || {};
  const down = new T.window.Event('pointerdown', { bubbles: true, cancelable: true });
  Object.defineProperty(down, 'pointerType', { value: o.pointerType || 'mouse' });
  node.dispatchEvent(down);
  node.dispatchEvent(new T.window.MouseEvent('click', { bubbles: true, cancelable: true, detail: o.detail == null ? 1 : o.detail }));
  T.flushTimers();
}
function key(T, node, k, opts) {
  const e = new T.window.KeyboardEvent('keydown', Object.assign({ key: k, bubbles: true, cancelable: true }, opts || {}));
  node.dispatchEvent(e);
  return e;
}
// A paste event carrying `text` and `files`, as the browser builds it.
function paste(T, node, text, files) {
  const e = new T.window.Event('paste', { bubbles: true, cancelable: true });
  const types = [];
  if (text != null) types.push('text/plain');
  if (files && files.length) types.push('Files');
  Object.defineProperty(e, 'clipboardData', { value: {
    types, files: files || [], items: [],
    getData: (t) => (t === 'text/plain' && text != null ? text : ''),
  } });
  node.dispatchEvent(e);
  return e;
}

async function openSDK(T, events) {
  await T.selectSession(SDK.id);
  await settle();
  replay(T.stream(), events || CONVERSATION);
  T.flushFrames();
  T.flushTimers();
  return T.doc.getElementById('agent-input');
}

// Takes focus off the composer, as a click on the page does, with its text
// and caret set first.
function away(T, input, value, caret) {
  if (value != null) {
    input.value = value;
    const c = caret == null ? value.length : caret;
    input.setSelectionRange(c, c);
  }
  input.blur();
  const ae = T.doc.activeElement;
  if (ae && ae !== T.doc.body) ae.blur();
  T.window.getSelection().removeAllRanges();
}

(async () => {
  // -------------------------------------------------------------------------
  console.log('A click anywhere in the session gives focus back to the composer:');
  {
    const T = load();
    const input = await openSDK(T);
    check('the composer has focus when the session opens', T.doc.activeElement === input);
    away(T, input, 'half a thought', 4);
    check('a click elsewhere took it away', T.doc.activeElement === T.doc.body);
    click(T, T.doc.querySelector('#agent-log .agent-assistant'));
    check('a click on a reply gives it back', T.doc.activeElement === input);
    eq('with the caret where it was', [input.selectionStart, input.selectionEnd], [4, 4]);
    eq('and the text untouched', input.value, 'half a thought');
    away(T, input);
    click(T, T.doc.getElementById('agent-log'));
    check('the log\'s empty space', T.doc.activeElement === input);
    away(T, input);
    click(T, T.doc.getElementById('agent-status'));
    check('the status line', T.doc.activeElement === input);
    away(T, input);
    click(T, T.doc.getElementById('detail-header'));
    check('the session header', T.doc.activeElement === input);

    // A button the mouse focuses (Chrome) still hands focus on.
    const btn = T.doc.createElement('button');
    btn.textContent = 'Header action';
    T.doc.getElementById('detail-header').appendChild(btn);
    btn.focus();
    click(T, btn);
    check('a header button the click focused', T.doc.activeElement === input);

    // The Artifacts strip: its header toggles; a thumbnail opens the viewer.
    T.artifactsBySession[SDK.id] = [{ kind: 'image', url: '/artifacts/sess-sdk/a.png', name: 'a.png' }];
    T.renderArtifactsStrip();
    away(T, input);
    click(T, T.doc.querySelector('#detail-artifacts .artifacts-header'));
    check('the Artifacts strip\'s header', T.doc.activeElement === input);
    away(T, input);
    click(T, T.doc.querySelector('#detail-artifacts .artifact-thumb'));
    check('a thumbnail opens the image viewer', !T.doc.getElementById('lightbox').hidden);
    check('and focus stays off the composer while it is open', T.doc.activeElement !== input);
    click(T, T.doc.getElementById('lightbox-img'));
    check('a click that closes the viewer', T.doc.getElementById('lightbox').hidden && T.doc.activeElement === input);

    // The `/` menu: a click outside closes it, though focus comes back.
    away(T, input, '');
    input.focus();
    input.value = '/de';
    input.setSelectionRange(3, 3);
    input.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    await settle();
    const slash = T.doc.getElementById('agent-slash-menu');
    check('typing / opens the menu', !!slash && !slash.hidden);
    input.blur();
    click(T, T.doc.getElementById('agent-log'));
    check('a click on the log closes it', slash.hidden);
    check('and gives the composer focus', T.doc.activeElement === input);
    eq('with the typed text kept', input.value, '/de');

    // The composer's own buttons: Send leaves focus on the page in WebKit.
    away(T, input, '');
    click(T, T.doc.getElementById('agent-send'));
    check('a click on Send', T.doc.activeElement === input);
  }

  // -------------------------------------------------------------------------
  console.log('\nA click that wants focus where it is keeps it there:');
  {
    const T = load();
    const input = await openSDK(T);
    const header = T.doc.getElementById('detail-header');

    // Selecting a reply to copy it.
    away(T, input);
    const text = T.doc.querySelector('#agent-log .agent-assistant p, #agent-log .agent-assistant');
    const node = T.doc.createTreeWalker(text, 4).nextNode();
    const range = T.doc.createRange();
    range.setStart(node, 0);
    range.setEnd(node, 7);
    T.window.getSelection().addRange(range);
    click(T, text);
    check('a drag that selects text keeps the selection', String(T.window.getSelection()) === 'A reply');
    check('and leaves focus off the composer', T.doc.activeElement !== input);
    T.window.getSelection().removeAllRanges();

    // A text field in the session: an inline rename, a find box.
    const field = T.doc.createElement('input');
    header.appendChild(field);
    field.focus();
    click(T, field);
    check('a click in a text field keeps focus there', T.doc.activeElement === field);
    const select = T.doc.createElement('select');
    header.appendChild(select);
    select.focus();
    click(T, select);
    check('a click on a select keeps focus there', T.doc.activeElement === select);

    // A handler that focuses a field on purpose.
    const rename = T.doc.createElement('button');
    header.appendChild(rename);
    rename.onclick = () => field.focus();
    away(T, input);
    click(T, rename);
    check('a click whose handler focused a field leaves it there', T.doc.activeElement === field);

    // A key that activates a button: its click has no count.
    const jump = T.doc.createElement('button');
    header.appendChild(jump);
    jump.focus();
    click(T, jump, { detail: 0 });
    check('a key\'s click keeps focus on its button', T.doc.activeElement === jump);

    // Menus, popovers, modals and the switcher.
    const more = T.doc.createElement('button');
    more.setAttribute('aria-haspopup', 'menu');
    header.appendChild(more);
    away(T, input);
    click(T, more);
    check('a menu button', T.doc.activeElement !== input);
    const opener = T.doc.createElement('button');
    opener.onclick = () => { const m = T.doc.createElement('div'); m.className = 'ctx-menu'; T.doc.body.appendChild(m); };
    header.appendChild(opener);
    click(T, opener);
    check('a click that opens a context menu', T.doc.activeElement !== input);
    T.doc.querySelector('.ctx-menu').remove();
    const modal = T.doc.createElement('button');
    modal.onclick = () => { const m = T.doc.createElement('div'); m.className = 'text-prompt-backdrop modal-dialog-backdrop'; T.doc.body.appendChild(m); };
    header.appendChild(modal);
    click(T, modal);
    check('a click that opens a dialog', T.doc.activeElement !== input);
    T.doc.querySelector('.modal-dialog-backdrop').remove();
    const sheet = T.doc.createElement('button');
    sheet.setAttribute('aria-expanded', 'false');
    sheet.onclick = () => sheet.setAttribute('aria-expanded', String(sheet.getAttribute('aria-expanded') !== 'true'));
    header.appendChild(sheet);
    click(T, sheet);
    check('a toggle the click opened', T.doc.activeElement !== input);
    click(T, sheet);
    check('closing it again hands focus back', T.doc.activeElement === input);
    const sw = T.doc.getElementById('session-switcher');
    const sws = T.doc.createElement('button');
    sws.onclick = () => { sw.hidden = false; };
    header.appendChild(sws);
    away(T, input);
    click(T, sws);
    check('a click that opens the session switcher', T.doc.activeElement !== input);
    sw.hidden = true;

    // A finger, and a coarse pointer.
    click(T, T.doc.getElementById('agent-log'), { pointerType: 'touch' });
    check('a tap with a finger', T.doc.activeElement !== input);
    T.media.coarse = true;
    click(T, T.doc.getElementById('agent-log'));
    check('a coarse pointer: no focus, so no keyboard comes up', T.doc.activeElement !== input);
    const coarseKey = key(T, T.doc.body, 'a');
    check('and typing on the page leaves focus alone', T.doc.activeElement !== input && !coarseKey.defaultPrevented);
    T.media.coarse = false;

    // A click outside the session: the sidebar.
    click(T, T.doc.getElementById('sidebar'));
    check('a click in the sidebar', T.doc.activeElement !== input);

    // A subagent's thread has no composer.
    T.run('var __shown = agentThreadShown; agentThreadShown = () => true;');
    click(T, T.doc.getElementById('agent-log'));
    check('a subagent\'s thread', T.doc.activeElement !== input);
    check('and typing goes nowhere', (key(T, T.doc.body, 'a'), T.doc.activeElement !== input));
    T.run('agentThreadShown = __shown;');
    click(T, T.doc.getElementById('agent-log'));
    check('back in the main thread it does again', T.doc.activeElement === input);
  }

  // -------------------------------------------------------------------------
  console.log('\nAn open question keeps its keys:');
  {
    const T = load();
    const input = await openSDK(T, CONVERSATION.concat(questionEvents()));
    const panel = T.doc.getElementById('agent-question');
    check('the question panel is open', !!panel && !panel.hidden);
    away(T, input);
    const option = panel.querySelector('.agent-question-option');
    option.focus();
    click(T, option);
    check('a click in the question\'s panel keeps focus off the composer', T.doc.activeElement !== input);
    T.flushFrames();
    const picked = () => [...T.doc.querySelectorAll('#agent-question .agent-question-option.selected')]
      .map((b) => b.querySelector('.agent-question-option-label').textContent);
    away(T, input);
    const two = key(T, T.doc.body, '2');
    T.flushFrames();
    check('a bare digit still picks an option', two.defaultPrevented && picked().join() === 'Blue');
    check('and doesn\'t move focus', T.doc.activeElement !== input);
    const nine = key(T, T.doc.body, '9');
    check('a digit with no option leaves focus alone too', !nine.defaultPrevented && T.doc.activeElement !== input);
    key(T, T.doc.body, 'x');
    check('a letter goes to the composer, the question\'s answer', T.doc.activeElement === input);
    away(T, input);
    click(T, T.doc.getElementById('agent-log'));
    check('a click on the log gives the composer focus', T.doc.activeElement === input);
    const chord = key(T, input, '3', { code: 'Digit3', ctrlKey: /mac/i.test(T.window.navigator.platform), altKey: !/mac/i.test(T.window.navigator.platform) });
    T.flushFrames();
    check('where Ctrl/Alt+digit picks', chord.defaultPrevented && picked().join() === 'Green');
  }

  // -------------------------------------------------------------------------
  console.log('\nThe safety nets: paste and typing with focus off the composer:');
  {
    const T = load();
    const input = await openSDK(T);
    away(T, input, 'Fix the  bug', 8);
    const p = paste(T, T.doc.body, 'login');
    check('a paste on the page is taken', p.defaultPrevented);
    eq('into the composer at its caret', input.value, 'Fix the login bug');
    check('which now has focus', T.doc.activeElement === input);
    eq('with the caret after the text', input.selectionStart, 13);
    eq('the draft follows', T.agentDrafts.get(SDK.id), 'Fix the login bug');

    // A paste of files attaches them, as the composer's own paste does.
    const added = [];
    T.ctx.agentComposerAddFiles = (files) => { added.push(...files); };
    away(T, input);
    const file = { name: 'shot.png', type: 'image/png', size: 3 };
    const pf = paste(T, T.doc.body, null, [file]);
    check('a pasted file attaches', pf.defaultPrevented && added.length === 1 && added[0] === file);
    eq('and adds no text', input.value, 'Fix the login bug');

    // A paste into a text field is that field's.
    const field = T.doc.createElement('input');
    T.doc.getElementById('detail-header').appendChild(field);
    field.focus();
    const pi = paste(T, field, 'elsewhere');
    check('a paste in another text field is left alone', !pi.defaultPrevented && T.doc.activeElement === field);
    eq('and the composer is unchanged', input.value, 'Fix the login bug');

    // ⌘V and Ctrl+V: focus moves first, so the browser pastes natively.
    away(T, input);
    const cmdV = key(T, T.doc.body, 'v', { metaKey: true });
    check('⌘V moves focus to the composer', T.doc.activeElement === input && !cmdV.defaultPrevented);
    away(T, input);
    key(T, T.doc.body, 'v', { ctrlKey: true });
    check('Ctrl+V too', T.doc.activeElement === input);

    // Typing.
    away(T, input);
    const a = key(T, T.doc.body, 'a');
    check('a printable key moves focus to the composer', T.doc.activeElement === input);
    check('and is not swallowed, so it types there', !a.defaultPrevented);
    away(T, input);
    key(T, T.doc.body, 'a', { ctrlKey: true });
    key(T, T.doc.body, 'a', { metaKey: true });
    key(T, T.doc.body, 'a', { altKey: true });
    check('a key with a modifier doesn\'t', T.doc.activeElement !== input);
    key(T, T.doc.body, 'ArrowDown');
    key(T, T.doc.body, 'Escape');
    check('nor a key that types nothing', T.doc.activeElement !== input);
    const btn = T.doc.createElement('button');
    T.doc.getElementById('detail-header').appendChild(btn);
    btn.focus();
    const space = key(T, btn, ' ');
    check('Space on a button keeps focus on it, to press it', T.doc.activeElement === btn && !space.defaultPrevented);
    key(T, btn, 'h');
    check('a letter on a button goes to the composer', T.doc.activeElement === input);
    field.focus();
    key(T, field, 'q');
    check('typing in another text field stays there', T.doc.activeElement === field);
    const sw = T.doc.getElementById('session-switcher');
    sw.hidden = false;
    away(T, input);
    key(T, T.doc.body, 'a');
    check('nothing while the session switcher is open', T.doc.activeElement !== input);
    sw.hidden = true;
    away(T, input);
    const bodySpace = key(T, T.doc.body, ' ');
    check('Space on the page stays the page\'s: no focus move', T.doc.activeElement !== input && !bodySpace.defaultPrevented);
  }

  // -------------------------------------------------------------------------
  console.log('\nAfter a click, the log\'s scroll keys still scroll the log:');
  {
    const T = load();
    const input = await openSDK(T);
    const log = T.doc.getElementById('agent-log');
    // jsdom does no layout: a log 200px tall holding 1000px.
    Object.defineProperty(log, 'clientHeight', { value: 200, configurable: true });
    Object.defineProperty(log, 'scrollHeight', { value: 1000, configurable: true });
    const lend = (top) => { away(T, input, 'line one\nline two', 3); log.scrollTop = top; click(T, log); };
    lend(400);
    check('a click on the log gives the composer focus', T.doc.activeElement === input);
    const down = key(T, input, 'ArrowDown');
    eq('↓ scrolls the log a line', log.scrollTop, 440);
    check('and is not the box\'s: no caret move', down.defaultPrevented && input.selectionStart === 3);
    check('focus stays in the box for dictation', T.doc.activeElement === input);
    key(T, input, 'ArrowUp');
    eq('↑ scrolls back', log.scrollTop, 400);
    key(T, input, 'PageDown');
    eq('PageDown a page less a line', log.scrollTop, 560);
    key(T, input, 'PageUp');
    eq('PageUp back', log.scrollTop, 400);
    key(T, input, ' ');
    eq('Space pages down', log.scrollTop, 560);
    key(T, input, ' ', { shiftKey: true });
    eq('Shift+Space pages up', log.scrollTop, 400);
    key(T, input, 'End');
    eq('End goes to the bottom', log.scrollTop, 800);
    key(T, input, 'Home');
    eq('Home to the top', log.scrollTop, 0);
    key(T, input, 'ArrowUp');
    eq('and stops there', log.scrollTop, 0);
    eq('the draft is untouched', input.value, 'line one\nline two');

    key(T, input, 'Shift');
    key(T, input, 'ArrowDown');
    eq('a modifier alone keeps the loan', log.scrollTop, 40);
    const typed = key(T, input, 'x');
    check('a letter is the box\'s', !typed.defaultPrevented);
    const after = key(T, input, 'ArrowDown');
    check('and from then on the arrows are too', !after.defaultPrevented && log.scrollTop === 40);

    lend(400);
    const select = key(T, input, 'ArrowDown', { shiftKey: true });
    check('Shift+↓ selects in the box, and ends the loan', !select.defaultPrevented && log.scrollTop === 400
      && !key(T, input, 'ArrowDown').defaultPrevented);

    lend(400);
    const press = new T.window.Event('pointerdown', { bubbles: true });
    input.dispatchEvent(press);
    check('a press in the box ends it', !key(T, input, 'ArrowDown').defaultPrevented && log.scrollTop === 400);

    lend(400);
    input.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    check('so does text arriving (dictation, a paste)', !key(T, input, 'ArrowDown').defaultPrevented);

    lend(400);
    input.blur();
    input.focus();
    check('and focus leaving the box', !key(T, input, 'ArrowDown').defaultPrevented && log.scrollTop === 400);

    // The slash menu's arrows stay its own: typing `/` ends the loan first.
    lend(400);
    away(T, input, '');
    click(T, log);
    input.value = '/de';
    input.setSelectionRange(3, 3);
    input.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    await settle();
    check('the / menu opens', !T.doc.getElementById('agent-slash-menu').hidden);
    const menuKey = key(T, input, 'ArrowDown');
    check('and ↓ moves in it, not the log', menuKey.defaultPrevented && log.scrollTop === 400);
  }

  // -------------------------------------------------------------------------
  console.log('\nWhen a session opens, the same rule says what is open over it:');
  {
    const T = load();
    const menu = T.doc.createElement('div');
    menu.className = 'ctx-menu';
    T.doc.body.appendChild(menu);
    const input = await openSDK(T);
    check('an SDK session opened under a context menu leaves focus alone', T.doc.activeElement !== input);
    const C = load({ chatView: true });
    const menu2 = C.doc.createElement('div');
    menu2.className = 'ctx-menu';
    C.doc.body.appendChild(menu2);
    await C.selectSession(TERM.id);
    await settle();
    check('so does Chat', C.doc.activeElement !== C.doc.getElementById('chat-input'));
  }

  // -------------------------------------------------------------------------
  console.log('\nThe Chat view follows the same rule:');
  {
    const T = load({ chatView: true });
    await T.selectSession(TERM.id);
    await settle();
    T.flushTimers();
    const input = T.doc.getElementById('chat-input');
    check('a terminal session opens in Chat with its composer enabled',
      T.doc.getElementById('app').classList.contains('chat-active') && !!input && !input.disabled);
    away(T, input, 'run the tests', 3);
    click(T, T.doc.getElementById('chat-log'));
    check('a click on the log gives Chat\'s composer focus', T.doc.activeElement === input);
    eq('with the caret where it was', [input.selectionStart, input.selectionEnd], [3, 3]);
    away(T, input);
    click(T, T.doc.getElementById('detail-header'));
    check('a click on the header too', T.doc.activeElement === input);
    away(T, input, 'run ', 4);
    paste(T, T.doc.body, 'swift test');
    eq('a paste on the page lands in the composer', input.value, 'run swift test');
    const attached = [];
    T.ctx.attachChatFiles = async (files) => { attached.push(...files); };
    away(T, input);
    const shot = { name: 'shot.png', type: 'image/png', size: 3 };
    paste(T, T.doc.body, null, [shot]);
    check('a pasted screenshot attaches', attached.length === 1 && attached[0] === shot);
    away(T, input);
    key(T, T.doc.body, 'k');
    check('a printable key moves focus there', T.doc.activeElement === input);

    // ↑ in an empty box recalls the last message; after a click on the log it
    // scrolls the log, as it did when the click left focus on the page.
    T.run('chatState.history.push("earlier message")');
    const chatLog = T.doc.getElementById('chat-log');
    Object.defineProperty(chatLog, 'clientHeight', { value: 200, configurable: true });
    Object.defineProperty(chatLog, 'scrollHeight', { value: 1000, configurable: true });
    away(T, input, '');
    chatLog.scrollTop = 400;
    click(T, chatLog);
    const up = key(T, input, 'ArrowUp');
    check('after a click on the log, ↑ scrolls it', up.defaultPrevented && chatLog.scrollTop === 360);
    eq('and recalls nothing', input.value, '');
    input.dispatchEvent(new T.window.Event('pointerdown', { bubbles: true }));
    key(T, input, 'ArrowUp');
    eq('once you click in the box, ↑ recalls the last message', input.value, 'earlier message');
    check('and the log stays put', chatLog.scrollTop === 360);
    T.media.coarse = true;
    away(T, input);
    click(T, T.doc.getElementById('chat-log'));
    check('a coarse pointer changes nothing', T.doc.activeElement !== input);
    T.media.coarse = false;
  }

  // -------------------------------------------------------------------------
  console.log('\nThe terminal keeps its own focus:');
  {
    const T = load();
    await T.selectSession(TERM.id);
    await settle();
    T.flushTimers();
    check('a terminal session with Chat off has no composer up',
      !T.doc.getElementById('app').classList.contains('chat-active')
      && !T.doc.getElementById('app').classList.contains('agent-active'));
    const before = T.doc.activeElement;
    click(T, T.doc.getElementById('terminal-wrap'));
    key(T, T.doc.body, 'a');
    check('a click or a key there moves no focus', T.doc.activeElement === before);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe message boxes are stamped against iPad Chrome\'s Autofill strip (crow#1749):');
  {
    const T = load();
    const stamp = (touchPoints) => {
      Object.defineProperty(T.window.navigator, 'maxTouchPoints', { configurable: true, value: touchPoints });
      const ta = T.doc.createElement('textarea');
      T.ctx.__stampBox = ta;
      T.run("composerStampMessageBox(__stampBox, 'crow-agent-message')");
      return ta;
    };
    const attrs = (ta) => Object.fromEntries([...ta.attributes].map((a) => [a.name, a.value]));
    eq('a Mac or the desktop app: Autofill hints only, spellcheck and autocorrect kept', attrs(stamp(0)), {
      autocomplete: 'off', 'data-lpignore': 'true', 'data-1p-ignore': '', name: 'crow-agent-message',
    });
    eq('a touch screen (an iPad, keyboard attached or not): spellcheck, autocorrect and autocapitalize off too', attrs(stamp(5)), {
      autocomplete: 'off', 'data-lpignore': 'true', 'data-1p-ignore': '',
      autocorrect: 'off', autocapitalize: 'off', spellcheck: 'false', name: 'crow-agent-message',
    });
    const touch = stamp(5);
    check('never a token that swaps in another strip, and the keyboard is kept',
      !/password|one-time-code|cc-/.test(touch.getAttribute('autocomplete')) && !touch.hasAttribute('inputmode'));
  }

  console.log('\nThe script is served:');
  {
    const index = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');
    check('index.html loads composer-focus.js after both composers',
      index.indexOf('/chat.js') < index.indexOf('/composer-focus.js')
      && index.indexOf('/agent-requests.js') < index.indexOf('/composer-focus.js')
      && index.indexOf('/agent-composer.js') < index.indexOf('/composer-focus.js'));
    const assets = fs.readFileSync(path.join(__dirname, '../Sources/CrowDaemon/StaticAssets.swift'), 'utf8');
    check('crowd serves it', assets.includes('"composer-focus.js"'));
  }

  if (failed) { console.log('\n' + failed + ' failed'); process.exit(1); }
  console.log('\nall passed');
})().catch((e) => { console.error(e); process.exit(1); });
