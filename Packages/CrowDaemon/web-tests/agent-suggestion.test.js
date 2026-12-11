const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1734: the SDK session view's suggested next message
// (agent-suggestion.js), run with the real client scripts under jsdom, a fake
// `subscribeAgentEvents` and a stubbed rpc. Checks:
//   - after a turn, `suggestion.updated` shows grayed out in the empty box, in
//     place of its placeholder, with a hint on hover; Enter sends nothing;
//   - Tab, →, and Option+click put it in the box as real text, which Enter
//     then sends; a plain click doesn't;
//   - typing anything else hides it, and emptying the box doesn't bring it
//     back; a later turn's suggestion still shows, even in the same words;
//   - a new turn, `session.started`, and a sent message clear it; a running
//     turn or an open approval hides it;
//   - a reload's snapshot brings it back from the status row;
//   - Settings' "Suggest your next message" off hides it at once;
//   - on a touch screen a "Use suggestion" chip puts it in the box.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  agentComposerRender: () => agentComposerRender(),
  agentSuggestionSync: () => agentSuggestionSync(),
  get agentView() { return agentView; },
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
    alertModal = function () {};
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
  <div id="session-switcher" hidden></div>
</body></html>`;

const SDK_ID = 'sess-sdk';
const sdkRow = () => ({ id: SDK_ID, name: 'sdk-one', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: '/wt/a',
  agent_runner: { state: 'running', connected: true, runner_id: 'r1', turn_state: 'idle', pending_requests: [], stop: null, context: null, model: null },
  agent_queue: { paused: false, pause_reason: null, entries: [] },
  agent_options: { model: null, effort: null, permission_mode: 'default' } });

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
const BASE = Date.UTC(2026, 11, 11, 12, 0, 0);

function load(opts) {
  const o = opts || {};
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.clearInterval = () => {};
  window.setTimeout = () => 0;
  window.clearTimeout = () => {};
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  window.matchMedia = (q) => ({ matches: /coarse/.test(q) ? !!o.coarse : false, addListener() {}, addEventListener() {} });
  window.HTMLElement.prototype.scrollIntoView = function () {};
  Object.defineProperty(window.navigator, 'platform', { value: 'MacIntel', configurable: true });

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  vm.runInContext('Date.now = () => ' + BASE, ctx);

  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = { sessionId, handlers, items: new Map(), awaiting: true, closed: false, unsubscribe() { stream.closed = true; } };
    T.streams.push(stream);
    return stream;
  });
  T.calls = [];
  T.server = { sessions: [Object.assign(sdkRow(), o.row || {})], send: () => ({ sent: true, route: 'sdk' }) };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') return { sessions: T.server.sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'get-config') return { config: JSON.stringify({}) };
    if (typeof T.server[method] === 'function') return T.server[method](params);
    return {};
  });
  T.sessions = T.server.sessions;
  T.sessionsLoaded = true;
  T.called = (m) => T.calls.filter((c) => c.method === m);
  T.$ = (id) => T.doc.getElementById(id);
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
async function live(T, stream, e) {
  stream.awaiting = false;
  stream.handlers.onEvent(e, stream);
  T.flushFrames();
  await settle();
}
let seq = 0;
const at = (ms) => new Date(BASE + ms).toISOString();
const TURN = 'turn:claude:5a6b7c8d-1734-4a6b-8c7d-000000000001';
const SUGGESTED = 'Show me where the tmux window gets its name';
const started = (turn, ms) => ({ type: 'turn.started', session_seq: ++seq, at: at(ms || 0), payload: { turn_id: turn, status: 'running' } });
const completed = (turn, ms) => ({ type: 'turn.completed', session_seq: ++seq, at: at(ms || 0), payload: { turn_id: turn, status: 'completed' } });
const suggestion = (text, turn) => ({ type: 'suggestion.updated', session_seq: ++seq, at: at(1500), payload: { text, turn_id: turn || TURN } });
const afterATurn = () => [started(TURN, 0), completed(TURN, 1000), suggestion(SUGGESTED)];

async function open(T, events) {
  await T.selectSession(SDK_ID);
  await settle();
  const stream = T.streams[T.streams.length - 1];
  replay(stream, events || []);
  T.flushFrames();
  await settle();
  return stream;
}
function key(T, k, init) {
  const e = new T.window.KeyboardEvent('keydown', Object.assign({ key: k, bubbles: true, cancelable: true }, init || {}));
  T.$('agent-input').dispatchEvent(e);
  return e;
}
function type(T, text) {
  const input = T.$('agent-input');
  input.value = text;
  input.dispatchEvent(new T.window.Event('input', { bubbles: true }));
  return input;
}
function click(T, node, init) {
  const e = new T.window.MouseEvent('click', Object.assign({ bubbles: true, cancelable: true }, init || {}));
  node.dispatchEvent(e);
  return e;
}
const shown = (T) => T.$('agent-input').placeholder === SUGGESTED && T.$('agent-input').classList.contains('agent-input-suggested');
const DEFAULT_PLACEHOLDER = 'Message the agent…';

(async () => {
  // -------------------------------------------------------------------------
  console.log('Shown after a turn, never sent unless taken:');
  {
    const T = load();
    await open(T, afterATurn());
    const input = T.$('agent-input');
    check('the suggestion shows grayed out in place of the placeholder', shown(T));
    eq('the box itself stays empty', input.value, '');
    eq('a hint says how to use it', input.title, 'Suggested next message. Tab or ⌥-click to use it.');
    check('no chip without a touch screen', T.$('agent-suggestion-chip').hidden);
    const enter = key(T, 'Enter');
    await settle();
    check('Enter in the empty box…', enter.defaultPrevented);
    eq('…sends nothing', T.called('send').length, 0);
    check('and the suggestion still shows', shown(T));
  }

  // -------------------------------------------------------------------------
  console.log('Tab takes it, and Enter then sends it:');
  {
    const T = load();
    await open(T, afterATurn());
    const tab = key(T, 'Tab');
    const input = T.$('agent-input');
    check('Tab is kept from moving focus', tab.defaultPrevented);
    eq('Tab puts the suggestion in the box as real text', input.value, SUGGESTED);
    eq('the placeholder is back', input.placeholder, DEFAULT_PLACEHOLDER);
    check('no longer styled as a suggestion', !input.classList.contains('agent-input-suggested') && !input.title);
    key(T, 'Enter');
    await settle();
    const sends = T.called('send');
    eq('Enter sends it', sends.length, 1);
    eq('as typed text', sends[0] && sends[0].params.text, SUGGESTED);
    eq('the box empties', input.value, '');
    check('and a sent message clears the suggestion', T.agentView.suggestion === null && !shown(T));
    const tabAgain = key(T, 'Tab');
    check('Tab with no suggestion is left alone', !tabAgain.defaultPrevented);
  }

  // -------------------------------------------------------------------------
  console.log('→ and Option+click take it too:');
  {
    const T = load();
    await open(T, afterATurn());
    const shift = key(T, 'Tab', { shiftKey: true });
    check('Shift+Tab is left alone', !shift.defaultPrevented && T.$('agent-input').value === '');
    const right = key(T, 'ArrowRight');
    check('→ is taken', right.defaultPrevented);
    eq('→ puts the suggestion in the box', T.$('agent-input').value, SUGGESTED);
  }
  {
    const T = load();
    await open(T, afterATurn());
    click(T, T.$('agent-input'));
    eq('a plain click leaves the box empty', T.$('agent-input').value, '');
    check('and the suggestion showing', shown(T));
    click(T, T.$('agent-input'), { altKey: true });
    eq('Option+click puts the suggestion in the box', T.$('agent-input').value, SUGGESTED);
    type(T, '');
    check('taken, emptying the box doesn\'t bring it back', !shown(T));
  }

  // -------------------------------------------------------------------------
  console.log('Typing hides it:');
  {
    const T = load();
    await open(T, afterATurn());
    type(T, 'N');
    const input = T.$('agent-input');
    eq('typing over it puts the placeholder back', input.placeholder, DEFAULT_PLACEHOLDER);
    check('and drops its style and hint', !input.classList.contains('agent-input-suggested') && !input.title);
    type(T, '');
    check('emptying the box doesn\'t bring it back', !shown(T));
    key(T, 'Tab');
    eq('Tab no longer takes it', input.value, '');
  }

  // -------------------------------------------------------------------------
  // The review on PR #1737: a dismissal is for one suggestion, not its words.
  console.log('A later turn\'s suggestion shows even in the same words:');
  {
    const T = load();
    const stream = await open(T, afterATurn());
    key(T, 'Tab');
    key(T, 'Enter');
    await settle();
    eq('the taken suggestion is sent', T.called('send').length, 1);
    await live(T, stream, started('turn:claude:second', 3000));
    await live(T, stream, completed('turn:claude:second', 4000));
    await live(T, stream, suggestion(SUGGESTED, 'turn:claude:second'));
    check('the next turn\'s suggestion, word for word the same, shows', shown(T));
    key(T, 'Tab');
    eq('and Tab takes it', T.$('agent-input').value, SUGGESTED);
  }
  {
    const T = load();
    const stream = await open(T, afterATurn());
    type(T, 'N');
    type(T, '');
    check('typed over, it stays hidden', !shown(T));
    await live(T, stream, suggestion(SUGGESTED));
    check('the same suggestion again (same turn) stays hidden', !shown(T));
    await live(T, stream, started('turn:claude:second', 3000));
    await live(T, stream, completed('turn:claude:second', 4000));
    await live(T, stream, suggestion(SUGGESTED, 'turn:claude:second'));
    check('the next turn\'s, in the same words, shows', shown(T));
  }

  // -------------------------------------------------------------------------
  console.log('Cleared by a new turn or a new conversation, hidden while busy:');
  {
    const T = load();
    const stream = await open(T, afterATurn());
    check('shown', shown(T));
    await live(T, stream, started('turn:claude:next', 3000));
    check('a new turn clears it', T.agentView.suggestion === null && !shown(T));
    eq('and the placeholder is the usual one', T.$('agent-input').placeholder, DEFAULT_PLACEHOLDER);
    await live(T, stream, completed('turn:claude:next', 4000));
    check('it doesn\'t come back when that turn ends', !shown(T));
    await live(T, stream, suggestion('Run the tests', 'turn:claude:next'));
    eq('the next one shows', T.$('agent-input').placeholder, 'Run the tests');
    await live(T, stream, { type: 'session.started', session_seq: ++seq, at: at(5000), payload: { conversation_id: 'c2', harness: 'claude' } });
    check('a new conversation (/clear) clears it', T.agentView.suggestion === null);
    eq('and the placeholder is the usual one', T.$('agent-input').placeholder, DEFAULT_PLACEHOLDER);
  }
  {
    const T = load({ row: { agent_runner: { state: 'running', connected: true, runner_id: 'r1', turn_state: 'running', pending_requests: [], stop: null } } });
    await open(T, [suggestion(SUGGESTED)]);
    check('hidden while a turn runs', !shown(T));
    key(T, 'Tab');
    eq('and Tab doesn\'t take it', T.$('agent-input').value, '');
  }
  {
    const T = load({ row: { pending_request: { request_id: 'request:claude:toolu_1', kind: 'command', tool_name: 'Bash' } } });
    await open(T, afterATurn());
    check('hidden while a request waits on the operator', !shown(T));
  }

  // -------------------------------------------------------------------------
  console.log('A reload keeps it:');
  {
    const T = load();
    await T.selectSession(SDK_ID);
    await settle();
    const stream = T.streams[T.streams.length - 1];
    stream.handlers.onSnapshot({
      items: [], turns: [{ turn_id: TURN, status: 'completed', started_at: at(0), ended_at: at(1000) }], open_requests: [], tasks: [],
      status: { session_id: SDK_ID, run_status: 'completed', running_subagents: 0, prompt_suggestion: { text: SUGGESTED, turn_id: TURN } },
      snapshot_session_seq: 9,
    }, stream);
    stream.awaiting = false;
    stream.handlers.onSync(stream);
    T.flushFrames();
    await settle();
    check('the snapshot\'s status row brings it back', shown(T));
  }

  // -------------------------------------------------------------------------
  console.log('The setting:');
  {
    const T = load();
    await open(T, afterATurn());
    T.uiConfig.sdkPromptSuggestions = false;
    T.agentSuggestionSync();
    check('off hides it at once', !shown(T));
    eq('with the usual placeholder', T.$('agent-input').placeholder, DEFAULT_PLACEHOLDER);
    key(T, 'Tab');
    eq('and Tab doesn\'t take it', T.$('agent-input').value, '');
    T.uiConfig.sdkPromptSuggestions = true;
    T.agentSuggestionSync();
    check('on shows it again', shown(T));
  }

  // -------------------------------------------------------------------------
  console.log('On a touch screen:');
  {
    const T = load({ coarse: true });
    await open(T, afterATurn());
    const chip = T.$('agent-suggestion-chip');
    check('a "Use suggestion" chip shows above the box', !chip.hidden && chip.textContent === 'Use suggestion');
    const form = T.$('agent-composer');
    check('above the composer', chip.parentNode === form.parentNode
      && !!(chip.compareDocumentPosition(form) & T.window.Node.DOCUMENT_POSITION_FOLLOWING));
    click(T, chip);
    eq('tapping it puts the suggestion in the box', T.$('agent-input').value, SUGGESTED);
    check('and the chip goes away', chip.hidden);
    eq('nothing is sent until the operator sends it', T.called('send').length, 0);
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall passed');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
