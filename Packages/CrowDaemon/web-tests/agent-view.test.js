const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1626: the SDK session view (agent-view.js + agent-timeline.js). Runs the
// real client scripts under jsdom with a fake `subscribeAgentEvents` (the
// #1620 helper) and a stubbed rpc, and checks:
//   - dispatch: an SDK session opens #agent-view (#app.agent-active) with the
//     terminal, tabs and Chat hidden, no "No terminal" pane, and no Chat or
//     terminal controls in the header; Chat's preference and transcript poll
//     are left alone, and a terminal session comes back in Chat;
//   - a runtime switch seen in list-sessions dispatches again; loadUIConfig
//     leaves an open SDK session to this view;
//   - data: items arrive only through the helper; a replay or snapshot renders
//     once; a reset or reconnect duplicates and loses nothing; live updates
//     coalesce into one render per frame; closing unsubscribes; a permanent
//     subscribe error shows crowd's words instead of "Retrying…" (crow#1677);
//   - rendering: per-block streaming markdown keeps finished blocks' nodes, a
//     reference definition renders whole; Thinking/Thought rows and the live
//     Thinking row; the status line is the one working indicator (crow#1687):
//     it shows `doing_now` (or "Working" before the first turn event) and a
//     timer that ticks once a second without redrawing the log, and the main
//     log has no "Working for" row; tool groups (live header from
//     `doing_now`, finished header naming its actions, a failed call marking
//     its group, expanding showing input and output); folds ("Worked for",
//     "You stopped after", "Continued for"), final reply outside, the active
//     run never folding; an unknown item type drawing a generic row;
//   - copy (crow#1739): message and code-block Copy, the right-click menu,
//     and no doubled or lost buttons across streaming re-renders;
//   - the composer: sends through `send` with a command id, keeps the text on
//     failure, keeps a draft per session, and follows Chat's Enter rules for
//     desktop and touch (its controls: agent-composer.test.js);
//   - the pure helpers: block splitting, durations, tool labels, summaries;
//   - message times (crow#1738): each user and assistant message shows its
//     time as Chat does (sent; finished, else begun while it streams), live,
//     imported and on older pages, and none for a missing, unreadable or
//     epoch time;
//   - images: a message shows those of the session's artifact folder in place
//     and no other path or site, and an image a call opened shows under it;
//   - the spike's UI is gone;
//   - history (crow#1732, agent-history.js): the main thread pages back
//     through `get-agent-snapshot` once scrolled near its top, one page at a
//     time, keeping what is on screen where it was, to a "Start of
//     conversation" marker, with a Retry row for a failed page; a subagent's
//     thread whose items aren't loaded fetches its own newest page and pages
//     back too; a later snapshot keeps the pages it joins, and starts over
//     from one it doesn't.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  selectBoard: (k) => selectBoard(k),
  refreshSessions: () => refreshSessions(),
  loadUIConfig: () => loadUIConfig(),
  applyRoute: (r) => applyRoute(r),
  renderHeader: (s) => renderHeader(s),
  sendAgentMessage: () => sendAgentMessage(),
  syncAgentThread: () => syncAgentThread(),
  agentBuildTimeline: (m) => agentBuildTimeline(m),
  agentMarkdownBlocks: (t) => agentMarkdownBlocks(t),
  agentFormatDuration: (ms) => agentFormatDuration(ms),
  agentToolLabel: (i) => agentToolLabel(i),
  agentGroupSummary: (i) => agentGroupSummary(i),
  agentProgramName: (c) => agentProgramName(c),
  agentRowRenderers: () => agentRowRenderers,
  chatMessageTime: (ts, now) => chatMessageTime(ts, now),
  get agentRenderCount() { return agentRenderCount; },
  get agentView() { return agentView; },
  get agentDrafts() { return agentDrafts; },
  get selectedId() { return selectedId; },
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
  <div id="session-switcher" hidden></div>
</body></html>`;

const SDK = { id: 'sess-sdk', name: 'sdk-one', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: '/wt/a' };
const SDK2 = { id: 'sess-sdk2', name: 'sdk-two', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: '/wt/b' };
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

// One client in its own jsdom. `opts.chatView` stores the Chat preference
// before chat.js reads it; `opts.coarse` makes the pointer coarse (touch).
function load(opts) {
  const o = opts || {};
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  if (o.chatView) window.localStorage.setItem('crow.chat.view', '1');
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  const intervals = [];
  window.setInterval = (fn, ms) => { intervals.push({ fn, ms }); return intervals.length; };
  window.clearInterval = (id) => { if (intervals[id - 1]) intervals[id - 1].fn = null; };
  window.setTimeout = () => 0;
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  const media = { coarse: !!o.coarse };
  window.matchMedia = (q) => ({ matches: /coarse/.test(q) ? media.coarse : false, addListener() {}, addEventListener() {} });
  window.HTMLElement.prototype.scrollIntoView = function () {};

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.ctx = ctx;
  T.media = media;
  T.intervals = intervals;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  T.pendingFrames = () => frames.length;
  T.setNow = (ms) => vm.runInContext('Date.now = () => ' + ms, ctx);

  // The fake #1620 helper: records each subscription; a test drives it.
  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = {
      sessionId, handlers, items: new Map(), awaiting: true, closed: false,
      unsubscribe() { stream.closed = true; },
    };
    T.streams.push(stream);
    return stream;
  });

  T.calls = [];
  T.server = { sessions: [SDK, SDK2, TERM], send: () => ({ sent: true }) };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') return { sessions: T.server.sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'send') return T.server.send(params);
    if (method === 'get-config') return { config: JSON.stringify({ chatView: { enabled: !!o.chatView } }) };
    if (method === 'get-session-transcript') return { supported: true, events: [], cursor: null };
    // crow#1732: an older page, or a subagent's thread. A test sets `page`.
    if (method === 'get-agent-snapshot') return T.server.page ? T.server.page(params) : {};
    return {};
  });
  T.sessions = T.server.sessions.slice();
  T.sessionsLoaded = true;
  T.uiConfig.chatViewEnabled = !!o.chatView;
  T.called = (m) => T.calls.filter((c) => c.method === m);
  T.stream = () => T.streams[T.streams.length - 1];
  return T;
}

// Feeds a subscribe's answer the way the helper does: catch-up while
// `awaiting`, then sync.
function replay(stream, events) {
  stream.awaiting = true;
  for (const e of events) {
    if (e.type === 'item.upserted') stream.items.set(e.payload.item_id, e.payload);
    stream.handlers.onEvent(e, stream);
  }
  stream.awaiting = false;
  stream.handlers.onSync(stream);
}
function live(stream, e) {
  stream.awaiting = false;
  if (e.type === 'item.upserted') stream.items.set(e.payload.item_id, e.payload);
  stream.handlers.onEvent(e, stream);
}
function snapshot(stream, snap) {
  stream.awaiting = true;
  stream.handlers.onSnapshot(snap, stream);
  stream.awaiting = false;
  stream.handlers.onSync(stream);
}

let seq = 0;
const at = (ms) => new Date(Date.UTC(2026, 11, 8, 12, 0, 0) + ms).toISOString();
const upsert = (item) => ({ type: 'item.upserted', session_seq: ++seq, payload: item });
const started = (turn, ms) => ({ type: 'turn.started', session_seq: ++seq, at: at(ms), payload: { turn_id: turn, status: 'running' } });
const completed = (turn, ms, status, duration) => ({ type: 'turn.completed', session_seq: ++seq, at: at(ms),
  payload: { turn_id: turn, status: status || 'completed', duration_ms: duration, usage: { total_input_tokens: 1, output_tokens: 1 } } });
const user = (id, turn, text, extra) => Object.assign({ item_id: id, turn_id: turn, kind: 'user_message', status: 'completed', text, delivery: 'start' }, extra || {});
const reply = (id, turn, text, status) => ({ item_id: id, turn_id: turn, kind: 'assistant_message', status: status || 'completed', text });
const thought = (id, turn, text, status) => ({ item_id: id, turn_id: turn, kind: 'reasoning', status: status || 'completed', text });
const bash = (id, turn, command, status, output, extra) => Object.assign({ item_id: id, turn_id: turn, kind: 'tool_call',
  status: status || 'completed', tool_name: 'Bash', tool_kind: 'command', input: { command }, output_text: output }, extra || {});
const edit = (id, turn, file, status) => ({ item_id: id, turn_id: turn, kind: 'tool_call',
  status: status || 'completed', tool_name: 'Edit', tool_kind: 'file_change', input: { file_path: file } });

function log(T) { return T.doc.getElementById('agent-log'); }
function rows(T) { return [...log(T).children]; }
function texts(T, sel) { return [...log(T).querySelectorAll(sel)].map((n) => n.textContent); }
function display(T, id) { const n = T.doc.getElementById(id); return n ? T.window.getComputedStyle(n).display : null; }

async function openSDK(T, id) {
  await T.selectSession(id || SDK.id);
  await settle();
  return T.stream();
}

(async () => {
  // -------------------------------------------------------------------------
  console.log('Opening an SDK session shows the SDK view:');
  {
    const T = load({ chatView: true });
    const stream = await openSDK(T);
    const app = T.doc.getElementById('app');
    check('#app.agent-active', app.classList.contains('agent-active'));
    check('#app is not chat-active', !app.classList.contains('chat-active'));
    check('#agent-view is shown', display(T, 'agent-view') === 'flex');
    check('#terminal-wrap is hidden', display(T, 'terminal-wrap') === 'none');
    check('#tabbar is hidden', display(T, 'tabbar') === 'none');
    check('#chat-view is hidden (or never built)', !T.doc.getElementById('chat-view') || display(T, 'chat-view') === 'none');
    check('no "No terminal" pane', !T.doc.getElementById('terminal-wrap').classList.contains('no-terminal')
      && !T.doc.querySelector('.terminal-empty-relaunch'));
    check('subscribed through subscribeAgentEvents', !!stream && stream.sessionId === SDK.id);
    check('the log says Loading… until the stream syncs', (T.flushFrames(), log(T).textContent.includes('Loading')));
    eq('the URL is the bare session', T.window.location.hash, '#/sessions/' + SDK.id);
    const header = T.doc.getElementById('detail-header');
    check('no Terminal | Chat toggle', !header.querySelector('.view-toggle'));
    check('no Auto-read or Follow', !header.querySelector('.chat-auto-read'));
    check('no Reload or Attach', !header.querySelector('.action-btn-reload') && !header.querySelector('.action-attach'));
    check('the runtime pill stays', !!header.querySelector('.runtime-pill'));
  }

  // -------------------------------------------------------------------------
  console.log('\nChat is left alone:');
  {
    const T = load({ chatView: true });
    await openSDK(T);
    eq('no get-session-transcript for the SDK session', T.called('get-session-transcript').length, 0);
    eq('crow.chat.view stays 1', T.window.localStorage.getItem('crow.chat.view'), '1');
    const stream = T.stream();
    await T.selectSession(TERM.id);
    await settle();
    const app = T.doc.getElementById('app');
    check('a terminal session comes back in Chat', app.classList.contains('chat-active'));
    check('and leaves the SDK view', !app.classList.contains('agent-active'));
    check('the SDK subscription is closed', stream.closed === true);
    check('Chat fetches the terminal session\'s transcript',
      T.called('get-session-transcript').some((c) => c.params.session_id === TERM.id));
    eq('the URL keeps /chat for the terminal session', T.window.location.hash, '#/sessions/' + TERM.id + '/chat');
    check('its header has the Chat toggle again', !!T.doc.querySelector('#detail-header .view-toggle'));
    // The config reloads while an SDK session is open: Chat isn't re-applied.
    await openSDK(T);
    const before = T.called('get-session-transcript').length;
    await T.loadUIConfig();
    await settle();
    check('loadUIConfig leaves the SDK view up', app.classList.contains('agent-active') && !app.classList.contains('chat-active'));
    eq('and fetches no transcript', T.called('get-session-transcript').length, before);
    eq('crow.chat.view still 1', T.window.localStorage.getItem('crow.chat.view'), '1');
  }

  // -------------------------------------------------------------------------
  console.log('\nA route to an SDK session never writes the Chat preference:');
  {
    const T = load({ chatView: false });
    T.window.localStorage.setItem('crow.chat.view', '0');
    T.window.location.hash = '#/sessions/' + SDK.id + '/chat';
    await T.applyRoute({ view: 'session', sessionId: SDK.id, chat: true });
    await settle();
    eq('crow.chat.view untouched', T.window.localStorage.getItem('crow.chat.view'), '0');
    eq('/chat rewritten to the bare session', T.window.location.hash, '#/sessions/' + SDK.id);
    check('the SDK view is up', T.doc.getElementById('app').classList.contains('agent-active'));
  }

  // -------------------------------------------------------------------------
  console.log('\nA runtime switch seen in list-sessions dispatches again:');
  {
    const T = load({ chatView: false });
    await T.selectSession(TERM.id);
    await settle();
    check('a terminal session starts in the terminal', !T.doc.getElementById('app').classList.contains('agent-active'));
    T.server.sessions = [SDK, SDK2, Object.assign({}, TERM, { agent_runtime: 'sdk' })];
    await T.refreshSessions();
    await settle();
    check('it flips to the SDK view', T.doc.getElementById('app').classList.contains('agent-active'));
    check('and subscribes to it', T.stream() && T.stream().sessionId === TERM.id);
    const stream = T.stream();
    T.server.sessions = [SDK, SDK2, TERM];
    await T.refreshSessions();
    await settle();
    check('and back to the terminal', !T.doc.getElementById('app').classList.contains('agent-active'));
    check('closing the subscription', stream.closed === true);
  }

  // -------------------------------------------------------------------------
  console.log('\nA replay renders once, as one batch:');
  {
    const T = load();
    const stream = await openSDK(T);
    T.flushFrames();
    const base = T.agentRenderCount;
    seq = 0;
    replay(stream, [
      started('t1', 0), upsert(user('u1', 't1', 'Hello')),
      upsert(thought('r1', 't1', 'Planning')), upsert(bash('b1', 't1', 'ls -la', 'completed', 'a\nb')),
      upsert(reply('a1', 't1', 'Done.')), completed('t1', 5000, 'completed', 5000),
    ]);
    eq('no render until a frame', T.agentRenderCount, base);
    T.flushFrames();
    eq('one render for the whole replay', T.agentRenderCount, base + 1);
    check('the reply is drawn', texts(T, '.agent-assistant').join('') === 'Done.');
    // Live updates in one frame coalesce.
    live(stream, started('t2', 6000));
    live(stream, upsert(user('u2', 't2', 'Next')));
    live(stream, upsert(reply('a2', 't2', 'Wor', 'running')));
    eq('one frame queued for three live events', T.pendingFrames(), 1);
    T.flushFrames();
    eq('one render for them', T.agentRenderCount, base + 2);
  }

  // -------------------------------------------------------------------------
  console.log('\nA snapshot renders once; a reset or reconnect loses and duplicates nothing:');
  {
    const T = load();
    const stream = await openSDK(T);
    T.flushFrames();
    const items = [
      { item: user('u1', 't1', 'First'), ordinal: 1 },
      { item: reply('a1', 't1', 'One'), ordinal: 2 },
      { item: user('u2', 't2', 'Second'), ordinal: 3 },
      { item: reply('a2', 't2', 'Two'), ordinal: 4 },
    ];
    const turns = [
      { turn_id: 't1', status: 'completed', started_at: at(0), ended_at: at(2000), duration_ms: 2000 },
      { turn_id: 't2', status: 'completed', started_at: at(3000), ended_at: at(4000), duration_ms: 1000 },
    ];
    // Out of order on purpose: the view sorts by ordinal.
    const base = T.agentRenderCount;
    snapshot(stream, { items: [items[2], items[0], items[3], items[1]], turns, open_requests: [] });
    T.flushFrames();
    eq('one render for the snapshot', T.agentRenderCount, base + 1);
    eq('rows in ordinal order', texts(T, '.agent-msg'), ['First', 'One', 'Second', 'Two']);
    // agent-events-reset (too_large): the helper resubscribes and crowd sends
    // a snapshot again.
    stream.handlers.onReset && stream.handlers.onReset('too_large', stream);
    snapshot(stream, { items, turns, open_requests: [] });
    T.flushFrames();
    eq('after a reset: the same rows, once each', texts(T, '.agent-msg'), ['First', 'One', 'Second', 'Two']);
    // A reconnect replays from the cursor; an item seen before comes again.
    replay(stream, [upsert(reply('a2', 't2', 'Two')), started('t3', 5000), upsert(user('u3', 't3', 'Third'))]);
    T.flushFrames();
    eq('after a reconnect: nothing duplicated, the new row added',
      texts(T, '.agent-msg'), ['First', 'One', 'Second', 'Two', 'Third']);
    const ids = [...log(T).querySelectorAll('[data-item-id]')].map((n) => n.dataset.itemId);
    eq('every item drawn once', ids.length, new Set(ids).size);
  }

  // -------------------------------------------------------------------------
  console.log('\nStreaming markdown keeps finished blocks\' nodes:');
  {
    const T = load();
    vm.runInContext(fs.readFileSync(path.join(WEB, 'markdown-it.min.js'), 'utf8'), T.ctx);
    const stream = await openSDK(T);
    replay(stream, [started('t1', 0), upsert(user('u1', 't1', 'Write'))]);
    T.flushFrames();
    const parts = ['# Title\n\nFirst paragraph with **bold**.', '\n\n- one\n- two', '\n\nLast par', 'agraph grows'];
    let text = '';
    const snaps = [];
    for (const part of parts) {
      text += part;
      live(stream, upsert(reply('a1', 't1', text, 'running')));
      T.flushFrames();
      snaps.push([...log(T).querySelectorAll('.agent-assistant .agent-md-block')]);
    }
    const bubble = log(T).querySelector('.agent-assistant');
    check('streamed text is formatted markdown', !!bubble.querySelector('h1') && !!bubble.querySelector('strong') && !!bubble.querySelector('li'));
    // A block is finished once the next one starts; from then on it keeps its
    // node. (A list marker after a blank line may continue a list above, so
    // the paragraph and the list stay one block.)
    eq('the text is cut into three blocks', snaps[3].length, 3);
    check('the heading block keeps its node across every delta', snaps[0][0] === snaps[3][0]);
    check('the paragraph + list block keeps its node once finished', snaps[2][1] === snaps[3][1]);
    check('only the last block was redrawn', snaps[2][2] !== snaps[3][2] && snaps[2][2].parentNode === null);
    check('the bubble shows it is streaming', bubble.classList.contains('streaming'));
    live(stream, upsert(reply('a1', 't1', text, 'completed')));
    T.flushFrames();
    check('done: rendered whole, no longer streaming',
      !bubble.classList.contains('streaming') && !!log(T).querySelector('.agent-assistant h1'));
    // A reference definition ties blocks together: the whole text renders.
    const refText = 'See [the docs][d].\n\nMore text.\n\n[d]: https://example.com';
    live(stream, upsert(reply('a2', 't1', refText, 'running')));
    T.flushFrames();
    const refBubble = log(T).querySelectorAll('.agent-assistant')[1];
    check('a reference definition renders whole (no blocks)', refBubble.querySelectorAll('.agent-md-block').length === 0);
    const link = refBubble.querySelector('a');
    check('and its link resolves', !!link && link.getAttribute('href') === 'https://example.com'
      && link.getAttribute('target') === '_blank');
    live(stream, upsert(reply('a3', 't1', '<script>alert(1)</script> [x](javascript:alert(1))', 'completed')));
    T.flushFrames();
    const unsafe = log(T).querySelectorAll('.agent-assistant')[2];
    check('raw HTML is escaped', !unsafe.querySelector('script'));
    check('a javascript: link is not a link', !unsafe.querySelector('a'));
  }

  // -------------------------------------------------------------------------
  console.log('\nCopy on messages and code blocks (crow#1739):');
  {
    const T = load();
    vm.runInContext(fs.readFileSync(path.join(WEB, 'markdown-it.min.js'), 'utf8'), T.ctx);
    T.ctx.__copied = [];
    vm.runInContext('copyToClipboard = (t) => __copied.push(t)', T.ctx);
    const copied = T.ctx.__copied;
    const { window, doc } = { window: T.window, doc: T.doc };
    const rightClick = (node) => {
      const ev = new window.MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: 5, clientY: 5 });
      node.dispatchEvent(ev);
      return ev;
    };
    const menu = () => [...doc.querySelectorAll('.ctx-menu .ctx-item')].map((i) => i.textContent);
    const SRC = '# Title\n\n- **one**\n- two\n\n```swift\nlet x = 1\nprint(x)\n```\n\nDone.';
    const stream = await openSDK(T);
    replay(stream, [started('t1', 0), upsert(user('u1', 't1', 'Use `rg`')), upsert(reply('a1', 't1', SRC))]);
    T.flushFrames();
    const uB = log(T).querySelector('.agent-user');
    const aB = log(T).querySelector('.agent-assistant');
    check('each message has a message Copy',
      !!uB.querySelector(':scope > .agent-msg-actions > .chat-msg-copy') && !!aB.querySelector(':scope > .agent-msg-actions > .chat-msg-copy'));
    check('the chip row is first in the message, then the body',
      [uB, aB].every((b) => b.firstElementChild.classList.contains('agent-msg-actions')
        && b.children[1].classList.contains('agent-msg-body')));
    const aCopy = aB.querySelector('.chat-msg-copy');
    aCopy.click();
    eq('the reply\'s Copy puts its source markdown on the clipboard', copied.pop(), SRC);
    check('and reads Copied', aCopy.classList.contains('copied') && aCopy.getAttribute('aria-label') === 'Copied');
    uB.querySelector('.chat-msg-copy').click();
    eq('your message copies its text as written', copied.pop(), 'Use `rg`');
    const codeCopies = aB.querySelectorAll('.chat-code-block > .chat-code-copy');
    eq('the fenced block gets one Copy', codeCopies.length, 1);
    codeCopies[0].click();
    eq('code Copy copies only the block body (no fences, no lang, no trailing newline)', copied.pop(), 'let x = 1\nprint(x)');
    check('copy controls add no text to the message', !/Copy/.test(aB.textContent)
      && aB.querySelector('.agent-msg-body').textContent === aB.textContent
      && uB.textContent === 'Use `rg`');
    check('the chip is shown once the reply is whole', window.getComputedStyle(aCopy).display !== 'none');

    // Right-click: Copy as markdown, plus Copy when text is selected inside.
    const ev = rightClick(aB);
    eq('right-click offers Copy as markdown (no Copy without a selection)', menu(), ['Copy as markdown']);
    check('in place of the browser\'s menu', ev.defaultPrevented);
    doc.querySelector('.ctx-menu .ctx-item').click();
    eq('Copy as markdown copies the source', copied.pop(), SRC);
    window.getSelection().selectAllChildren(aB.querySelector('h1'));
    rightClick(aB);
    eq('with a selection in the message, right-click also offers Copy', menu(), ['Copy', 'Copy as markdown']);
    doc.querySelector('.ctx-menu .ctx-item').click();
    eq('Copy copies the selected text', copied.pop(), 'Title');
    window.getSelection().removeAllRanges();
    rightClick(uB);
    doc.querySelector('.ctx-menu .ctx-item').click();
    eq('your message\'s Copy as markdown is its text', copied.pop(), 'Use `rg`');
    T.media.coarse = true;
    const touch = rightClick(aB);
    check('no menu on touch (a long press starts a selection)', !doc.querySelector('.ctx-menu') && !touch.defaultPrevented);
    T.media.coarse = false;

    // Streaming: each block re-renders as it changes; a code block keeps one
    // Copy throughout, and the message's Copy waits for the whole reply.
    const parts = ['```sh\nmake', ' test\n```', '\n\nThen this:\n\n```js\nrun()\n```', '\n\nDone.'];
    let text = '';
    const counts = [];
    const firstCopies = [];
    for (const part of parts) {
      text += part;
      live(stream, upsert(reply('a2', 't1', text, 'running')));
      T.flushFrames();
      const b = log(T).querySelectorAll('.agent-assistant')[1];
      counts.push(b.querySelectorAll('.chat-code-copy').length);
      firstCopies.push(b.querySelector('.chat-code-copy'));
    }
    const sB = log(T).querySelectorAll('.agent-assistant')[1];
    eq('one Copy per code block at every step, never two', counts, [1, 1, 2, 2]);
    check('a finished code block keeps its Copy across later deltas', firstCopies[2] === firstCopies[3] && firstCopies[3].isConnected);
    check('the reply is drawn in blocks', sB.querySelectorAll('.agent-md-block').length >= 3);
    sB.querySelectorAll('.chat-code-copy')[1].click();
    eq('a streamed code block copies its own body', copied.pop(), 'run()');
    // The streaming hide is for the message Copy only: a code block's Copy
    // shows (and works) as soon as the block does.
    check('code-block Copy stays shown while the reply streams',
      [...sB.querySelectorAll('.chat-code-copy')].every((b) => window.getComputedStyle(b).display !== 'none'));
    const sCopy = sB.querySelector(':scope > .agent-msg-actions > .chat-msg-copy');
    check('the message Copy is hidden while the reply streams', window.getComputedStyle(sCopy).display === 'none');
    const streamingClick = rightClick(sB);
    check('and right-click is the browser\'s own until it is done', !doc.querySelector('.ctx-menu') && !streamingClick.defaultPrevented);
    live(stream, upsert(reply('a2', 't1', text, 'completed')));
    T.flushFrames();
    check('the same node, now whole', log(T).querySelectorAll('.agent-assistant')[1] === sB && !sB.classList.contains('streaming'));
    eq('done: still one Copy per code block', sB.querySelectorAll('.chat-code-copy').length, 2);
    eq('and one message Copy', sB.querySelectorAll('.chat-msg-copy').length, 1);
    check('which shows now', window.getComputedStyle(sCopy).display !== 'none');
    sCopy.click();
    eq('and copies the whole reply', copied.pop(), text);
    // A later item redraws the log: the reply's controls aren't doubled.
    live(stream, upsert(user('u2', 't1', 'Thanks')));
    T.flushFrames();
    const again = log(T).querySelectorAll('.agent-assistant')[1];
    eq('a redraw adds no Copy', [again.querySelectorAll('.chat-code-copy').length, again.querySelectorAll('.chat-msg-copy').length], [2, 1]);

    // The time (#1738) and Copy share one chip row; a redraw that moves the
    // time from when the reply began to when it finished keeps the same Copy.
    live(stream, upsert(Object.assign(reply('a4', 't1', 'Timed', 'running'), { started_at: at(1000) })));
    T.flushFrames();
    const tB = log(T).querySelectorAll('.agent-assistant')[2];
    const tCopy = tB.querySelector('.chat-msg-copy');
    live(stream, upsert(Object.assign(reply('a4', 't1', 'Timed reply'), { started_at: at(1000), completed_at: at(5000) })));
    T.flushFrames();
    const tRow = tB.querySelector(':scope > .agent-msg-actions');
    eq('one row: the time, then Copy', [...tRow.children].map((n) => n.className),
      ['chat-msg-time', 'chat-chip chat-copy chat-msg-copy']);
    check('the time is when it finished', tRow.querySelector('.chat-msg-time').getAttribute('datetime') === at(5000));
    check('and the Copy chip is the one drawn while it streamed', tB.querySelector('.chat-msg-copy') === tCopy);
    tCopy.click();
    eq('which copies the finished text', copied.pop(), 'Timed reply');

    // A reply with no text yet has nothing to copy.
    live(stream, upsert(reply('a3', 't1', '', 'completed')));
    T.flushFrames();
    const empty = log(T).querySelectorAll('.agent-assistant')[3];
    check('an empty reply shows no Copy', empty.querySelector('.agent-msg-actions').hidden
      && window.getComputedStyle(empty.querySelector('.agent-msg-actions')).display === 'none');
  }

  // -------------------------------------------------------------------------
  console.log('\nThinking rows and the live Thinking row:');
  {
    const T = load();
    T.sessions = [Object.assign({}, SDK, { working_since: new Date().toISOString(), doing_now: 'Thinking' }), SDK2, TERM];
    const stream = await openSDK(T);
    replay(stream, [started('t1', 0), upsert(user('u1', 't1', 'Hi'))]);
    T.flushFrames();
    const thinking = log(T).querySelector('.agent-thinking-live.shimmer');
    check('a run with nothing in progress shows a live Thinking row', !!thinking && T.window.getComputedStyle(thinking).visibility !== 'hidden');
    live(stream, upsert(thought('r1', 't1', 'Let me look\nat the code', 'running')));
    T.flushFrames();
    const r = log(T).querySelector('.agent-reasoning');
    check('a running reasoning item reads Thinking', !!r && r.querySelector('.agent-row-label').textContent === 'Thinking');
    check('with its first line as a preview', r.querySelector('.agent-row-preview').textContent === 'Let me look');
    const waiting = log(T).querySelector('.agent-thinking-live');
    check('and the live row stands by: in its place, unseen (crow#1898)', waiting === thinking && log(T).lastElementChild === waiting
      && T.window.getComputedStyle(waiting).visibility === 'hidden');
    live(stream, upsert(thought('r1', 't1', 'Let me look\nat the code', 'completed')));
    T.flushFrames();
    check('done, the live row shows again, the same node', log(T).querySelector('.agent-thinking-live') === thinking
      && !thinking.classList.contains('standby'));
    check('and the reasoning row kept its node', log(T).querySelector('.agent-reasoning') === r);
    eq('done, it reads Thought', log(T).querySelector('.agent-reasoning .agent-row-label').textContent, 'Thought');
    live(stream, upsert(thought('r2', 't1', '', 'completed')));
    live(stream, upsert(reply('a1', 't1', 'ok', 'completed')));
    T.flushFrames();
    const empty = [...log(T).querySelectorAll('.agent-reasoning')].pop();
    check('a reasoning item with no text shows the label only', empty.tagName === 'DIV' && empty.textContent === 'Thought');
    // An approval is pending: the live row stops shimmering.
    live(stream, { type: 'request.opened', session_seq: ++seq, payload: { request_id: 'q1', kind: 'command_approval' } });
    T.flushFrames();
    const still = log(T).querySelector('.agent-thinking-live');
    check('while an approval is pending the Thinking row does not shimmer', !!still && !still.classList.contains('shimmer'));
    // A reply streams: no Thinking row.
    live(stream, { type: 'request.resolved', session_seq: ++seq, payload: { request_id: 'q1' } });
    live(stream, upsert(reply('a2', 't1', 'Writ', 'running')));
    T.flushFrames();
    check('a streaming reply hides the live Thinking row', log(T).querySelector('.agent-thinking-live').classList.contains('standby'));
  }

  // -------------------------------------------------------------------------
  console.log('\nThe status line is the one working indicator (crow#1687):');
  {
    const T = load();
    const now = Date.UTC(2026, 11, 8, 12, 0, 0);
    T.setNow(now);
    const since = new Date(now - 65000).toISOString();
    T.sessions = [Object.assign({}, SDK, { working_since: since, doing_now: 'Running ls' }), SDK2, TERM];
    const stream = await openSDK(T);
    replay(stream, [started('t1', 0), upsert(user('u1', 't1', 'Go')), upsert(bash('b1', 't1', 'ls', 'running'))]);
    T.flushFrames();
    check('the main log has no "Working for" row during a run', !log(T).querySelector('.agent-working'));
    const status = T.doc.getElementById('agent-status');
    const doing = () => { const n = status.querySelector('.agent-status-doing'); return n ? n.textContent : null; };
    const timer = () => { const n = status.querySelector('.agent-timer[data-since]'); return n ? n.textContent : null; };
    check('the status line is shown', status.classList.contains('active'));
    eq('it shows doing_now', doing(), 'Running ls');
    eq('and the timer', timer(), '1m 05s');
    const before = rows(T);
    const tickers = T.intervals.filter((i) => i.ms === 1000 && i.fn);
    eq('one shared one-second tick', tickers.length, 1);
    // A sidebar row's Working pill (session-row.js) asks for the same ticker:
    // still one interval, and it moves the row's timer too.
    const pill = vm.runInContext(`sdkPillNode({ kind: 'working', label: 'Working', color: 'x', since: ${JSON.stringify(since)} })`, T.ctx);
    T.doc.getElementById('sidebar').appendChild(pill);
    eq('a sidebar pill shares it', T.intervals.filter((i) => i.ms === 1000 && i.fn).length, 1);
    T.setNow(now + 1000);
    tickers[0].fn();
    eq('a tick moves the status timer', timer(), '1m 06s');
    eq('and the sidebar pill\'s', pill.querySelector('.sdk-elapsed').textContent, '1m 06s');
    check('and the log keeps its nodes', rows(T).every((n, i) => n === before[i]) && rows(T).length === before.length);
    eq('without a render', T.pendingFrames(), 0);
    // Hidden page: the tick skips.
    Object.defineProperty(T.doc, 'hidden', { configurable: true, get: () => true });
    T.setNow(now + 5000);
    tickers[0].fn();
    eq('a hidden page keeps the old text', timer(), '1m 06s');
    Object.defineProperty(T.doc, 'hidden', { configurable: true, get: () => false });
    // The run ends: it folds, and still no "Working for" row.
    live(stream, upsert(bash('b1', 't1', 'ls', 'completed', 'README.md')));
    live(stream, upsert(reply('a1', 't1', 'Done.', 'completed')));
    live(stream, completed('t1', 6000, 'completed', 6000));
    T.server.sessions = [Object.assign({}, SDK, { working_since: null, doing_now: null }), SDK2, TERM];
    await T.refreshSessions();
    T.flushFrames();
    check('the finished run folds into "Worked for"', texts(T, '.agent-fold-label').some((t) => t.startsWith('Worked for')));
    check('with no "Working for" row', !log(T).querySelector('.agent-working'));
    eq('idle, an empty status line', status.textContent, '');
    check('and it is hidden', !status.classList.contains('active'));
    pill.remove();
    check('no timer is left in the view', !T.doc.querySelector('#agent-view [data-since]'));
    // The sidebar's redraw may have stopped it already; else the next tick does.
    if (tickers[0].fn) tickers[0].fn();
    check('no timer left: the shared tick stops', !tickers[0].fn);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe status line before the first turn event (crow#1687):');
  {
    const T = load();
    const now = Date.UTC(2026, 11, 8, 12, 0, 0);
    T.setNow(now);
    const since = new Date(now - 65000).toISOString();
    const earlier = new Date(now - 120000).toISOString();
    // A run that ended before the session went busy again doesn't count.
    T.sessions = [Object.assign({}, SDK, { working_since: since, doing_now: null }), SDK2, TERM];
    const stream = await openSDK(T);
    replay(stream, [
      { type: 'turn.started', session_seq: ++seq, at: earlier, payload: { turn_id: 't0', status: 'running' } },
      upsert(user('u0', 't0', 'Earlier')), upsert(reply('a0', 't0', 'ok', 'completed')),
      { type: 'turn.completed', session_seq: ++seq, at: earlier, payload: { turn_id: 't0', status: 'completed', duration_ms: 1000 } },
    ]);
    T.flushFrames();
    const status = T.doc.getElementById('agent-status');
    const doing = () => { const n = status.querySelector('.agent-status-doing'); return n ? n.textContent : null; };
    const timer = () => { const n = status.querySelector('.agent-timer[data-since]'); return n ? n.textContent : null; };
    check('the log shows the live Thinking row', !!log(T).querySelector('.agent-thinking-live'));
    check('and no "Working for" row', !log(T).querySelector('.agent-working'));
    check('the status line is shown', status.classList.contains('active'));
    eq('it reads Working, though crowd has no doing_now yet', doing(), 'Working');
    eq('with the timer', timer(), '1m 05s');
    const tickers = T.intervals.filter((i) => i.ms === 1000 && i.fn);
    eq('one shared one-second tick', tickers.length, 1);
    T.setNow(now + 1000);
    tickers[0].fn();
    eq('which moves it', timer(), '1m 06s');
    // The first turn event lands and crowd names the step.
    live(stream, started('t1', 0));
    T.server.sessions = [Object.assign({}, SDK, { working_since: since, doing_now: 'Thinking' }), SDK2, TERM];
    await T.refreshSessions();
    T.flushFrames();
    eq('then it shows doing_now', doing(), 'Thinking');
    const pulse = status.querySelector('.agent-working-dot');
    const watcher = new T.window.MutationObserver(() => {});
    watcher.observe(status, { childList: true });
    T.server.sessions = [Object.assign({}, SDK, { working_since: since, doing_now: 'Running make' }), SDK2, TERM];
    await T.refreshSessions();
    await settle();
    eq('and follows it', doing(), 'Running make');
    check('its dot is the same node, never taken out (crow#1898)', !!pulse && status.querySelector('.agent-working-dot') === pulse
      && !watcher.takeRecords().some((m) => [...m.removedNodes].includes(pulse)));
    T.server.sessions = [Object.assign({}, SDK, { working_since: since, doing_now: 'Thinking' }), SDK2, TERM];
    await T.refreshSessions();
    await settle();
    check('and the main log still has no "Working for" row', !log(T).querySelector('.agent-working'));
    // The turn ends before list-sessions catches up: not "Working" any more.
    live(stream, completed('t1', 2000, 'completed', 2000));
    T.server.sessions = [Object.assign({}, SDK, { working_since: since, doing_now: null }), SDK2, TERM];
    await T.refreshSessions();
    T.flushFrames();
    eq('a turn that ended since the session went busy: an empty status line', status.textContent, '');
  }

  // -------------------------------------------------------------------------
  console.log('\nTool groups:');
  {
    const T = load();
    T.sessions = [Object.assign({}, SDK, { working_since: new Date().toISOString(), doing_now: 'Running swift' }), SDK2, TERM];
    const stream = await openSDK(T);
    replay(stream, [
      started('t1', 0), upsert(user('u1', 't1', 'Build')),
      upsert(bash('b1', 't1', 'ls', 'completed', 'README.md')),
    ]);
    T.flushFrames();
    const single = log(T).querySelector('.agent-tool');
    check('a single call renders in place', !!single && !log(T).querySelector('.agent-group'));
    // Bash draws as a typed command row (agent-tools.js, crow#1628).
    eq('it shows its command', single.querySelector('.agent-tool-target').textContent, 'ls');
    live(stream, upsert(edit('e1', 't1', '/r/a.swift')));
    live(stream, upsert(bash('b2', 't1', 'cd x && swift build', 'running')));
    T.flushFrames();
    const groups = log(T).querySelectorAll('.agent-group');
    eq('adjacent calls of one run make one group', groups.length, 1);
    const g = groups[0];
    eq('the live group\'s header is the doing-now text', g.querySelector('.agent-row-label').textContent, 'Running swift');
    check('it is marked live', g.classList.contains('live'));
    live(stream, upsert(bash('b2', 't1', 'cd x && swift build', 'completed', 'Build complete!')));
    live(stream, upsert(edit('e2', 't1', '/r/b.swift')));
    live(stream, upsert(bash('b3', 't1', 'swift test', 'failed', 'error: 1 failed', { is_error: true })));
    live(stream, upsert(reply('a1', 't1', 'Mostly done.', 'running')));
    T.flushFrames();
    const g2 = log(T).querySelector('.agent-group');
    eq('a finished group names its top actions', g2.querySelector('.agent-row-label').textContent, 'Ran 3 commands, edited 2 files');
    check('a failed call marks its group', g2.classList.contains('failed'));
    g2.open = true;
    const calls = g2.querySelectorAll('.agent-group-body > .agent-row');
    eq('expanding lists each call', calls.length, 5);
    check('with its input', calls[2].querySelector('.agent-tool-target').textContent === 'cd x && swift build');
    check('and its output in a <pre>', calls[2].querySelector('pre.agent-output').textContent === 'Build complete!');
    check('a failed call shows Failed', calls[4].textContent.includes('Failed'));
    // The open state survives a redraw of the group.
    live(stream, upsert(reply('a1', 't1', 'Mostly done. More', 'running')));
    T.flushFrames();
    check('an opened group stays open', log(T).querySelector('.agent-group').open === true);
    // A run boundary starts a new group.
    const M = T.agentBuildTimeline({ entries: [
      bash('x1', 'tA', 'ls'), bash('x2', 'tA', 'pwd'), bash('y1', 'tB', 'ls'), bash('y2', 'tB', 'pwd'),
    ], turns: new Map() });
    eq('a new turn starts a new group', M.filter((r) => r.type === 'tool-group').length, 2);
    const sub = T.agentBuildTimeline({ entries: [
      bash('x1', 'tA', 'ls'),
      { item_id: 'k1', turn_id: 'tA', kind: 'tool_call', tool_kind: 'task', tool_name: 'Task', status: 'completed', input: {} },
      bash('x2', 'tA', 'pwd'),
    ], turns: new Map() });
    eq('a subagent launch never shares a group', sub.map((r) => r.type), ['tool', 'subagent', 'tool']);
  }

  // -------------------------------------------------------------------------
  console.log('\nFinished runs fold:');
  {
    const T = load();
    const stream = await openSDK(T);
    replay(stream, [
      started('t1', 0), upsert(user('u1', 't1', 'Do it')),
      upsert(thought('r1', 't1', 'hmm')), upsert(bash('b1', 't1', 'ls')), upsert(bash('b2', 't1', 'pwd')),
      upsert(reply('a1', 't1', 'All done.')), completed('t1', 65000, 'completed', 65000),
      started('t2', 70000), upsert(user('u2', 't2', 'Again')), upsert(bash('b3', 't2', 'make')),
      completed('t2', 82000, 'interrupted', 12000),
      started('t3', 90000), upsert(user('u3', 't3', 'Now')), upsert(bash('b4', 't3', 'git status', 'running')),
    ]);
    T.flushFrames();
    const folds = log(T).querySelectorAll(':scope > .agent-fold');
    eq('two finished runs, two folds', folds.length, 2);
    eq('a completed run folds into "Worked for"', folds[0].querySelector('.agent-fold-label').textContent, 'Worked for 1m 05s');
    eq('an interrupted run reads "You stopped after"', folds[1].querySelector('.agent-fold-label').textContent, 'You stopped after 12s');
    const top = rows(T);
    const finalReply = log(T).querySelector(':scope > .agent-assistant');
    check('the final reply stays outside the fold', !!finalReply && finalReply.textContent === 'All done.'
      && top.indexOf(finalReply) === top.indexOf(folds[0]) + 1);
    check('folds start closed', !folds[0].open);
    folds[0].querySelector('summary').click();
    check('a click expands the fold', folds[0].open === true);
    check('it holds the run\'s work', !!folds[0].querySelector('.agent-group') && !!folds[0].querySelector('.agent-group-body'));
    check('the active run never folds', !!log(T).querySelector(':scope > .agent-tool.live'));
    // Work after a steer folds under "Continued for".
    const steered = T.agentBuildTimeline({
      entries: [
        user('u1', 't1', 'Start'), bash('b1', 't1', 'ls'),
        user('s1', 't1', 'Also this', { delivery: 'steer', started_at: at(30000) }),
        bash('b2', 't1', 'pwd'), reply('a1', 't1', 'Both done.'),
      ],
      turns: new Map([['t1', { status: 'completed', started_at: at(0), ended_at: at(45000), duration_ms: 45000 }]]),
    });
    eq('a steered run: worked, the steer, continued, the reply', steered.map((r) => r.type + (r.label ? ':' + r.label : '')),
      ['user', 'fold:Worked for 30s', 'user', 'fold:Continued for 15s', 'assistant']);
  }

  // -------------------------------------------------------------------------
  console.log('\nEarlier turns read back from the transcript (crow#1686):');
  {
    // What a runner started with import_history sends: the contract's golden.
    const IMPORTED = JSON.parse(fs.readFileSync(path.join(__dirname,
      '../../CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/imported-history.json'), 'utf8'))
      .map((e) => Object.assign({}, e, { session_seq: e.runner_seq }));
    const PROMPTS = ['Why does `swift build` fail?', 'Fix it, and ask a subagent to run the tests.'];
    const REPLIES = ['`Server.swift` calls `route` before it is declared: line 12 needs `self.route`.',
      'Fixed `Server.swift`; the build passes and all 42 tests pass.'];
    const checkImported = (T, how) => {
      check(how + ': no "No messages yet"', !log(T).textContent.includes('No messages yet'));
      eq(how + ': the operator\'s messages', texts(T, ':scope > .agent-user .agent-msg-body'), PROMPTS);
      const folds = [...log(T).querySelectorAll(':scope > .agent-fold')];
      eq(how + ': each turn is a finished run, folded', folds.map((f) => f.querySelector('.agent-fold-label').textContent),
        ['Worked for 12s', 'Worked for 38s']);
      check(how + ': folded shut', folds.every((f) => !f.open));
      eq(how + ': each final reply outside its fold', texts(T, ':scope > .agent-assistant'), REPLIES);
      check(how + ': nothing reads working', !log(T).querySelector('.agent-working') && !log(T).querySelector('.live'));
      check(how + ': no approval card', !log(T).querySelector('.agent-request'));
      // crow#1738: read-back items carry their records' own times.
      const msgs = [...log(T).querySelectorAll(':scope > .agent-user, :scope > .agent-assistant')];
      check(how + ': each message shows its time', msgs.length === 4 && msgs.every((n) => {
        const time = n.querySelector(':scope > .agent-msg-actions > time.chat-msg-time');
        const item = [...IMPORTED].reverse().find((e) => e.type === 'item.upserted' && e.payload.item_id === n.dataset.itemId);
        const want = item && (n.classList.contains('agent-user') ? item.payload.started_at : item.payload.completed_at);
        return !!time && !!want && time.getAttribute('datetime') === new Date(want).toISOString();
      }));
    };

    const T = load();
    replay(await openSDK(T), IMPORTED);
    T.flushFrames();
    checkImported(T, 'replayed');
    const turns = [...T.agentView.turns.values()];
    check('the view keeps that the turns were imported', turns.length === 2 && turns.every((t) => t.imported === true));

    // A client that opens later gets crowd's snapshot: the same turns.
    const T2 = load();
    const items = new Map();
    for (const e of IMPORTED) if (e.type === 'item.upserted') items.set(e.payload.item_id, e.payload);
    const turnRows = IMPORTED.filter((e) => e.type === 'turn.completed').map((e) => ({
      turn_id: e.payload.turn_id, status: e.payload.status, imported: true,
      started_at: IMPORTED.find((s) => s.type === 'turn.started' && s.payload.turn_id === e.payload.turn_id).at,
      ended_at: e.at, duration_ms: e.payload.duration_ms, usage: e.payload.usage,
    }));
    snapshot(await openSDK(T2), {
      items: [...items.values()].map((item, i) => ({ item, ordinal: i + 1 })), turns: turnRows, open_requests: [],
    });
    T2.flushFrames();
    checkImported(T2, 'from a snapshot');
  }

  // -------------------------------------------------------------------------
  console.log('\nUnknown item types:');
  {
    const T = load();
    const stream = await openSDK(T);
    let threw = null;
    try {
      replay(stream, [
        started('t1', 0), upsert(user('u1', 't1', 'Hi')),
        upsert({ item_id: 'z1', turn_id: 't1', kind: 'hologram', status: 'completed', text: 'from the future' }),
        upsert({ item_id: 'z2', turn_id: 't1', kind: 'fold', status: 'completed' }),
        upsert({ item_id: 'z3', turn_id: 't1', kind: 'assistant_message', status: 'completed', text: 'sub', parent_item_id: 'k1' }),
      ]);
      T.flushFrames();
    } catch (e) { threw = e; }
    check('nothing is thrown', threw === null);
    const generic = log(T).querySelectorAll('.agent-generic');
    eq('each draws a one-line generic row', generic.length, 2);
    check('naming its kind', generic[0].textContent.includes('hologram') && generic[0].textContent.includes('from the future'));
    // crow#1629: a subagent's own items draw only in its thread; its launch
    // (not loaded here) gets a stand-in row that opens it.
    check('a subagent\'s own item is not drawn in the main thread', !log(T).querySelector('[data-item-id="z3"]'));
    check('its unloaded launch gets a stand-in row', !!log(T).querySelector('.agent-subagent[data-item-id="k1"]'));
    // A renderer that throws falls back to the generic row.
    T.agentRowRenderers().hologram = () => { throw new Error('boom'); };
    const origError = T.window.console.error;
    T.window.console.error = () => {};
    live(stream, upsert({ item_id: 'z4', turn_id: 't1', kind: 'hologram', status: 'completed', text: 'again' }));
    let threw2 = null;
    try { T.flushFrames(); } catch (e) { threw2 = e; }
    T.window.console.error = origError;
    check('a renderer that throws falls back to a generic row', threw2 === null && log(T).querySelectorAll('.agent-generic').length >= 3);
  }

  // -------------------------------------------------------------------------
  console.log('\nMessage times, as in Chat (crow#1738):');
  {
    const T = load();
    const stream = await openSDK(T);
    const timeOf = (n) => n && n.querySelector(':scope > .agent-msg-actions > time.chat-msg-time');
    const row = (id) => log(T).querySelector('[data-item-id="' + id + '"]');
    replay(stream, [
      started('t1', 0),
      upsert(user('u1', 't1', 'Hello there', { started_at: at(0), completed_at: at(0) })),
      upsert(Object.assign(reply('a1', 't1', 'Thinking it **over**', 'running'), { started_at: at(2000) })),
    ]);
    T.flushFrames();
    const u = row('u1');
    const uTime = timeOf(u);
    check('your message shows when it was sent', !!uTime && uTime.getAttribute('datetime') === at(0));
    check('in the chip row before the body', u.firstElementChild.classList.contains('agent-msg-actions')
      && u.firstElementChild.nextElementSibling.classList.contains('agent-msg-body'));
    check('formatted as Chat formats it', uTime.dataset.time === T.chatMessageTime(at(0)).time
      && uTime.title === T.chatMessageTime(at(0)).full);
    check('the time adds no text (selection and copy stay clean)',
      !uTime.textContent && u.textContent === 'Hello there');
    let a = row('a1');
    check('a streaming reply shows when it began', timeOf(a) && timeOf(a).getAttribute('datetime') === at(2000));
    check('its text still draws into the body', a.querySelector(':scope > .agent-msg-body').textContent.includes('Thinking it'));
    timeOf(a).click();
    check('a tap shows the full date (phone)', timeOf(a).classList.contains('full'));
    live(stream, upsert(Object.assign(reply('a1', 't1', 'Thinking it **over** still', 'running'), { started_at: at(2000) })));
    T.flushFrames();
    check('a streaming redraw keeps the node and the tapped full date', row('a1') === a && timeOf(a).classList.contains('full'));
    live(stream, upsert(Object.assign(reply('a1', 't1', 'Done thinking.'), { started_at: at(2000), completed_at: at(9000) })));
    live(stream, completed('t1', 9000, 'completed', 9000));
    T.flushFrames();
    a = row('a1');
    check('once finished, the reply shows when it finished', timeOf(a).getAttribute('datetime') === at(9000)
      && a.querySelectorAll('.chat-msg-time').length === 1);
    eq('its text is only the reply', a.textContent, 'Done thinking.');

    // No time, an unreadable one, or the epoch a clock with none reads: no
    // time in the row, which holds only Copy (crow#1739).
    live(stream, started('t2', 10000));
    live(stream, upsert(user('u2', 't2', 'No time')));
    live(stream, upsert(Object.assign(user('u3', 't2', 'Epoch', { delivery: 'steer' }), { started_at: new Date(0).toISOString() })));
    live(stream, upsert(Object.assign(reply('a2', 't2', 'Garbled time'), { started_at: 'garbage', completed_at: 'garbage' })));
    T.flushFrames();
    for (const [id, how] of [['u2', 'no time'], ['u3', 'the epoch'], ['a2', 'an unreadable time']]) {
      check(how + ': no time, the row holds only Copy', !!row(id) && !row(id).querySelector('.chat-msg-time')
        && [...row(id).querySelector(':scope > .agent-msg-actions').children].every((n) => n.classList.contains('chat-msg-copy')));
    }
    check('no "Invalid Date" anywhere', !/Invalid/.test(log(T).innerHTML));
    check('a message without a time still has its chip row first, then its body',
      row('u2').firstElementChild.classList.contains('agent-msg-actions')
      && row('u2').children[1].classList.contains('agent-msg-body'));

    // A queued message shows when you sent it, beside "Queued".
    live(stream, upsert(user('u4', 't3', 'Later', { status: 'pending', delivery: 'queue', started_at: at(11000) })));
    T.flushFrames();
    check('a queued message shows when you sent it', timeOf(row('u4')).getAttribute('datetime') === at(11000)
      && row('u4').textContent === 'LaterQueued');

    // The styles: Chat's row, placed for desktop and phone.
    check('the row floats into the top-right corner on desktop',
      /\n\.agent-msg-actions \{[^}]*float: right;/.test(CSS));
    check('shown on hover with a pointer', /@media \(pointer: fine\) \{\s*\.agent-msg:hover > \.agent-msg-actions > \.chat-msg-time/.test(CSS));
    check('under the text on touch and narrow screens',
      /@media \(pointer: coarse\), \(max-width: 720px\) \{[^@]*\.agent-msg > \.agent-msg-actions \{[^}]*float: none; order: 1;/.test(CSS));
    check('your message\'s time is secondary text, not muted',
      CSS.includes('.agent-user .chat-msg-time { color: var(--text-secondary); }'));
  }

  // -------------------------------------------------------------------------
  console.log('\nThe composer:');
  {
    const T = load();
    const stream = await openSDK(T);
    replay(stream, []);
    T.flushFrames();
    const input = T.doc.getElementById('agent-input');
    input.value = 'List the files';
    await T.sendAgentMessage();
    const sends = T.called('send');
    eq('it sends through send', sends.length, 1);
    const { command_id: commandId, ...sent } = sends[0].params;
    eq('as one message to the session', sent, { session_id: SDK.id, text: 'List the files', raw: true });
    check('with a command id (crow#1631)', /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(commandId));
    eq('and clears the composer', input.value, '');
    T.server.send = () => { throw new Error('a request is open'); };
    input.value = 'Second';
    await T.sendAgentMessage();
    eq('a failed send keeps the text', input.value, 'Second');
    const err = T.doc.getElementById('agent-send-error');
    check('and says why', !err.hidden && err.textContent.includes('a request is open'));
    T.server.send = () => ({ sent: true });
    // A draft per session.
    input.value = 'Draft for one';
    input.dispatchEvent(new T.window.Event('input'));
    await openSDK(T, SDK2.id);
    eq('another session opens with its own (empty) draft', input.value, '');
    input.value = 'Draft for two';
    input.dispatchEvent(new T.window.Event('input'));
    await openSDK(T, SDK.id);
    eq('the first session gets its draft back', input.value, 'Draft for one');
    await openSDK(T, SDK2.id);
    eq('and the second its own', input.value, 'Draft for two');
    // Enter rules.
    const key = (opts) => {
      const e = new T.window.KeyboardEvent('keydown', Object.assign({ key: 'Enter', bubbles: true, cancelable: true }, opts));
      input.dispatchEvent(e);
      return e;
    };
    const n0 = T.called('send').length;
    const shift = key({ shiftKey: true });
    check('desktop: Shift+Enter is a newline', !shift.defaultPrevented && T.called('send').length === n0);
    const enter = key({});
    await settle();
    check('desktop: Enter sends', enter.defaultPrevented && T.called('send').length === n0 + 1);
    T.media.coarse = true;
    input.value = 'On a phone';
    const touch = key({});
    await settle();
    check('touch: Enter is a newline', !touch.defaultPrevented && T.called('send').length === n0 + 1);
    T.doc.getElementById('agent-composer').dispatchEvent(new T.window.Event('submit', { cancelable: true }));
    await settle();
    check('touch: the Send button sends', T.called('send').length === n0 + 2);
    T.media.coarse = false;
  }

  // -------------------------------------------------------------------------
  console.log('\nClosing the view unsubscribes:');
  {
    const T = load();
    const stream = await openSDK(T);
    T.selectBoard('tickets');
    check('a board closes the subscription', stream.closed === true);
    check('and drops .agent-active', !T.doc.getElementById('app').classList.contains('agent-active'));
    const s2 = await openSDK(T, SDK2.id);
    const s3 = await openSDK(T, SDK.id);
    check('opening another session closes the last one', s2.closed === true && s3.closed === false);
  }

  // -------------------------------------------------------------------------
  console.log('\nA subscribe error (crow#1677):');
  {
    const T = load();
    const stream = await openSDK(T);
    const placeholder = () => texts(T, '.agent-placeholder').join('');
    stream.handlers.onError(new Error('Too many requests in flight on this connection'), stream);
    T.flushFrames();
    check('a passing error says it is retrying', placeholder() === 'Couldn’t load this session’s events. Retrying…');
    const never = new Error('Session sdk-one has never run on the SDK runtime, so it has no agent events.');
    never.data = { retry: false };
    stream.handlers.onError(never, stream);
    T.flushFrames();
    check('a permanent error says what is wrong, and no "Retrying"',
      placeholder() === 'Couldn’t load this session’s events: ' + never.message);
    replay(stream, []);
    T.flushFrames();
    check('a later sync clears it', !placeholder().includes('Couldn’t load'));
  }

  // -------------------------------------------------------------------------
  console.log('\nPure helpers:');
  {
    const T = load();
    eq('blocks split at blank lines', T.agentMarkdownBlocks('a\n\nb\n\nc'), ['a\n\n', 'b\n\n', 'c']);
    eq('a fence with blank lines stays whole', T.agentMarkdownBlocks('x\n\n```\n1\n\n2\n```\n\ny'), ['x\n\n', '```\n1\n\n2\n```\n\n', 'y']);
    eq('an open fence runs to the end', T.agentMarkdownBlocks('p\n\n```js\ncode\n\nmore'), ['p\n\n', '```js\ncode\n\nmore']);
    eq('list items stay together', T.agentMarkdownBlocks('- a\n\n- b\n\nafter'), ['- a\n\n- b\n\n', 'after']);
    eq('indented continuation stays', T.agentMarkdownBlocks('- a\n\n  more\n\nz'), ['- a\n\n  more\n\n', 'z']);
    eq('a reference definition: whole', T.agentMarkdownBlocks('[a][b]\n\n[b]: http://x'), null);
    eq('raw HTML: whole', T.agentMarkdownBlocks('x\n\n<div>y</div>'), null);
    eq('a footnote: whole', T.agentMarkdownBlocks('x[^1]\n\n[^1]: y'), null);
    eq('a repeated heading: whole', T.agentMarkdownBlocks('# A\n\nx\n\n# A'), null);
    eq('45s', T.agentFormatDuration(45000), '45s');
    eq('1m 05s', T.agentFormatDuration(65000), '1m 05s');
    eq('2h 03m', T.agentFormatDuration((2 * 60 + 3) * 60000), '2h 03m');
    eq('no duration for nonsense', T.agentFormatDuration(-5), '');
    eq('program of a compound command', T.agentProgramName('cd Packages && FOO=1 /usr/bin/swift test'), 'swift');
    eq('Running {program}', T.agentToolLabel(bash('x', 't', 'npm test', 'running')), 'Running npm');
    eq('Ran {program}', T.agentToolLabel(bash('x', 't', 'npm test')), 'Ran npm');
    eq('a failed call', T.agentToolLabel(bash('x', 't', 'npm test', 'failed')), 'Run npm');
    eq('editing a file', T.agentToolLabel(edit('x', 't', '/a/b/c.js', 'running')), 'Editing c.js');
    eq('an MCP tool', T.agentToolLabel({ kind: 'tool_call', status: 'completed', tool_name: 'mcp__corveil__search', tool_kind: 'mcp', input: {} }),
      'Called corveil: search');
    eq('summary: top two actions in first-seen order',
      T.agentGroupSummary([edit('1', 't', '/a'), bash('2', 't', 'ls'), bash('3', 't', 'ls'), edit('4', 't', '/a'),
        { kind: 'tool_call', tool_name: 'Read', tool_kind: 'file_read', input: { file_path: '/z' }, status: 'completed' }]),
      'Edited 1 file, ran 2 commands');
  }

  // -------------------------------------------------------------------------
  console.log('\nThe spike\'s UI is gone:');
  {
    const index = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');
    check('chat-sdk.js is not loaded', !index.includes('chat-sdk.js'));
    check('chat-sdk.js is deleted', !fs.existsSync(path.join(WEB, 'chat-sdk.js')));
    check('rpc.js has no sdk-chat-event branch', !fs.readFileSync(path.join(WEB, 'rpc.js'), 'utf8').includes('sdk-chat-event'));
    const css = fs.readFileSync(path.join(WEB, 'app.css'), 'utf8');
    check('app.css has no spike rules', !/sdk-streaming|sdk-deny|sdk-chat-|sdk-approval/.test(css));
    check('the new scripts load after agent-stream.js',
      index.indexOf('/agent-stream.js') < index.indexOf('/agent-timeline.js')
      && index.indexOf('/agent-timeline.js') < index.indexOf('/agent-view.js'));
    check('the stylesheet loads after app.css',
      index.indexOf('href="/app.css"') < index.indexOf('href="/agent-view.css"'));
    // Phone: finger-sized toggles and a 16px composer (checked in the app too).
    check('fold and group toggles are at least 44px on phones', /\.agent-row > summary, \.agent-fold > summary \{ min-height: 44px; \}/.test(CSS));
    check('the composer text is 16px', /\.compose-box > textarea \{ font-size: 16px/.test(fs.readFileSync(path.join(WEB, 'app.css'), 'utf8')));
  }

  // -------------------------------------------------------------------------
  // crow#1717: jsdom does no layout, so these pin the rules; the look is a
  // browser check.
  console.log('\nMessages fill the column, told apart by color:');
  {
    const rule = (sel) => {
      const i = CSS.indexOf('\n' + sel + ' {');
      return i < 0 ? '' : CSS.slice(i, CSS.indexOf('}', i));
    };
    check('the log is a column of at most 1200px, centered',
      /#agent-log \{[^}]*padding: 16px max\(16px, calc\(\(100% - 1200px\) \/ 2\)\) 8px;/.test(CSS));
    check('no row keeps the old 760px cap', !/760px/.test(CSS));
    const msg = rule('.agent-msg'), user = rule('.agent-user'), reply = rule('.agent-assistant');
    check('your messages and replies both span the column',
      msg.includes('align-self: stretch;') && !/max-width/.test(msg) && !/align-self/.test(user + reply));
    check('they differ by their own skin tokens, not by side',
      user.includes('background: var(--msg-user-bg);') && user.includes('border: 1px solid var(--msg-user-border);')
      && reply.includes('background: var(--msg-assistant-bg);') && reply.includes('border: 1px solid var(--msg-assistant-border);'));
    check('table cells wrap between words, so a wide table scrolls',
      /\.agent-md th, \.agent-md td \{[^}]*overflow-wrap: normal/.test(CSS)
      && /\.agent-md table \{[^}]*overflow-x: auto/.test(CSS));
    check('your message shows no muted text: its meta line is secondary',
      CSS.includes('.agent-user .agent-msg-meta { color: var(--text-secondary); }'));
    const phoneAt = CSS.indexOf('/* ---- Phone: one pane');
    const phone = CSS.slice(phoneAt, CSS.indexOf('\n}', phoneAt));
    check('phones keep full-width messages with the 12px gutter',
      phone.includes('#agent-log { padding: 12px 12px 8px; }') && !/\.agent-msg \{/.test(phone));
  }


  // -------------------------------------------------------------------------
  // crow#1732: the subscribe's snapshot is the main thread's newest page. The
  // view pages back from there, through get-agent-snapshot.
  const ROW = 50;
  // A fake scroll box: every top-level row is ROW px, the box 200 px high.
  function scrollBox(T) {
    const lg = log(T);
    let top = 0;
    const height = () => lg.children.length * ROW;
    Object.defineProperty(lg, 'scrollTop', { configurable: true, get: () => top,
      set: (v) => { top = Math.max(0, Math.min(v, Math.max(0, height() - 200))); } });
    Object.defineProperty(lg, 'scrollHeight', { configurable: true, get: height });
    Object.defineProperty(lg, 'clientHeight', { configurable: true, get: () => 200 });
    // Where the log and each row are on screen: rows ROW apart, from the
    // scroll.
    const rect = T.window.HTMLElement.prototype.getBoundingClientRect;
    T.window.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this === lg) return { top: 0, bottom: 200, height: 200 };
      if (this.parentNode !== lg) return rect.call(this);
      const y = [...lg.children].indexOf(this) * ROW - top;
      return { top: y, bottom: y + ROW, height: ROW };
    };
  }
  function scrollTo(T, top) {
    log(T).scrollTop = top;
    log(T).dispatchEvent(new T.window.Event('scroll'));
  }
  // A page get-agent-snapshot answers with later: { promise, resolve, reject }.
  function deferred() {
    const d = {};
    d.promise = new Promise((resolve, reject) => { d.resolve = resolve; d.reject = reject; });
    return d;
  }
  // Turn n: a prompt and its reply, at ordinals 2n - 1 and 2n, each with its time.
  const exchange = (n) => [
    { item: user('u' + n, 't' + n, n === 1 ? 'Workspace context' : 'Prompt ' + n, { started_at: at(n * 1000) }),
      ordinal: 2 * n - 1, updated_session_seq: 10 * n },
    { item: Object.assign(reply('a' + n, 't' + n, 'Reply ' + n), { started_at: at(n * 1000 + 100), completed_at: at(n * 1000 + 400) }),
      ordinal: 2 * n, updated_session_seq: 10 * n + 1 },
  ];
  const turnRow = (n) => ({ turn_id: 't' + n, status: 'completed', started_at: at(n * 1000), ended_at: at(n * 1000 + 500), duration_ms: 500 });
  const turnsOf = (from, to) => { const out = []; for (let n = from; n <= to; n++) out.push(n); return out; };
  const pageOf = (from, to, more) => ({
    items: turnsOf(from, to).flatMap(exchange), turns: turnsOf(from, to).map(turnRow), open_requests: [], tasks: [],
    has_more_before: more, before_ordinal: more ? 2 * from - 1 : null, thread_id: 'main', snapshot_session_seq: 500,
  });
  const messages = (T) => texts(T, '.agent-msg');
  const expected = (from, to) => turnsOf(from, to).flatMap((n) => [n === 1 ? 'Workspace context' : 'Prompt ' + n, 'Reply ' + n]);

  console.log('\nThe main thread pages back to its start, keeping what is on screen (crow#1732):');
  {
    const T = load();
    const asked = [];
    let next = null;
    T.server.page = (params) => { asked.push(params); next = deferred(); return next.promise; };
    const stream = await openSDK(T);
    scrollBox(T);
    snapshot(stream, pageOf(5, 10, true));
    T.flushFrames();
    eq('the newest page draws', messages(T), expected(5, 10));
    const top = () => rows(T)[0];
    check('its top says older messages are loading', top().classList.contains('agent-history')
      && top().textContent === 'Loading earlier messages…');
    eq('scrolled to the bottom, nothing more is asked for', asked.length, 0);

    // The reader scrolls up to within a screen of the top.
    scrollTo(T, 150);
    eq('one page is asked for, before the oldest loaded', asked.map((p) => [p.thread_id, p.before_ordinal]), [['main', 9]]);
    scrollTo(T, 140);
    scrollTo(T, 120);
    eq('only one page request at a time', asked.length, 1);
    const shown = rows(T)[Math.floor(log(T).scrollTop / ROW)];
    const shownTop = log(T).scrollTop - Math.floor(log(T).scrollTop / ROW) * ROW;
    next.resolve(pageOf(3, 4, true));
    await settle();
    T.flushFrames();
    eq('the older page goes in above', messages(T), expected(3, 10));
    const at2 = Math.floor(log(T).scrollTop / ROW);
    check('what was on screen stays where it was', rows(T)[at2] === shown
      && log(T).scrollTop - at2 * ROW === shownTop);
    eq('the reader is four rows further down', log(T).scrollTop, 120 + 4 * ROW);
    eq('not near the top any more: nothing more asked for', asked.length, 1);

    // The next page fails: a Retry row, and no retry on its own.
    scrollTo(T, 0);
    eq('at the top, the next page is asked for', asked.map((p) => p.before_ordinal), [9, 5]);
    next.reject(new Error('crowd is restarting'));
    await settle();
    T.flushFrames();
    check('a failed page shows a Retry row', top().classList.contains('error')
      && top().textContent.includes('crowd is restarting') && !!top().querySelector('button.agent-history-retry'));
    scrollTo(T, 0);
    eq('scrolling doesn\'t ask again', asked.length, 2);
    top().querySelector('button.agent-history-retry').click();
    eq('Retry asks for the same page', asked.map((p) => p.before_ordinal), [9, 5, 5]);
    T.flushFrames();
    check('saying it is loading again', top().classList.contains('loading'));
    next.resolve(pageOf(1, 2, false));
    await settle();
    T.flushFrames();
    eq('the whole conversation, in order', messages(T), expected(1, 10));
    // crow#1738: older pages' messages carry their times.
    eq('every message, older pages too, shows its time',
      [...log(T).querySelectorAll('.agent-msg')].map((n) => {
        const time = n.querySelector(':scope > .agent-msg-actions > .chat-msg-time');
        return time && time.getAttribute('datetime');
      }),
      turnsOf(1, 10).flatMap((n) => [at(n * 1000), at(n * 1000 + 400)]));
    check('the top marks the start', top().classList.contains('start') && top().textContent === 'Start of conversation');
    check('with the first prompt right under it', rows(T)[1].classList.contains('agent-user')
      && rows(T)[1].textContent === 'Workspace context');
    eq('the first prompt draws as your message', log(T).querySelectorAll('.agent-user').length, 10);
    eq('kept on screen: four rows further down', log(T).scrollTop, 4 * ROW);
    scrollTo(T, 0);
    T.flushFrames();
    eq('at the start, nothing more is asked for', asked.length, 3);

    // A resubscribe (a reset, a reopened socket): crowd's newest page again,
    // with a turn more. It holds items the view has, so the pages stay.
    const base = T.agentRenderCount;
    stream.handlers.onReset && stream.handlers.onReset('too_large', stream);
    snapshot(stream, pageOf(6, 11, true));
    T.flushFrames();
    eq('a resubscribe keeps the pages loaded and adds what is new', messages(T), expected(1, 11));
    check('the start stays marked', top().classList.contains('start'));
    eq('it renders once', T.agentRenderCount, base + 1);
    eq('and asks for nothing', asked.length, 3);
    const ids = [...log(T).querySelectorAll('[data-item-id]')].map((n) => n.dataset.itemId);
    eq('every item drawn once', ids.length, new Set(ids).size);

    // Turn 12 goes on live. Its reply alone is over a frame, so crowd drops
    // the subscription (`too_large`), and the resubscribe's snapshot is the
    // empty page crowd sends then: no item fits, and the next older page
    // starts past the reply.
    live(stream, Object.assign(upsert(user('u12', 't12', 'Prompt 12')), { session_seq: 501 }));
    T.flushFrames();
    stream.handlers.onReset && stream.handlers.onReset('too_large', stream);
    snapshot(stream, { items: [], turns: [], open_requests: [], tasks: [], has_more_before: true,
      before_ordinal: 25, thread_id: 'main', snapshot_session_seq: 502 });
    T.flushFrames();
    eq('a too_large reset\'s empty page keeps the pages loaded', messages(T), expected(1, 11).concat(['Prompt 12']));
    check('the start stays marked', top().classList.contains('start'));
    eq('and fetches what it missed at once, from the page\'s cursor down',
      asked.slice(3).map((p) => [p.thread_id, p.before_ordinal]), [['main', 25]]);
    // get-agent-snapshot keeps one item, however large.
    next.resolve({ items: [{ item: reply('a12', 't12', 'Reply 12'), ordinal: 24, updated_session_seq: 502 }],
      turns: [turnRow(12)], open_requests: [], tasks: [], has_more_before: true, before_ordinal: 24,
      thread_id: 'main', snapshot_session_seq: 502 });
    await settle();
    T.flushFrames();
    eq('the reply goes in at the bottom', messages(T), expected(1, 12));
    eq('under what is on screen, which stays', log(T).scrollTop, 0);
    eq('the page didn\'t meet what the view holds: the next one down', asked.slice(3).map((p) => p.before_ordinal), [25, 24]);
    next.resolve(Object.assign(pageOf(10, 11, true), {
      items: pageOf(10, 11, true).items.concat([{ item: user('u12', 't12', 'Prompt 12'), ordinal: 23, updated_session_seq: 501 }]),
    }));
    await settle();
    T.flushFrames();
    eq('it does: nothing is missing', messages(T), expected(1, 12));
    eq('and nothing more is asked for', asked.length, 5);
    check('the start stays marked', top().classList.contains('start'));

    // One that doesn't reach what the view holds, from far behind (crowd
    // couldn't replay a long outage): more may be missing between them than
    // a few pages, so the view starts over from it.
    snapshot(stream, Object.assign(pageOf(40, 45, true), { snapshot_session_seq: 502 + 1001 }));
    T.flushFrames();
    eq('a snapshot far behind that doesn\'t join starts over', messages(T), expected(40, 45));
    check('and pages back from there', top().classList.contains('loading'));
    scrollTo(T, 0);
    eq('from its own oldest item', asked.slice(5).map((p) => p.before_ordinal), [79]);
  }

  console.log('\nA page and a live update of the same item: the newer one stays (crow#1732):');
  {
    const T = load();
    let next = null;
    T.server.page = () => { next = deferred(); return next.promise; };
    const stream = await openSDK(T);
    snapshot(stream, pageOf(5, 6, true));
    T.flushFrames();
    // jsdom lays nothing out: the log is "within a screen" of its top.
    check('a short page asks for the next at once', !!next);
    // An old item changes live while the page is on its way.
    live(stream, Object.assign(upsert(reply('a4', 't4', 'Reply 4, edited')), { session_seq: 900 }));
    next.resolve(pageOf(3, 4, false));
    await settle();
    T.flushFrames();
    check('the page doesn\'t put the older copy back', messages(T).includes('Reply 4, edited') && !messages(T).includes('Reply 4'));
    eq('and the item sits at its ordinal', messages(T), ['Prompt 3', 'Reply 3', 'Prompt 4', 'Reply 4, edited',
      'Prompt 5', 'Reply 5', 'Prompt 6', 'Reply 6']);
  }

  console.log('\nA subagent\'s thread fetches its own pages (crow#1732):');
  {
    const T = load();
    const asked = [];
    const queue = [];
    T.server.page = (params) => { asked.push(params); const d = deferred(); queue.push(d); return d.promise; };
    const stream = await openSDK(T);
    const launch = { item_id: 'task1', turn_id: 't1', kind: 'tool_call', status: 'running', tool_name: 'Task', tool_kind: 'task',
      started_at: at(1000), input: { description: 'Study the release notes', prompt: 'Read CHANGELOG.md', subagent_type: 'Explore' } };
    // The main thread's page: no item of the subagent's own.
    snapshot(stream, {
      items: [
        { item: user('u1', 't1', 'Workspace context'), ordinal: 1 },
        { item: launch, ordinal: 2 },
        { item: reply('a1', 't1', 'Waiting on the study.', 'running'), ordinal: 300 },
      ],
      turns: [{ turn_id: 't1', status: 'running', started_at: at(0) }], open_requests: [],
      tasks: [{ task_id: 'k1', kind: 'subagent', status: 'running', description: 'Reading CHANGELOG.md', item_id: 'task1',
        started_at: at(1000), is_backgrounded: false }],
      has_more_before: false, before_ordinal: null, thread_id: 'main', snapshot_session_seq: 700,
    });
    T.flushFrames();
    const row = log(T).querySelector('.agent-subagent[data-item-id="task1"]');
    check('the subagent keeps its row in the main thread', !!row);
    eq('with its status', row.querySelector('.agent-subagent-label').textContent, 'Running');
    eq('and its latest progress, from its task', row.querySelector('.agent-subagent-detail').textContent, 'Reading CHANGELOG.md');
    eq('nothing asked for yet', asked.length, 0);

    row.click();
    T.flushFrames();
    eq('opening it asks for the thread\'s newest page', asked.map((p) => [p.thread_id, p.before_ordinal]), [['task1', undefined]]);
    const lg = log(T);
    check('its prompt shows at the top', lg.firstElementChild.classList.contains('agent-subagent-prompt'));
    check('with older messages loading under it', lg.children[1].classList.contains('agent-history')
      && lg.children[1].classList.contains('loading'));
    const kid = (n) => ({ item: { item_id: 'c' + n, turn_id: 't1', parent_item_id: 'task1', kind: 'assistant_message',
      status: 'completed', text: 'Step ' + n }, ordinal: 100 + n, updated_session_seq: 300 + n });
    const kids = (from, to) => turnsOf(from, to).map(kid);
    queue.shift().resolve({ items: kids(41, 60), turns: [], open_requests: [], tasks: [], has_more_before: true,
      before_ordinal: 141, thread_id: 'task1', snapshot_session_seq: 700 });
    await settle();
    T.flushFrames();
    eq('its newest items show', texts(T, '.agent-assistant').slice(0, 2), ['Step 41', 'Step 42']);
    eq('then it pages back from its oldest', asked.map((p) => [p.thread_id, p.before_ordinal]),
      [['task1', undefined], ['task1', 141]]);
    queue.shift().resolve({ items: kids(1, 40), turns: [], open_requests: [], tasks: [], has_more_before: false,
      before_ordinal: null, thread_id: 'task1', snapshot_session_seq: 700 });
    await settle();
    T.flushFrames();
    eq('to its start, in order', texts(T, '.agent-assistant'), turnsOf(1, 60).map((n) => 'Step ' + n));
    check('under its prompt, with no loading row left', lg.firstElementChild.classList.contains('agent-subagent-prompt')
      && !lg.querySelector('.agent-history'));
    eq('and asks for nothing more', asked.length, 2);

    // Back in the main thread: the subagent's items stay in its thread.
    T.window.location.hash = '#/sessions/' + SDK.id;
    T.syncAgentThread();
    T.flushFrames();
    eq('the main thread shows none of them', messages(T), ['Workspace context', 'Waiting on the study.']);
    check('and starts at its start', rows(T)[0].classList.contains('start'));

    // A resubscribe: the thread may have moved on while the stream was down,
    // so it asks again for its newest page when it next opens.
    snapshot(stream, {
      items: [{ item: launch, ordinal: 2 }, { item: reply('a1', 't1', 'Waiting on the study.', 'running'), ordinal: 300 }],
      turns: [{ turn_id: 't1', status: 'running', started_at: at(0) }], open_requests: [], tasks: [],
      has_more_before: true, before_ordinal: 2, thread_id: 'main', snapshot_session_seq: 800,
    });
    T.flushFrames();
    eq('the main thread keeps its first prompt', messages(T)[0], 'Workspace context');
    log(T).querySelector('.agent-subagent[data-item-id="task1"]').click();
    T.flushFrames();
    eq('reopened, the thread asks for its newest page again', asked.slice(2).map((p) => [p.thread_id, p.before_ordinal]),
      [['task1', undefined]]);
    queue.shift().resolve({ items: kids(55, 61), turns: [], open_requests: [], tasks: [], has_more_before: true,
      before_ordinal: 155, thread_id: 'task1', snapshot_session_seq: 800 });
    await settle();
    T.flushFrames();
    eq('it keeps the pages it had, and adds what is new', texts(T, '.agent-assistant'), turnsOf(1, 61).map((n) => 'Step ' + n));
    eq('and needs no older page', asked.map((p) => [p.thread_id, p.before_ordinal]), [['task1', undefined], ['task1', 141], ['task1', undefined]]);

    // A resubscribe from far behind: the main page still meets what the view
    // holds, but the thread's newest page, when it next opens, doesn't. Too
    // much may be missing between: the thread starts over from it.
    T.window.location.hash = '#/sessions/' + SDK.id;
    T.syncAgentThread();
    snapshot(stream, {
      items: [{ item: launch, ordinal: 2 }, { item: reply('a1', 't1', 'Waiting on the study.', 'running'), ordinal: 300 }],
      turns: [{ turn_id: 't1', status: 'running', started_at: at(0) }], open_requests: [], tasks: [],
      has_more_before: true, before_ordinal: 2, thread_id: 'main', snapshot_session_seq: 800 + 2000,
    });
    T.flushFrames();
    log(T).querySelector('.agent-subagent[data-item-id="task1"]').click();
    T.flushFrames();
    queue.shift().resolve({ items: kids(90, 95), turns: [], open_requests: [], tasks: [], has_more_before: true,
      before_ordinal: 190, thread_id: 'task1', snapshot_session_seq: 2800 });
    await settle();
    T.flushFrames();
    eq('the thread starts over from its newest page', texts(T, '.agent-assistant'), turnsOf(90, 95).map((n) => 'Step ' + n));
    eq('and pages back from there', asked.slice(3).map((p) => [p.thread_id, p.before_ordinal]),
      [['task1', undefined], ['task1', 190]]);
  }

  console.log('\nA subagent\'s open approval, after a reload, shows its command and its subagent (crow#1732):');
  {
    const launch = { item_id: 'task1', turn_id: 't1', kind: 'tool_call', status: 'running', tool_name: 'Task', tool_kind: 'task',
      started_at: at(1000), input: { description: 'Study the release notes', prompt: 'Read CHANGELOG.md', subagent_type: 'Explore' } };
    const call = bash('k1-b', 't1', 'rm -rf build/', 'waiting', null, { parent_item_id: 'task1' });
    const request = { request_id: 'req-1', item_id: 'k1-b', turn_id: 't1', kind: 'command', status: 'pending',
      tool_name: 'Bash', created_at: at(2000), response_capability: { type: 'live' } };
    const base = {
      turns: [{ turn_id: 't1', status: 'running', started_at: at(0) }], open_requests: [request],
      tasks: [{ task_id: 'k1', kind: 'subagent', status: 'running', description: 'Reading CHANGELOG.md', item_id: 'task1',
        started_at: at(1000), is_backgrounded: false }],
      thread_id: 'main', snapshot_session_seq: 700,
    };
    const shows = async (label, snap) => {
      const T = load();
      T.server.page = () => new Promise(() => {});
      const stream = await openSDK(T);
      snapshot(stream, Object.assign({}, base, snap));
      T.flushFrames();
      const bar = T.doc.getElementById('agent-request-bar');
      eq(label + ': the bar shows the command', bar.querySelector('.agent-request-summary').textContent, 'rm -rf build/');
      eq(label + ': and the subagent that asks', bar.querySelector('.agent-request-from').textContent, 'from Study the release notes');
      const row = log(T).querySelector('.agent-subagent[data-item-id="task1"]');
      eq(label + ': the subagent\'s row waits', row && row.querySelector('.agent-subagent-label').textContent, 'Waiting');
      check(label + ': the call stays in its thread', !log(T).querySelector('[data-item-id="k1-b"]'));
      return T;
    };
    // The call is the subagent's: it comes beside the main thread's page.
    await shows('its launch in the page', {
      items: [
        { item: user('u1', 't1', 'Workspace context'), ordinal: 1 },
        { item: launch, ordinal: 2 },
        { item: reply('a1', 't1', 'Waiting on the study.', 'running'), ordinal: 300 },
      ],
      request_items: [{ item: call, ordinal: 250, updated_session_seq: 690 }],
      has_more_before: false, before_ordinal: null,
    });
    // A long run pushed the launch out of the page too: it comes beside it.
    const T = await shows('its launch before the page', {
      items: [{ item: reply('a1', 't1', 'Waiting on the study.', 'running'), ordinal: 300 }],
      request_items: [{ item: launch, ordinal: 2, updated_session_seq: 680 }, { item: call, ordinal: 250, updated_session_seq: 690 }],
      has_more_before: true, before_ordinal: 300,
    });
    eq('the main thread pages back from its page, not the launch', T.called('get-agent-snapshot').map((c) => c.params.before_ordinal), [300]);
    // A resubscribe carries them again. Held only beside a page, they prove
    // nothing about where a later page meets the ones loaded.
    snapshot(T.stream(), Object.assign({}, base, {
      items: [{ item: reply('a1', 't1', 'Waiting on the study.', 'running'), ordinal: 300 }],
      request_items: [{ item: launch, ordinal: 2, updated_session_seq: 680 }, { item: call, ordinal: 250, updated_session_seq: 690 }],
      has_more_before: true, before_ordinal: 300,
    }));
    check('carried again, they stay carried', T.agentView.carried.has('task1') && T.agentView.carried.has('k1-b'));
    eq('the bar still shows the command', T.doc.querySelector('#agent-request-bar .agent-request-summary').textContent, 'rm -rf build/');
  }

  // -------------------------------------------------------------------------
  console.log('\nImages of the artifact folder show in place:');
  {
    const T = load();
    vm.runInContext(fs.readFileSync(path.join(WEB, 'markdown-it.min.js'), 'utf8'), T.ctx);
    const opened = [];
    T.ctx.openLightbox = (url, alt) => opened.push([url, alt]);
    const stream = await openSDK(T);
    replay(stream, [started('t1', 0), upsert(user('u1', 't1', 'Show me'))]);
    const say = (text) => { live(stream, upsert(reply('a1', 't1', text, 'running'))); T.flushFrames(); return log(T).querySelector('.agent-assistant'); };
    const srcs = (node) => [...node.querySelectorAll('img, video')].map((n) => n.getAttribute('src'));
    const OTHER = '0A1B2C3D-0000-4000-8000-00000000000A';

    let msg = say('Before\n\n![The new header]($CROW_ARTIFACTS_DIR/after.png)\n\nand more');
    eq('while the reply streams, from the session\'s own folder', srcs(msg), ['/artifacts/' + SDK.id + '/after.png']);
    const held = msg.querySelector('img');
    eq('its alt text is the image\'s', held.alt, 'The new header');
    msg = say('Before\n\n![The new header]($CROW_ARTIFACTS_DIR/after.png)\n\nand more text');
    check('a growing reply keeps its node', msg.querySelector('img') === held);
    msg.querySelector('button.agent-image').click();
    eq('a click opens it full size', opened, [['/artifacts/' + SDK.id + '/after.png', 'The new header']]);

    msg = say('![a](/var/folders/x/T/crow/artifacts/' + OTHER + '/one.png) ![b](</tmp/crow/artifacts/' + OTHER + '/two%20b.webp>) ![c](${CROW_ARTIFACTS_DIR}/run.mp4)');
    eq('a path names its session; a video plays in place', srcs(msg),
      ['/artifacts/' + OTHER + '/one.png', '/artifacts/' + OTHER + '/two%20b.webp', '/artifacts/' + SDK.id + '/run.mp4']);
    check('with controls', msg.querySelector('video').hasAttribute('controls'));

    msg = say(['/etc/secret.png', '$CROW_ARTIFACTS_DIR/../x.png', '$CROW_ARTIFACTS_DIR/%2e%2e%2fx.png', '$CROW_ARTIFACTS_DIR/a/b.png',
      '$CROW_ARTIFACTS_DIR/notes.txt', '/tmp/crow/artifacts/nope/x.png', 'https://example.com/x.png', 'javascript:x.png', 'data:image/png;base64,AA']
      .map((p) => '![pic](' + p + ')').join('\n\n'));
    eq('nothing else is loaded: no other path, folder, type or site', srcs(msg), []);
    eq('a web image is still a link', [...msg.querySelectorAll('a')].map((a) => a.getAttribute('href')), ['https://example.com/x.png']);

    msg = say('[the shot]($CROW_ARTIFACTS_DIR/after.png) and [a file](/etc/passwd)');
    eq('a link to an artifact opens it, and no other path is a link', [...msg.querySelectorAll('a')].map((a) => a.getAttribute('href')),
      ['/artifacts/' + SDK.id + '/after.png']);
    msg = say('![x" onerror="alert(1)]($CROW_ARTIFACTS_DIR/a.png)');
    check('alt text can\'t add an attribute', !msg.querySelector('[onerror]') && msg.querySelectorAll('img').length === 1);
    msg.querySelector('img').dispatchEvent(new T.window.Event('error'));
    check('an image that is gone says so', !msg.querySelector('img') && msg.textContent.includes('no longer available'));
  }

  console.log('\nImages the agent opened show under its calls:');
  {
    const T = load();
    const stream = await openSDK(T);
    const ref = (name) => ({ media_type: 'image/png', byte_length: 1, sha256: 'a'.repeat(64), name });
    const read = (id, file, images, status) => Object.assign({ item_id: id, turn_id: 't1', kind: 'tool_call', status: status || 'completed',
      tool_name: 'Read', tool_kind: 'file_read', input: { file_path: file } }, images ? { images } : {});
    const shown = () => [...log(T).querySelectorAll('.agent-viewed-images img')].map((i) => [i.getAttribute('src'), i.alt]);
    replay(stream, [started('t1', 0), upsert(user('u1', 't1', 'Look')), upsert(read('r1', '/w/before.png', null, 'running'))]);
    T.flushFrames();
    eq('none while the read runs', shown(), []);
    live(stream, upsert(read('r1', '/w/before.png', [ref('viewed-1.png')])));
    T.flushFrames();
    eq('then one, named by its file', shown(), [['/artifacts/' + SDK.id + '/viewed-1.png', 'before.png']]);
    check('outside the closed call', !log(T).querySelector('details .agent-viewed-images'));
    const held = log(T).querySelector('.agent-viewed-images');
    live(stream, upsert(bash('b1', 't1', 'ls', 'completed', 'x')));
    T.flushFrames();
    check('it stays, not reloaded, when the call becomes a group', log(T).querySelector('.agent-viewed-images') === held);
    live(stream, upsert(read('r2', '/w/before.png', [ref('viewed-1.png')])));
    live(stream, upsert(read('r3', '/w/after.png', [ref('viewed-2.png'), { media_type: 'image/png' }])));
    T.flushFrames();
    eq('each image once, in order', shown().map((s) => s[1]), ['before.png', 'after.png']);
  }

  if (failed) { console.log('\n' + failed + ' failed'); process.exit(1); }
  console.log('\nall passed');
})().catch((e) => { console.error(e); process.exit(1); });
