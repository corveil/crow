const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1629: subagents in the SDK session view (agent-subagents.js, with the
// thread mode in agent-view.js and agent-timeline.js). Runs the real client
// scripts under jsdom with a fake `subscribeAgentEvents` (the #1620 helper),
// fed #1613's golden `subagent.json` scenario, and checks:
//   - a launch is one row: status label, title, detail line (progress while
//     running, the result once settled) and elapsed time, as a 44px button
//     named "Open {title}"; elapsed ticks on the shared timer without
//     redrawing the log, and stops once the subagent settles;
//   - the main thread never shows a subagent's own items;
//   - two or more adjacent launches are one collapsible group (dots, "+N",
//     "{n} subagents", a status summary); launches never join a tool group;
//   - a row opens #/sessions/<id>/thread/<item id>: the subagent's own items
//     through the timeline's renderers, its prompt, a breadcrumb bar with
//     Back, no composer; Back returns to the main thread with its nodes and
//     scroll position; a running subagent streams into its thread live;
//   - nested subagents: a thread shows its own launches, the breadcrumb the
//     whole chain;
//   - a cold thread URL opens once the stream syncs; an unknown one falls
//     back to the session's URL in place, without throwing;
//   - the status line: "Running · {title}", "Running N subagents", "Waiting
//     on N subagents", N from crowd's `running_subagents`, and background
//     subagents after the turn ended;
//   - requests from a subagent: the row waits, a card's "from {title}" line,
//     and the thread's pointer ("Open approval" / "Open question") back to
//     the main thread.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  applyRoute: (r) => applyRoute(r),
  parseRoute: (h) => parseRoute(h),
  onHashChange: () => onHashChange(),
  agentBuildTimeline: (m) => agentBuildTimeline(m),
  agentSubagentStatusLine: (v, s) => agentSubagentStatusLine(v, s),
  agentRequestFromLine: (r) => agentRequestFromLine(r),
  renderAgentView: () => renderAgentView(),
  get agentRenderCount() { return agentRenderCount; },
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
  },
  setRpc(fn) { rpc = fn; },
  setSubscribe(fn) { subscribeAgentEvents = fn; },
};
`;

const FIXTURES = path.join(__dirname, '../../CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime');
const SCENARIO = JSON.parse(fs.readFileSync(path.join(FIXTURES, 'subagent.json'), 'utf8'));
const TASK_ID = 'item:claude:toolu_01TaskLaunch1';
const GREP_ID = 'item:claude:toolu_01ChildGrep1';
const CHILD_TEXT_ID = 'item:claude:msg_01ChildText1#0';
const TURN = 'turn:claude:0a1b2c3d-4444-4a6b-8c7d-000000000005';
const TITLE = 'Find SessionHookState readers';
// The scenario's events up to and including runner_seq `n`, as the store
// hands them on (session_seq = runner_seq here). Its `task.updated` events
// (crow#1695, at 5, 11 and 13) go through too: the view draws no tasks yet.
const upTo = (n) => SCENARIO.filter((e) => e.runner_seq <= n).map((e) => Object.assign({}, e, { session_seq: e.runner_seq }));
const at = (seq) => SCENARIO.find((e) => e.runner_seq === seq);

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

function load(opts) {
  const o = opts || {};
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  const intervals = [];
  window.setInterval = (fn, ms) => { intervals.push({ fn, ms }); return intervals.length; };
  window.clearInterval = (id) => { if (intervals[id - 1]) intervals[id - 1].fn = null; };
  window.setTimeout = () => 0;
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  window.matchMedia = (q) => ({ matches: /coarse/.test(q) ? !!o.coarse : false, addListener() {}, addEventListener() {} });
  const scrolled = [];
  window.HTMLElement.prototype.scrollIntoView = function () { scrolled.push(this); };

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.ctx = ctx;
  T.scrolled = scrolled;
  T.intervals = intervals;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  T.setNow = (ms) => vm.runInContext('Date.now = () => ' + ms, ctx);
  T.tickTimers = () => T.intervals.filter((i) => i.ms === 1000 && i.fn).forEach((i) => i.fn());

  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = {
      sessionId, handlers, items: new Map(), awaiting: true, closed: false,
      unsubscribe() { stream.closed = true; },
    };
    T.streams.push(stream);
    return stream;
  });
  T.server = { sessions: (o.sessions || [SDK, TERM]).slice() };
  T.rpcCalls = [];
  T.setRpc(async (method, params) => {
    T.rpcCalls.push({ method, params });
    if (method === 'list-sessions') return { sessions: T.server.sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'get-config') return { config: '{}' };
    return {};
  });
  T.sessions = T.server.sessions.slice();
  T.sessionsLoaded = true;
  T.stream = () => T.streams[T.streams.length - 1];

  // History as the browser keeps it: a push truncates forward entries; a
  // replaceState overwrites; Back moves left and fires hashchange. jsdom's own
  // history doesn't model Back against a vm context.
  const H = { entries: ['#/'], idx: 0, replaced: false, backs: 0 };
  const replace = window.history.replaceState.bind(window.history);
  window.history.replaceState = (a, b, url) => { H.replaced = true; replace(a, b, url); };
  H.sync = () => {
    const h = window.location.hash || '#/';
    if (h === H.entries[H.idx]) { H.replaced = false; return; }
    if (H.replaced) H.entries[H.idx] = h;
    else { H.entries.splice(H.idx + 1); H.entries.push(h); H.idx = H.entries.length - 1; }
    H.replaced = false;
  };
  H.back = async () => {
    H.sync();
    if (H.idx === 0) return;
    H.idx -= 1;
    window.location.hash = H.entries[H.idx];
    await T.onHashChange();
    H.sync();
  };
  window.history.back = () => { H.backs += 1; H.pending = H.back(); };
  H.here = () => window.location.hash || '#/';
  T.H = H;
  return T;
}

// Feeds events the way the helper does: each one lands in the stream's items
// (a delta appends to its item's text), then reaches the view.
function feed(stream, e) {
  const p = e.payload || {};
  if (e.type === 'item.upserted') stream.items.set(p.item_id, p);
  if (e.type === 'item.delta') {
    const held = stream.items.get(p.item_id);
    stream.items.set(p.item_id, held
      ? Object.assign({}, held, { text: (held.text || '') + p.text })
      : { item_id: p.item_id, turn_id: p.turn_id, parent_item_id: p.parent_item_id,
        kind: p.stream === 'thinking' ? 'reasoning' : 'assistant_message', status: 'running', text: p.text });
  }
  stream.handlers.onEvent(e, stream);
}
function replay(stream, events) {
  stream.awaiting = true;
  for (const e of events) feed(stream, e);
  stream.awaiting = false;
  stream.handlers.onSync(stream);
}
function live(stream, e) {
  stream.awaiting = false;
  feed(stream, e);
}
function snapshot(stream, snap) {
  stream.awaiting = true;
  stream.items = new Map((snap.items || []).map((r) => [r.item.item_id, r.item]));
  stream.handlers.onSnapshot(snap, stream);
  stream.awaiting = false;
  stream.handlers.onSync(stream);
}

let seq = 1000;
const ts = (ms) => new Date(Date.UTC(2026, 11, 8, 12, 0, 0) + ms).toISOString();
const upsert = (item) => ({ type: 'item.upserted', session_seq: ++seq, payload: item });
const turnStarted = (turn, ms) => ({ type: 'turn.started', session_seq: ++seq, at: ts(ms), payload: { turn_id: turn, status: 'running' } });
const turnCompleted = (turn, ms, duration) => ({ type: 'turn.completed', session_seq: ++seq, at: ts(ms),
  payload: { turn_id: turn, status: 'completed', duration_ms: duration } });
const task = (id, turn, description, status, extra) => Object.assign({
  item_id: id, turn_id: turn, kind: 'tool_call', tool_name: 'Task', tool_kind: 'task', status: status || 'running',
  started_at: ts(0), input: { description, prompt: 'Do ' + description, subagent_type: 'general-purpose' },
}, extra || {});
const bash = (id, turn, command, extra) => Object.assign({ item_id: id, turn_id: turn, kind: 'tool_call',
  status: 'completed', tool_name: 'Bash', tool_kind: 'command', input: { command } }, extra || {});
const requestOpened = (id, itemId, kind, tool) => ({ type: 'request.opened', session_seq: ++seq, payload: {
  request_id: id, item_id: itemId, turn_id: 't1', kind, status: 'pending', tool_name: tool,
  created_at: ts(1000), response_capability: { type: 'live' } } });

function log(T) { return T.doc.getElementById('agent-log'); }
function rowFor(T, id) { return log(T).querySelector('[data-item-id="' + id + '"]'); }
function display(T, sel) { const n = T.doc.querySelector(sel); return n ? T.window.getComputedStyle(n).display : null; }
function threadHash(id) { return '#/sessions/' + SDK.id + '/thread/' + encodeURIComponent(id); }

async function openSDK(T) {
  await T.selectSession(SDK.id);
  await settle();
  T.H.sync();
  return T.stream();
}

// A fake scroll box: jsdom lays nothing out.
function scrollBox(node, height) {
  let top = 0;
  Object.defineProperty(node, 'scrollTop', { configurable: true, get: () => top, set: (v) => { top = Math.max(0, Math.min(v, height - 200)); } });
  Object.defineProperty(node, 'scrollHeight', { configurable: true, get: () => height });
  Object.defineProperty(node, 'clientHeight', { configurable: true, get: () => 200 });
}

(async () => {
  // -------------------------------------------------------------------------
  console.log('A subagent launch is one row:');
  {
    const T = load();
    const stream = await openSDK(T);
    replay(stream, upTo(10));
    T.flushFrames();
    const rows = log(T).querySelectorAll('.agent-subagent');
    eq('one subagent row', rows.length, 1);
    const row = rows[0];
    check('it is a button', row.tagName === 'BUTTON' && row.type === 'button');
    eq('named "Open {title}"', row.getAttribute('aria-label'), 'Open ' + TITLE);
    eq('its status label', row.querySelector('.agent-subagent-label').textContent, 'Running');
    eq('its title (the description)', row.querySelector('.agent-subagent-title').textContent, TITLE);
    eq('its detail: the latest progress',
      row.querySelector('.agent-subagent-detail').textContent,
      'Two files read it: AppState.swift defines it, EngineHookRPCHandlers.swift applies transitions.');
    eq('elapsed ticks from its start', row.querySelector('.agent-subagent-time').dataset.since, at(4).payload.started_at);
    check('a chevron', row.querySelector('.agent-subagent-chevron').textContent === '›');
    eq('at least 44px tall', T.window.getComputedStyle(row).minHeight, '44px');
    check('the user message is drawn', log(T).textContent.includes('Find every reader of SessionHookState.'));
    check('the subagent\'s own tool call is not in the main thread', !rowFor(T, GREP_ID));
    check('nor its own reply', !rowFor(T, CHILD_TEXT_ID) && !log(T).querySelector('.agent-assistant'));
    // Progress redraws the row in place: keyboard focus stays on it.
    row.focus();
    live(stream, upsert({ item_id: 'item:claude:think-1', turn_id: TURN, parent_item_id: TASK_ID,
      kind: 'reasoning', status: 'running', text: 'Hm' }));
    T.flushFrames();
    check('progress moves the detail line', row.querySelector('.agent-subagent-detail').textContent === 'Thinking');
    check('on the same node', log(T).querySelector('.agent-subagent') === row);
    check('which keeps keyboard focus', T.doc.activeElement === row);
    // Its type when it has no description.
    const typed = T.agentBuildTimeline({ entries: [
      { item_id: 'k1', turn_id: 'x', kind: 'tool_call', tool_kind: 'task', status: 'pending', input: { subagent_type: 'Explore' } },
    ], turns: new Map() });
    eq('a launch with no description is titled by its type', typed[0].title, 'Explore');
    eq('a launch not started yet is Queued', [typed[0].status, typed[0].detail], ['queued', 'Queued']);

    // Elapsed ticks on the shared timer, without a redraw.
    const before = T.agentRenderCount;
    const start = Date.parse(at(4).payload.started_at);
    T.setNow(start + 5000);
    T.tickTimers();
    eq('a tick moves the elapsed time', row.querySelector('.agent-subagent-time').textContent, '5s');
    T.setNow(start + 65000);
    T.tickTimers();
    eq('and again', row.querySelector('.agent-subagent-time').textContent, '1m 05s');
    eq('ticks never redraw the log', T.agentRenderCount, before);
    check('the row keeps its node', log(T).querySelector('.agent-subagent') === row);

    // It settles live: Completed, its result, a fixed time.
    for (const n of [11, 12]) live(stream, Object.assign({}, at(n), { session_seq: n }));
    T.flushFrames();
    const done = log(T).querySelector('.agent-subagent');
    eq('it moves to Completed without a reload', done.querySelector('.agent-subagent-label').textContent, 'Completed');
    eq('its detail is the first line of its result', done.querySelector('.agent-subagent-detail').textContent,
      'Two files read SessionHookState: AppState.swift (definition) and EngineHookRPCHandlers.swift (transitions).');
    const time = done.querySelector('.agent-subagent-time');
    check('elapsed stops: no ticking node', !time.dataset.since);
    eq('and reads how long it ran', time.textContent, '3s');
    T.setNow(start + 125000);
    T.tickTimers();
    eq('a tick leaves it alone', time.textContent, '3s');

    // The turn ends: the row folds with the run's work, the reply outside.
    for (const n of [13, 14, 15, 16]) live(stream, Object.assign({}, at(n), { session_seq: n }));
    T.flushFrames();
    const fold = log(T).querySelector('.agent-fold');
    check('a finished run folds', !!fold && fold.querySelector('.agent-fold-label').textContent === 'Worked for 21s');
    check('the subagent row sits in the fold', !!fold.querySelector('.agent-subagent'));
    eq('the final reply stays outside', log(T).querySelector(':scope > .agent-assistant').textContent,
      '`SessionHookState` is read in two places.');
  }

  // -------------------------------------------------------------------------
  console.log('\nAdjacent launches group; launches never join a tool group:');
  {
    const T = load();
    const m = T.agentBuildTimeline({ entries: [
      bash('b1', 't1', 'ls'), bash('b2', 't1', 'pwd'),
      task('k1', 't1', 'One'), task('k2', 't1', 'Two', 'completed', { completed_at: ts(4000) }),
      bash('b3', 't1', 'ls'),
    ], turns: new Map() });
    eq('tools, then subagents, then a tool', m.map((r) => r.type), ['tool-group', 'subagent-group', 'tool']);
    eq('the group holds both launches', m[1].children.map((r) => r.key), ['k1', 'k2']);
    eq('the tool group holds only tools', m[0].items.map((i) => i.item_id), ['b1', 'b2']);
    eq('its summary counts working and done', m[1].summary, '1 working · 1 done');

    const stream = await openSDK(T);
    replay(stream, [
      turnStarted('t1', 0), upsert({ item_id: 'u1', turn_id: 't1', kind: 'user_message', status: 'completed', text: 'Go', delivery: 'start' }),
      upsert(task('k1', 't1', 'List folders')), upsert(task('k2', 't1', 'Count Swift files')),
    ]);
    T.flushFrames();
    const group = log(T).querySelector('.agent-subagent-group');
    check('two launches draw as one group', !!group && log(T).querySelectorAll(':scope > .agent-subagent').length === 0);
    check('collapsed at first', group.open === false);
    const head = group.querySelector('summary');
    eq('a dot per subagent', head.querySelectorAll('.agent-subagent-dot').length, 2);
    eq('"{n} subagents"', head.querySelector('.agent-subagent-group-count').textContent, '2 subagents');
    eq('a status summary', head.querySelector('.agent-subagent-group-summary').textContent, '2 working');
    check('elapsed ticks while they run', !!head.querySelector('.agent-subagent-time[data-since]'));
    eq('its toggle is at least 44px tall', T.window.getComputedStyle(head).minHeight, '44px');
    group.open = true;
    group.dispatchEvent(new T.window.Event('toggle'));
    eq('expanding lists the rows', [...group.querySelectorAll('.agent-subagent-title')].map((n) => n.textContent),
      ['List folders', 'Count Swift files']);
    live(stream, upsert(task('k2', 't1', 'Count Swift files', 'completed', { completed_at: ts(3000), output_text: '42 Swift files' })));
    T.flushFrames();
    const g2 = log(T).querySelector('.agent-subagent-group');
    eq('the summary follows', g2.querySelector('.agent-subagent-group-summary').textContent, '1 working · 1 done');
    check('an opened group stays open', g2.open === true);
    eq('its row moved to Completed', g2.querySelectorAll('.agent-subagent-label')[1].textContent, 'Completed');
    // Five: three dots and "+2".
    for (const k of ['k3', 'k4', 'k5']) live(stream, upsert(task(k, 't1', 'Task ' + k)));
    T.flushFrames();
    const g3 = log(T).querySelector('.agent-subagent-group summary');
    eq('up to three dots', g3.querySelectorAll('.agent-subagent-dot').length, 3);
    eq('then "+N"', g3.querySelector('.agent-subagent-more').textContent, '+2');
    eq('"5 subagents"', g3.querySelector('.agent-subagent-group-count').textContent, '5 subagents');
  }

  // -------------------------------------------------------------------------
  console.log('\nA row opens the subagent\'s thread; Back returns:');
  {
    const T = load();
    vm.runInContext(fs.readFileSync(path.join(WEB, 'markdown-it.min.js'), 'utf8'), T.ctx);
    const stream = await openSDK(T);
    replay(stream, upTo(10));
    T.flushFrames();
    const lg = log(T);
    scrollBox(lg, 1000);
    lg.scrollTop = 120;
    lg.dispatchEvent(new T.window.Event('scroll'));
    check('the reader scrolled up', T.agentView.stuck === false);
    const row = lg.querySelector('.agent-subagent');
    const userRow = lg.querySelector('.agent-user');
    row.click();
    T.H.sync();
    eq('the URL names the thread', T.H.here(), threadHash(TASK_ID));
    eq('as a new history entry', T.H.entries, ['#/', '#/sessions/sess-sdk', threadHash(TASK_ID)]);
    check('the view is in thread mode', T.doc.getElementById('agent-view').classList.contains('thread-open'));
    eq('no composer', display(T, '#agent-composer'), 'none');
    check('the child\'s tool call renders with the timeline\'s renderers', !!rowFor(T, GREP_ID)
      && rowFor(T, GREP_ID).classList.contains('agent-tool'));
    eq('and its reply', lg.querySelector('.agent-assistant').textContent.trim(),
      'Two files read it: AppState.swift defines it, EngineHookRPCHandlers.swift applies transitions.');
    check('its prompt is at the top', lg.firstElementChild.classList.contains('agent-subagent-prompt')
      && lg.firstElementChild.textContent.includes('List every file that reads SessionHookState')
      && lg.firstElementChild.textContent.includes('Explore'));
    check('the main thread\'s rows are gone', !lg.querySelector('.agent-user') && !lg.querySelector('.agent-subagent'));
    check('a running subagent\'s thread shows its timer', !!lg.querySelector('.agent-working [data-since]'));
    const bar = T.doc.getElementById('agent-thread-bar');
    check('the bar is shown', !bar.hidden);
    eq('the breadcrumb names the session, then the subagent',
      [...bar.querySelectorAll('.agent-thread-crumb, .agent-thread-title')].map((n) => n.textContent), ['sdk-one', TITLE]);
    eq('and its status', bar.querySelector('.agent-thread-state .agent-subagent-label').textContent, 'Running');
    const back = bar.querySelector('.agent-thread-back');
    eq('Back names where it goes', back.getAttribute('aria-label'), 'Back to sdk-one');

    // It streams live, and settles, in its thread.
    for (const n of [11, 12]) live(stream, Object.assign({}, at(n), { session_seq: n }));
    T.flushFrames();
    eq('the bar follows: Completed', bar.querySelector('.agent-thread-state .agent-subagent-label').textContent, 'Completed');
    check('the finished thread folds its work', !!lg.querySelector('.agent-fold'));

    back.click();
    await T.H.pending;
    await settle();
    eq('Back steps back through history', T.H.backs, 1);
    eq('to the session URL', T.H.here(), '#/sessions/sess-sdk');
    check('the composer is back', display(T, '#agent-composer') !== 'none'
      && !T.doc.getElementById('agent-view').classList.contains('thread-open'));
    check('the bar is hidden', bar.hidden);
    check('the main thread kept its nodes', lg.querySelector('.agent-user') === userRow);
    eq('the row there moved to Completed', lg.querySelector('.agent-subagent .agent-subagent-label').textContent, 'Completed');
    eq('at the same scroll position', lg.scrollTop, 120);
  }

  // -------------------------------------------------------------------------
  console.log('\nA running subagent streams into its open thread:');
  {
    const T = load();
    const stream = await openSDK(T);
    replay(stream, upTo(6));
    T.flushFrames();
    log(T).querySelector('.agent-subagent').click();
    T.H.sync();
    eq('the child call shows running', rowFor(T, GREP_ID).classList.contains('live'), true);
    for (const n of [7, 8]) live(stream, Object.assign({}, at(n), { session_seq: n }));
    T.flushFrames();
    eq('a streamed reply appears', log(T).querySelector('.agent-assistant').textContent.trim(), 'Two files read it: AppState.swift defines it,');
    live(stream, Object.assign({}, at(9), { session_seq: 9 }));
    T.flushFrames();
    check('and grows', log(T).querySelector('.agent-assistant').textContent.includes('applies transitions.'));
    // Main-thread items arriving meanwhile stay out of the thread.
    live(stream, upsert({ item_id: 'main-x', turn_id: TURN, kind: 'assistant_message', status: 'running', text: 'Main thread text' }));
    T.flushFrames();
    check('main-thread items stay out of it', !log(T).textContent.includes('Main thread text'));
  }

  // -------------------------------------------------------------------------
  console.log('\nNested subagents:');
  {
    const T = load();
    const stream = await openSDK(T);
    replay(stream, [
      turnStarted('t1', 0),
      upsert(task('A', 't1', 'Outer')),
      upsert(task('B', 't1', 'Inner', 'running', { parent_item_id: 'A' })),
      upsert(bash('B-1', 't1', 'ls', { parent_item_id: 'B' })),
    ]);
    T.flushFrames();
    eq('the main thread shows the outer launch only', [...log(T).querySelectorAll('.agent-subagent-title')].map((n) => n.textContent), ['Outer']);
    eq('its progress names the inner one', log(T).querySelector('.agent-subagent-detail').textContent, 'Running · Inner');
    log(T).querySelector('.agent-subagent').click();
    T.H.sync();
    eq('the outer thread shows the inner launch as a row', [...log(T).querySelectorAll('.agent-subagent-title')].map((n) => n.textContent), ['Inner']);
    check('not the inner one\'s own items', !rowFor(T, 'B-1'));
    log(T).querySelector('.agent-subagent').click();
    T.H.sync();
    eq('the inner thread', T.H.here(), threadHash('B'));
    const bar = T.doc.getElementById('agent-thread-bar');
    eq('the breadcrumb names the chain',
      [...bar.querySelectorAll('.agent-thread-crumb, .agent-thread-title')].map((n) => n.textContent), ['sdk-one', 'Outer', 'Inner']);
    eq('Back goes to the outer one', bar.querySelector('.agent-thread-back').getAttribute('aria-label'), 'Back to Outer');
    check('with the inner one\'s items', !!rowFor(T, 'B-1'));
    bar.querySelector('.agent-thread-back').click();
    await T.H.pending;
    await settle();
    eq('Back lands on the outer thread', T.H.here(), threadHash('A'));
    // The session crumb goes straight to the main thread.
    bar.querySelector('.agent-thread-crumb').click();
    await T.H.pending;
    await settle();
    eq('the session crumb lands on the main thread', T.H.here(), '#/sessions/sess-sdk');
  }

  // -------------------------------------------------------------------------
  console.log('\nA thread URL, cold; an unknown one falls back:');
  {
    const T = load();
    T.window.location.hash = threadHash(TASK_ID);
    T.H.sync();
    await T.applyRoute(T.parseRoute(T.window.location.hash));
    await settle();
    T.H.sync();
    eq('the thread URL stays while the stream loads', T.H.here(), threadHash(TASK_ID));
    T.flushFrames();
    const bar = T.doc.getElementById('agent-thread-bar');
    check('the bar can already go back to the session', !bar.hidden && !!bar.querySelector('.agent-thread-back'));
    replay(T.stream(), upTo(10));
    T.flushFrames();
    check('once synced, the thread shows', !!rowFor(T, GREP_ID));
    eq('the breadcrumb names the subagent', bar.querySelector('.agent-thread-title').textContent, TITLE);

    const T2 = load();
    T2.window.location.hash = threadHash('item:claude:nope');
    T2.H.sync();
    await T2.applyRoute(T2.parseRoute(T2.window.location.hash));
    await settle();
    T2.H.sync();
    let threw = null;
    try {
      replay(T2.stream(), upTo(10));
      T2.flushFrames();
      T2.H.sync();
    } catch (e) { threw = e; }
    check('nothing is thrown', threw === null);
    // crow#1732: none of its items are loaded, so it asks crowd for the
    // thread's newest page first, and waits for it.
    const asked = T2.rpcCalls.filter((c) => c.method === 'get-agent-snapshot');
    eq('it asks crowd for that thread\'s newest page', asked.map((c) => [c.params.thread_id, c.params.before_ordinal]),
      [['item:claude:nope', undefined]]);
    eq('and waits on the thread URL', T2.H.here(), threadHash('item:claude:nope'));
    check('saying older messages are loading', T2.doc.querySelector('#agent-log .agent-history.loading') !== null);
    // The page is empty: crowd has no such thread.
    await settle();
    T2.flushFrames();
    T2.H.sync();
    eq('it lands on the session URL', T2.H.here(), '#/sessions/sess-sdk');
    eq('in place of the bad entry', T2.H.entries, ['#/', '#/sessions/sess-sdk']);
    check('showing the main thread', !!T2.doc.querySelector('#agent-log .agent-subagent')
      && !T2.doc.getElementById('agent-view').classList.contains('thread-open'));
    // A tool call's id is not a thread either.
    T2.window.location.hash = threadHash(GREP_ID);
    await T2.onHashChange();
    T2.flushFrames();
    T2.H.sync();
    eq('a non-subagent item id falls back too', T2.H.here(), '#/sessions/sess-sdk');
  }

  // -------------------------------------------------------------------------
  console.log('\nThe status line while subagents run:');
  {
    const status = (T) => T.doc.getElementById('agent-status').textContent;
    const T = load();
    const stream = await openSDK(T);
    replay(stream, upTo(10));
    const s = T.sessions.find((x) => x.id === SDK.id);
    Object.assign(s, { running_subagents: 1, doing_now: 'Running 1 subagent', working_since: at(3).at });
    T.flushFrames();
    check('one: "Running · {title}"', status(T).startsWith('Running · ' + TITLE));
    check('with crowd\'s working timer', T.doc.querySelector('#agent-status .agent-timer[data-since]').dataset.since === at(3).at);
    // crowd says the run ended (a runner that died mid-subagent leaves its
    // item running): the line goes, though the item still says running.
    Object.assign(s, { running_subagents: 0, doing_now: null, working_since: null });
    T.renderAgentView();
    eq('crowd reports nothing running: no line', T.doc.getElementById('agent-status').textContent, '');

    const view = { order: ['k1', 'k2', 'k3'], items: new Map([
      ['k1', task('k1', 't1', 'One')], ['k2', task('k2', 't1', 'Two')], ['k3', task('k3', 't1', 'Three')]]) };
    eq('several: "Running N subagents", N from running_subagents',
      T.agentSubagentStatusLine(view, { running_subagents: 3, doing_now: 'Running 3 subagents' }).text, 'Running 3 subagents');
    const waiting = { order: view.order, items: new Map([...view.items].map(([k, v]) => [k, Object.assign({}, v, { status: 'waiting' })])) };
    eq('all waiting: "Waiting on N subagents"',
      T.agentSubagentStatusLine(waiting, { running_subagents: 3, doing_now: 'Running 3 subagents' }).text, 'Waiting on 3 subagents');
    eq('crowd\'s count wins over the items the view holds',
      T.agentSubagentStatusLine(view, { running_subagents: 2, doing_now: 'Running 2 subagents' }).text, 'Running 2 subagents');
    // N is crowd's alone: an item left running (a background subagent after
    // the turn ended, or a runner that died mid-subagent) never makes a line
    // crowd doesn't report, so the line and the sidebar badge agree.
    eq('an item still running that crowd doesn\'t count makes no line',
      T.agentSubagentStatusLine({ order: ['k1'], items: new Map([['k1', task('k1', 't1', 'Background')]]) },
        { running_subagents: 0, doing_now: null }), null);
    eq('crowd counts one the view doesn\'t hold: it is unnamed',
      T.agentSubagentStatusLine({ order: [], items: new Map() }, { running_subagents: 1, doing_now: 'Running 1 subagent' }).text,
      'Running a subagent');
    eq('a pending request keeps crowd\'s line',
      T.agentSubagentStatusLine(view, { running_subagents: 3, doing_now: 'Waiting for approval: Bash', pending_request: { kind: 'command' } }), null);
    eq('the main agent at work keeps crowd\'s line',
      T.agentSubagentStatusLine(view, { running_subagents: 0, doing_now: 'Thinking' }), null);
    eq('none running: nothing',
      T.agentSubagentStatusLine({ order: [], items: new Map() }, { running_subagents: 0, doing_now: null }), null);
  }

  // -------------------------------------------------------------------------
  console.log('\nRequests raised inside a subagent:');
  {
    const T = load();
    const stream = await openSDK(T);
    const resolved = (r, ms) => ({ type: 'request.resolved', session_seq: ++seq,
      payload: Object.assign({}, T.agentView.requests.get(r), { status: 'resolved', decision: 'accept', resolved_at: ts(ms) }) });
    replay(stream, [
      turnStarted('t1', 0),
      upsert(task('k1', 't1', 'Clean up')),
      upsert(bash('k1-b', 't1', 'rm -rf build', { parent_item_id: 'k1', status: 'waiting' })),
      requestOpened('req-1', 'k1-b', 'command', 'Bash'),
      upsert(bash('main-b', 't1', 'git status', { status: 'waiting' })),
      requestOpened('req-main', 'main-b', 'command', 'Bash'),
    ]);
    T.flushFrames();
    const row = rowFor(T, 'k1');
    eq('the row waits', row.querySelector('.agent-subagent-label').textContent, 'Waiting');
    eq('on the operator', row.querySelector('.agent-subagent-detail').textContent, 'Waiting for your approval: Bash');
    eq('a card\'s "from {title}" line', T.agentRequestFromLine(T.agentView.requests.get('req-1')), 'from Clean up');
    eq('none for the main thread\'s own request', T.agentRequestFromLine(T.agentView.requests.get('req-main')), null);
    const card = (id) => log(T).querySelector('[data-request="' + id + '"]');
    check('the main thread draws its own approval card', !!card('req-main'));
    check('not the subagent\'s', !card('req-1'));
    const bar = T.doc.getElementById('agent-request-bar');
    eq('the bar above the composer repeats the oldest, the subagent\'s', bar.querySelector('[data-request]').dataset.request, 'req-1');
    eq('saying where it is from', bar.querySelector('.agent-request-from').textContent, 'from Clean up');

    row.click();
    T.H.sync();
    T.flushFrames();
    check('its thread draws the subagent\'s approval card', !!card('req-1') && !!card('req-1').querySelector('button'));
    check('not the main thread\'s', !card('req-main'));
    const note = T.doc.getElementById('agent-thread-note');
    check('with its card here, the thread points nowhere else', note.hidden);
    check('the bar stays, to answer without scrolling', !bar.hidden);

    // A nested subagent asks: its card is in its own thread, and the thread
    // above points there.
    live(stream, upsert(task('k2', 't1', 'Check links', 'running', { parent_item_id: 'k1' })));
    live(stream, upsert(bash('k2-b', 't1', 'curl x', { parent_item_id: 'k2', status: 'waiting' })));
    live(stream, requestOpened('req-3', 'k2-b', 'command', 'Bash'));
    live(stream, resolved('req-1', 2000));
    live(stream, upsert(bash('k1-b', 't1', 'rm -rf build', { parent_item_id: 'k1', status: 'completed' })));
    T.flushFrames();
    check('the nested approval is not drawn here', !card('req-3'));
    check('the thread points to the nested subagent', !note.hidden
      && note.textContent.includes('Waiting for your approval in Check links'));
    const openApproval = note.querySelector('button');
    eq('with "Open approval"', openApproval.textContent, 'Open approval');
    T.scrolled.length = 0;
    openApproval.click();
    T.H.sync();
    T.flushFrames();
    eq('which opens the nested subagent\'s thread', T.H.here(), threadHash('k2'));
    check('and brings its card into view', !!card('req-3') && T.scrolled.includes(card('req-3')));
    live(stream, resolved('req-3', 3000));
    live(stream, upsert(bash('k2-b', 't1', 'curl x', { parent_item_id: 'k2', status: 'completed' })));
    T.flushFrames();
    check('answered: its card shows the outcome', !log(T).querySelector('.agent-approval') && !!log(T).querySelector('.agent-request-done'));

    // A question: answered in the main thread's panel, which needs the
    // composer, so a subagent's thread points there. (The panel waits for
    // live approvals, so the main thread's goes first.)
    live(stream, resolved('req-main', 3500));
    const question = { request_id: 'req-2', item_id: 'k1-q', turn_id: 't1', kind: 'user_input', status: 'pending',
      tool_name: 'AskUserQuestion', created_at: ts(4000), response_capability: { type: 'live' },
      questions: [{ id: 'q1', header: 'Target', question: 'Which build?', multi_select: false,
        options: [{ label: 'Debug' }, { label: 'Release' }] }] };
    live(stream, upsert(Object.assign(bash('k1-q', 't1', '', { parent_item_id: 'k1', status: 'waiting' }),
      { tool_name: 'AskUserQuestion', tool_kind: 'question', input: { questions: question.questions } })));
    live(stream, { type: 'request.opened', session_seq: ++seq, payload: question });
    T.flushFrames();
    check('a nested thread doesn\'t point at its parent\'s question', note.hidden);
    T.doc.querySelector('#agent-thread-bar .agent-thread-back').click();
    T.H.sync();
    T.flushFrames();
    eq('Back: the subagent\'s thread', T.H.here(), threadHash('k1'));
    const panel = T.doc.getElementById('agent-question');
    check('the question panel is hidden there', !!panel && panel.hidden);
    T.doc.body.dispatchEvent(new T.window.KeyboardEvent('keydown', { key: '1', bubbles: true }));
    check('so its digit keys pick nothing', !T.rpcCalls.some((c) => c.method === 'answer-question'));
    check('the thread says so', !note.hidden && note.textContent.includes('Waiting for your answer in the main thread'));
    const openQuestion = note.querySelector('button');
    eq('with "Open question"', openQuestion.textContent, 'Open question');
    eq('the bar says it waits', T.doc.querySelector('#agent-thread-bar .agent-subagent-label').textContent, 'Waiting');
    openQuestion.click();
    T.H.sync();
    T.flushFrames();
    eq('which goes to the main thread', T.H.here(), '#/sessions/sess-sdk');
    check('where the panel asks it', !panel.hidden && panel.dataset.request === 'req-2');
    check('nothing was picked by the key pressed in the thread', !panel.querySelector('.agent-question-option.selected'));
    eq('saying where it is from', panel.querySelector('.agent-request-from').textContent, 'from Clean up');
    check('and its first answer has focus', T.doc.activeElement === panel.querySelector('.agent-question-option'));
    live(stream, resolved('req-2', 5000));
    live(stream, upsert(bash('k1-q', 't1', '', { parent_item_id: 'k1', status: 'completed' })));
    T.flushFrames();
    check('answered: the panel goes', panel.hidden);
    eq('and the subagent runs again', rowFor(T, 'k1').querySelector('.agent-subagent-label').textContent, 'Running');
    rowFor(T, 'k1').click();
    T.H.sync();
    T.flushFrames();
    check('its thread points nowhere', note.hidden);

    // A launch that needs approval is a card while it waits, and the
    // subagent's row once answered.
    live(stream, upsert(task('k3', 't1', 'Gated', 'waiting')));
    live(stream, requestOpened('req-4', 'k3', 'permission', 'Task'));
    T.doc.querySelector('#agent-thread-bar .agent-thread-back').click();
    T.H.sync();
    T.flushFrames();
    check('a launch awaiting approval is its card', !!card('req-4') && !log(T).querySelector('.agent-subagent[data-item-id="k3"]'));
    live(stream, resolved('req-4', 6000));
    live(stream, upsert(task('k3', 't1', 'Gated', 'running')));
    T.flushFrames();
    check('approved: it is the subagent\'s row again', !card('req-4') && !!log(T).querySelector('.agent-subagent[data-item-id="k3"]'));
  }

  // -------------------------------------------------------------------------
  console.log('\nA subagent whose launch is older than the loaded items keeps its row and thread:');
  {
    // crowd's snapshot holds the newest 200 items, so a long subagent's
    // launch can be cut while its own items aren't.
    const T = load();
    const kids = [];
    for (let i = 0; i < 3; i++) {
      kids.push({ item: bash('c' + i, TURN, 'grep -r x' + i, { parent_item_id: TASK_ID }), ordinal: 10 + i });
    }
    kids.push({ item: { item_id: 'c-reply', turn_id: TURN, parent_item_id: TASK_ID, kind: 'assistant_message',
      status: 'running', text: 'Still looking' }, ordinal: 20 });
    const built = T.agentBuildTimeline({ entries: [
      { item_id: 'u1', turn_id: TURN, kind: 'user_message', status: 'completed', text: 'Go', delivery: 'start' },
      ...kids.map((k) => k.item),
      { item_id: 'a1', turn_id: TURN, kind: 'assistant_message', status: 'completed', text: 'Working on it.' },
    ], turns: new Map([[TURN, { status: 'running' }]]) });
    eq('the main thread draws a stand-in where its first item was', built.map((r) => r.type).slice(0, 3),
      ['user', 'subagent', 'assistant']);
    eq('named as one', built[1].title, 'Earlier subagent');
    eq('running while one of its items is', built[1].status, 'running');
    eq('its progress is its latest item', built[1].detail, 'Still looking');
    const again = T.agentBuildTimeline({ entries: [...kids.map((k) => k.item)], turns: new Map() });
    check('an unchanged stand-in is the same item, so its row keeps its node', again[0].item === built[1].item);

    const stream = await openSDK(T);
    snapshot(stream, { items: [
      { item: { item_id: 'u1', turn_id: TURN, kind: 'user_message', status: 'completed', text: 'Go', delivery: 'start' }, ordinal: 5 },
      ...kids,
    ], turns: [{ turn_id: TURN, status: 'running' }], open_requests: [] });
    T.flushFrames();
    const row = rowFor(T, TASK_ID);
    check('the view draws its row', !!row && row.querySelector('.agent-subagent-title').textContent === 'Earlier subagent');
    check('none of its items in the main thread', !rowFor(T, 'c0') && !log(T).querySelector('.agent-assistant'));
    row.click();
    T.H.sync();
    T.flushFrames();
    eq('it opens its thread', T.H.here(), threadHash(TASK_ID));
    check('which is not treated as unknown', T.doc.getElementById('agent-view').classList.contains('thread-open'));
    eq('its items render there', ['c0', 'c1', 'c2'].map((id) => !!rowFor(T, id) || !!log(T).querySelector('[data-item-id="group:' + id + '"]')
      || log(T).textContent.includes('grep')), [true, true, true]);
    check('its reply too', log(T).querySelector('.agent-assistant').textContent.includes('Still looking'));
    check('it says why there is no prompt', log(T).firstElementChild.textContent.includes('started before the loaded history'));
    eq('the bar names it', T.doc.querySelector('#agent-thread-bar .agent-thread-title').textContent, 'Earlier subagent');
    eq('with its status', T.doc.querySelector('#agent-thread-bar .agent-subagent-label').textContent, 'Running');

    // A cold link to it, from another client, is not bounced either.
    const T2 = load();
    T2.window.location.hash = threadHash(TASK_ID);
    T2.H.sync();
    await T2.applyRoute(T2.parseRoute(T2.window.location.hash));
    await settle();
    snapshot(T2.stream(), { items: kids, turns: [{ turn_id: TURN, status: 'running' }], open_requests: [] });
    T2.flushFrames();
    T2.H.sync();
    eq('a cold link to a thread with loaded items stays', T2.H.here(), threadHash(TASK_ID));
    check('and shows them', T2.doc.getElementById('agent-view').classList.contains('thread-open') && !!T2.doc.querySelector('#agent-log [data-item-id]'));

    // Its items finish: it isn't claimed to be running any more.
    const done = kids.map((k) => ({ item: Object.assign({}, k.item, { status: 'completed' }), ordinal: k.ordinal }));
    snapshot(stream, { items: done, turns: [{ turn_id: TURN, status: 'completed' }], open_requests: [] });
    T.flushFrames();
    eq('settled items: the stand-in is Idle, not Running', T.doc.querySelector('#agent-thread-bar .agent-subagent-label').textContent, 'Idle');
    check('and its thread shows no live work', !log(T).querySelector('.agent-working') && !log(T).querySelector('.agent-thinking-live'));
    // A request from it: "from a subagent".
    T.agentView.items.set('c-ask', { item_id: 'c-ask', turn_id: TURN, parent_item_id: TASK_ID, kind: 'tool_call', status: 'waiting' });
    eq('a request from it reads "from a subagent"', T.agentRequestFromLine({ request_id: 'r', item_id: 'c-ask' }), 'from a subagent');
  }

  // -------------------------------------------------------------------------
  console.log('\nA subagent of an earlier turn read back from the transcript (crow#1686):');
  {
    const IMPORTED = JSON.parse(fs.readFileSync(path.join(FIXTURES, 'imported-history.json'), 'utf8'))
      .map((e) => Object.assign({}, e, { session_seq: e.runner_seq }));
    const IMPORTED_TASK = 'item:claude:toolu_01HistTask1';
    const T = load();
    replay(await openSDK(T), IMPORTED);
    T.flushFrames();
    const row = rowFor(T, IMPORTED_TASK);
    check('its row shows', !!row && row.classList.contains('agent-subagent'));
    eq('finished', row.querySelector('.agent-subagent-label').textContent, 'Completed');
    row.click();
    T.H.sync();
    T.flushFrames();
    eq('it opens its thread', T.H.here(), threadHash(IMPORTED_TASK));
    const lg = log(T);
    check('with its prompt at the top', lg.firstElementChild.classList.contains('agent-subagent-prompt')
      && lg.firstElementChild.textContent.includes('Run swift test and report failures.'));
    eq('and a note that its steps are in the transcript only', [...lg.querySelectorAll('.agent-placeholder')].map((n) => n.textContent),
      ['This subagent ran before the session switched to the SDK runtime: its steps are in the transcript only.']);
    check('then its result', lg.lastElementChild.textContent.includes('All 42 tests pass.'));
    check('nothing reads working', !lg.querySelector('.agent-working'));

    // A live subagent's empty thread has no such note.
    const T2 = load();
    replay(await openSDK(T2), upTo(4));
    T2.flushFrames();
    rowFor(T2, TASK_ID).click();
    T2.H.sync();
    T2.flushFrames();
    check('a live subagent\'s thread has no note', !log(T2).textContent.includes('transcript only'));
  }

  // -------------------------------------------------------------------------
  console.log('\nA subagent\'s thread draws typed tool rows; the Tasks panel stays the main thread\'s:');
  {
    const T = load();
    const stream = await openSDK(T);
    const editId = 'item:claude:toolu_01ChildEdit1';
    replay(stream, upTo(10).concat([
      upsert({ item_id: 'item:claude:main#todo_list', turn_id: TURN, kind: 'todo_list', status: 'running',
        todos: [{ content: 'Find the readers', status: 'in_progress', active_form: 'Finding the readers' },
          { content: 'Report', status: 'pending' }] }),
      upsert({ item_id: 'item:claude:child#todo_list', turn_id: TURN, parent_item_id: TASK_ID, kind: 'todo_list',
        status: 'running', todos: [{ content: 'Grep', status: 'in_progress', active_form: 'Grepping' }] }),
      upsert({ item_id: editId, turn_id: TURN, parent_item_id: TASK_ID, kind: 'tool_call', status: 'completed',
        tool_name: 'Edit', tool_kind: 'file_change',
        input: { file_path: '/w/notes.txt', old_string: 'one', new_string: 'two' },
        result: { type: 'file_change', change: 'update', file_path: '/w/notes.txt', hunks: [
          { old_start: 3, old_lines: 1, new_start: 3, new_lines: 1, lines: ['-one', '+two'] }] } }),
    ]));
    T.flushFrames();
    const panel = T.doc.getElementById('agent-tasks');
    check('the main thread shows its Tasks panel', !!panel && !panel.hidden && display(T, '#agent-tasks') !== 'none');
    eq('with the main conversation\'s list', panel.querySelector('.agent-tasks-count').textContent, '0/2');
    check('no task list is a row', !rowFor(T, 'item:claude:main#todo_list') && !rowFor(T, 'item:claude:child#todo_list'));
    check('the child\'s edit stays out of the main thread', !rowFor(T, editId));

    log(T).querySelector('.agent-subagent').click();
    T.H.sync();
    eq('the thread is open', T.H.here(), threadHash(TASK_ID));
    const edit = rowFor(T, editId);
    check('the child\'s edit draws as a typed row', !!edit && edit.querySelector('.agent-row-summary').textContent.includes('Edited'));
    edit.querySelector('.agent-row-summary').click();
    T.flushFrames();
    eq('which opens to its diff', [...rowFor(T, editId).querySelectorAll('.agent-diff-line')].map((l) => l.className.includes('del') ? '-' : l.className.includes('add') ? '+' : ' ').join(''), '-+');
    check('the child\'s task list is not a row in its thread', !rowFor(T, 'item:claude:child#todo_list'));
    eq('the Tasks panel is hidden in a subagent\'s thread', display(T, '#agent-tasks'), 'none');

    T.doc.querySelector('.agent-thread-back').click();
    await T.H.pending;
    await settle();
    T.flushFrames();
    check('back in the main thread, the panel shows again', display(T, '#agent-tasks') !== 'none');
    eq('still the main list', T.doc.getElementById('agent-tasks').querySelector('.agent-tasks-count').textContent, '0/2');
  }

  // -------------------------------------------------------------------------
  console.log('\nLeaving the session clears the thread:');
  {
    const T = load();
    const stream = await openSDK(T);
    replay(stream, upTo(10));
    T.flushFrames();
    log(T).querySelector('.agent-subagent').click();
    T.H.sync();
    await T.selectSession(TERM.id);
    await settle();
    check('the bar is cleared', T.doc.getElementById('agent-thread-bar').hidden);
    check('thread mode is off', !T.doc.getElementById('agent-view').classList.contains('thread-open'));
    check('the subscription closed', stream.closed === true);
  }

  console.log(failed ? '\n' + failed + ' failed' : '\nall passed');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
