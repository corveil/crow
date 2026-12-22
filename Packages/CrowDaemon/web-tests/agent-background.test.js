const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1698: background work in the SDK session view (agent-background.js,
// with agent-view.js, agent-timeline.js, agent-tools.js, agent-subagents.js
// and session-row.js). Runs the real client scripts under jsdom with a fake
// `subscribeAgentEvents`, fed #1695's golden `background-tasks.json` (a
// background `make parity`, a Monitor and a background subagent that outlive
// their turn, then two wakes), and checks:
//   - the status line after the turn: one task ("Running · {title} · time"),
//     several ("Running 1 subagent, 1 command and 1 Monitor"), the newest
//     subagent progress as its detail, Details and Stop; a turn takes the
//     line back; it leaves with the last task, and with crowd's list empty;
//   - Details: each live task's kind, title, time, a link to its card (a
//     subagent's opens its thread) and Stop with "Stopping…" until the task
//     leaves; Stop all; a refusal says why;
//   - the background Bash card: "Running in background" with its time, then
//     how it ended and its summary, never the launch placeholder;
//   - subagent rows: the task's latest progress; a group counts working and
//     done;
//   - the sidebar row's "N running" badge with no turn open;
//   - the wake label: "Woke when `make` finished";
//   - a snapshot's `tasks` stand in for the events before it;
//   - no full command line in the line, Details or the badge.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  onHashChange: () => onHashChange(),
  agentBuildTimeline: (m) => agentBuildTimeline(m),
  agentBackgroundStatus: (v, s) => agentBackgroundStatus(v, s),
  agentTaskCountPhrase: (t) => agentTaskCountPhrase(t),
  onAgentViewSessions: () => onAgentViewSessions(),
  sessionRow: (s) => sessionRow(s),
  get agentView() { return agentView; },
  get agentRenderCount() { return agentRenderCount; },
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  uiConfig,
  agentOpenTaskCard: (v, id) => agentOpenTaskCard(v, id),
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
const SCENARIO = JSON.parse(fs.readFileSync(path.join(FIXTURES, 'background-tasks.json'), 'utf8'));
const withSeq = (e) => Object.assign({}, e, { session_seq: e.runner_seq });
const upTo = (n) => SCENARIO.filter((e) => e.runner_seq <= n).map(withSeq);
const at = (seq) => withSeq(SCENARIO.find((e) => e.runner_seq === seq));

const PARITY = 'bnteuyrlu';
const MONITOR = 'bqx595gla';
const SURVEY = 'a7d6c3dd1a28e6929';
const PARITY_ITEM = 'item:claude:toolu_01BgParity1';
const MONITOR_ITEM = 'item:claude:toolu_01BgMonitor1';
const SURVEY_ITEM = 'item:claude:toolu_01BgSurvey1';
const START = Date.parse('2026-12-08T19:20:00.200Z');
// The Monitor's command line: it may not reach the line, Details, the badge
// or a wake label. (The command's own line, `make parity`, is also in the
// description the model gave it, so it can't tell.)
const COMMAND_LINES = ['tail -f build.log', 'grep --line-buffered'];

// crowd's `background_tasks` for the fixture's tasks (crow#1696): what runs.
const SUMMARY = {
  [PARITY]: { task_id: PARITY, kind: 'shell', description: 'Run make parity gates in the background',
    started_at: '2026-12-08T19:20:00.200Z', parent_task_id: null },
  [MONITOR]: { task_id: MONITOR, kind: 'monitor', description: 'Watch the build log for errors',
    started_at: '2026-12-08T19:20:00.210Z', parent_task_id: null },
  [SURVEY]: { task_id: SURVEY, kind: 'subagent', description: 'Survey the open PRs',
    started_at: '2026-12-08T19:20:00.220Z', parent_task_id: null },
};
const running = (...ids) => ids.map((id) => SUMMARY[id]);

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
  T.server = { sessions: (o.sessions || [Object.assign({}, SDK)]).slice() };
  T.rpcCalls = [];
  // `stop-agent-task` answers what the test says (`T.stopAnswer`), once
  // released (`T.releaseStop`), so "Stopping…" can be seen in between.
  T.pendingStops = [];
  T.setRpc((method, params) => {
    T.rpcCalls.push({ method, params });
    if (method === 'list-sessions') return Promise.resolve({ sessions: T.server.sessions });
    if (method === 'list-terminals') return Promise.resolve({ terminals: [] });
    if (method === 'get-config') return Promise.resolve({ config: '{}' });
    if (method === 'stop-agent-task') {
      return new Promise((resolve, reject) => T.pendingStops.push({ params, resolve, reject }));
    }
    return Promise.resolve({});
  });
  T.sessions = T.server.sessions.slice();
  T.sessionsLoaded = true;
  T.stream = () => T.streams[T.streams.length - 1];
  T.session = () => T.sessions.find((x) => x.id === SDK.id);
  // crowd's row moved on: the view follows it, as a list-sessions refresh does.
  T.setRow = (patch) => { Object.assign(T.session(), patch); T.onAgentViewSessions(); T.flushFrames(); };
  return T;
}

function feed(stream, e) {
  const p = e.payload || {};
  if (e.type === 'item.upserted') stream.items.set(p.item_id, p);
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

function log(T) { return T.doc.getElementById('agent-log'); }
function line(T) { return T.doc.getElementById('agent-status'); }
function panel(T) { return T.doc.getElementById('agent-background'); }
function rowFor(T, id) { return log(T).querySelector('[data-item-id="' + id + '"]'); }
const text = (n) => (n ? n.textContent.replace(/\s+/g, ' ').trim() : null);
// A line's parts, as it reads: its spans' text, spaced (CSS spaces them).
const parts = (n) => (n ? [...n.querySelectorAll('span')].map((x) => x.textContent).filter(Boolean).join(' ') : null);
const noCommandLine = (s) => !COMMAND_LINES.some((c) => String(s || '').includes(c));

async function openSDK(T) {
  await T.selectSession(SDK.id);
  await settle();
  return T.stream();
}

// The session after the first turn: all three still run, no turn open.
const AFTER_TURN = {
  agent_state: 'idle', activity: 'working', working_since: '2026-12-08T19:20:00.000Z',
  doing_now: 'Running 1 subagent and 1 background command', running_subagents: 1,
  background_tasks: running(PARITY, MONITOR, SURVEY),
};

(async () => {
  // -------------------------------------------------------------------------
  console.log('The status line after the turn, with several tasks:');
  {
    const T = load();
    T.setNow(START + 75000);
    const stream = await openSDK(T);
    replay(stream, upTo(15));
    T.setRow(AFTER_TURN);
    T.flushFrames();
    const l = line(T);
    check('the line is up, in its background state', l.classList.contains('active') && l.classList.contains('background'));
    eq('it counts them by kind, not crowd\'s doing_now', text(l.querySelector('.agent-status-doing')),
      'Running 1 subagent, 1 command and 1 Monitor');
    eq('its time runs from the first one\'s start', l.querySelector('.agent-timer').dataset.since, '2026-12-08T19:20:00.200Z');
    eq('and reads it at once', l.querySelector('.agent-timer').textContent, '1m 15s');
    check('no detail yet: the subagent has made no progress', !l.querySelector('.agent-status-detail'));
    const buttons = [...l.querySelectorAll('button')].map((b) => b.textContent);
    eq('Details and Stop all', buttons, ['Details', 'Stop all']);
    eq('Details is collapsed', l.querySelector('.agent-background-toggle').getAttribute('aria-expanded'), 'false');
    check('no command line on the line', noCommandLine(l.textContent));

    // The subagent's progress (task_progress) is the detail.
    const pulse = l.querySelector('.agent-working-dot');
    const toggle = l.querySelector('.agent-background-toggle');
    const subagentDot = log(T).querySelector('.agent-subagent-dot');
    live(stream, at(16));
    T.flushFrames();
    check('progress keeps the line\'s dot and its Details button (crow#1898)', !!pulse
      && l.querySelector('.agent-working-dot') === pulse && l.querySelector('.agent-background-toggle') === toggle);
    check('and the subagent row\'s dot', !!subagentDot && log(T).querySelector('.agent-subagent-dot') === subagentDot);
    eq('the newest subagent progress is the detail', text(l.querySelector('.agent-status-detail')), 'Listing open PRs');
    // Ticks move the time without a redraw.
    const before = T.agentRenderCount;
    const timer = l.querySelector('.agent-timer');
    T.setNow(START + 200000);
    T.tickTimers();
    eq('a tick moves it', timer.textContent, '3m 20s');
    eq('ticks never redraw the log', T.agentRenderCount, before);

    // A turn opens (a message, or a wake): its own line takes over.
    T.setRow({ agent_state: 'working', doing_now: 'Thinking' });
    live(stream, { type: 'turn.started', session_seq: 900, at: '2026-12-08T19:23:00.000Z',
      payload: { turn_id: 'turn:x', status: 'running', user_item_id: 'u1' } });
    T.flushFrames();
    // (Its subagent still runs, so the turn's line names it: #1687's line.)
    check('during a turn the line is the turn\'s', !line(T).classList.contains('background')
      && line(T).classList.contains('active') && !!line(T).querySelector('.agent-status-doing'));
    check('and has no Details or Stop', !line(T).querySelector('.agent-background-toggle'));
    live(stream, { type: 'turn.completed', session_seq: 901, at: '2026-12-08T19:23:05.000Z',
      payload: { turn_id: 'turn:x', status: 'completed', duration_ms: 5000 } });
    T.setRow({ agent_state: 'idle', doing_now: 'Running 1 subagent and 1 background command' });
    T.flushFrames();
    check('the turn over, background work has the line again', line(T).classList.contains('background'));

    // A pending request is the turn's business; an exited agent runs nothing.
    T.setRow({ pending_request: { id: 'r', kind: 'command', tool_name: 'Bash' } });
    check('a pending request keeps crowd\'s line', !line(T).classList.contains('background'));
    T.setRow({ pending_request: null, agent_state: 'exited' });
    check('an exited agent shows no background line', !line(T).classList.contains('background'));
    T.setRow({ agent_state: 'idle' });

    // Tasks end: the subagent (its event first, crowd's list later), the
    // Monitor, then the command; the line leaves with the last.
    live(stream, at(17));
    T.flushFrames();
    eq('an end the stream carried drops it before crowd\'s list catches up',
      text(line(T).querySelector('.agent-status-doing')), 'Running 1 command and 1 Monitor');
    check('and its progress goes with it', !line(T).querySelector('.agent-status-detail'));
    T.setRow({ background_tasks: running(PARITY) });
    eq('one left: "Running · {its description}"', text(line(T).querySelector('.agent-status-doing')),
      'Running · Run make parity gates in the background');
    eq('timed from its own start', line(T).querySelector('.agent-timer').dataset.since, SUMMARY[PARITY].started_at);
    eq('its Stop is for it alone', line(T).querySelector('.agent-background-stop').getAttribute('aria-label'),
      'Stop Run make parity gates in the background');
    T.setRow({ background_tasks: [], activity: 'done', doing_now: null, working_since: null, running_subagents: 0 });
    check('the line leaves with the last task', !line(T).classList.contains('background')
      && !line(T).classList.contains('active') && text(line(T)) === '');
    check('Details goes too', panel(T).hidden);
  }

  // -------------------------------------------------------------------------
  console.log('\nOne task, and a Monitor alone while the session reads done:');
  {
    const T = load();
    T.setNow(START + 192000);
    const stream = await openSDK(T);
    replay(stream, upTo(15));
    T.setRow({ agent_state: 'idle', activity: 'working', working_since: '2026-12-08T19:20:00.000Z',
      background_tasks: running(PARITY) });
    T.flushFrames();
    eq('"Running · {description} · time"', parts(line(T).querySelector('.agent-status-main')),
      'Running · Run make parity gates in the background · 3m 12s');
    eq('Details and Stop', [...line(T).querySelectorAll('button')].map((b) => b.textContent), ['Details', 'Stop']);
    // A Monitor alone lets crowd read done (keepsSessionWorking): the line
    // shows it all the same.
    T.setRow({ activity: 'done', working_since: null, doing_now: null, background_tasks: running(MONITOR) });
    eq('a Monitor shows whatever activity says', text(line(T).querySelector('.agent-status-doing')),
      'Running · Watch the build log for errors');
    eq('with its own time', line(T).querySelector('.agent-timer').dataset.since, SUMMARY[MONITOR].started_at);
    eq('the count phrase', T.agentTaskCountPhrase([{ kind: 'shell' }, { kind: 'shell' }, { kind: 'subagent' }, { kind: 'mystery' }]),
      '1 subagent, 2 commands and 1 task');
  }

  // -------------------------------------------------------------------------
  console.log('\nDetails lists each task, links to its card, and stops it:');
  {
    const T = load();
    T.setNow(START + 60000);
    const stream = await openSDK(T);
    replay(stream, upTo(16));
    T.setRow(AFTER_TURN);
    T.flushFrames();
    check('Details is hidden until opened', panel(T).hidden);
    line(T).querySelector('.agent-background-toggle').click();
    T.flushFrames();
    const p = panel(T);
    check('Details opens above the line', !p.hidden && p.nextElementSibling === line(T));
    eq('its toggle says so', line(T).querySelector('.agent-background-toggle').getAttribute('aria-expanded'), 'true');
    const items = [...p.querySelectorAll('.agent-background-task')];
    eq('one row per live task, oldest first', items.map((li) => li.dataset.taskId), [PARITY, MONITOR, SURVEY]);
    eq('each with its kind', items.map((li) => li.querySelector('.agent-background-kind').getAttribute('aria-label')),
      ['Command', 'Monitor', 'Subagent']);
    check('drawn as an icon', !!items[0].querySelector('.agent-background-kind svg'));
    eq('its title: the description, a subagent\'s launch title',
      items.map((li) => text(li.querySelector('.agent-background-open'))),
      ['Run make parity gates in the background', 'Watch the build log for errors', 'Survey the open PRs']);
    eq('a subagent\'s progress under its title', text(items[2].querySelector('.agent-background-detail')), 'Listing open PRs');
    eq('its time', items.map((li) => li.querySelector('.agent-background-time').dataset.since),
      [SUMMARY[PARITY].started_at, SUMMARY[MONITOR].started_at, SUMMARY[SURVEY].started_at]);
    eq('and reads it', text(items[0].querySelector('.agent-background-time')), '1m 00s');
    eq('a Stop each', items.map((li) => li.querySelector('.agent-background-task-stop').getAttribute('aria-label')),
      ['Stop Run make parity gates in the background', 'Stop Watch the build log for errors', 'Stop Survey the open PRs']);
    check('Stop all', !!p.querySelector('.agent-background-stop-all'));
    check('it says a stop never stops the session', text(p).includes('Stopping a task never stops the session'));
    check('no command line in Details', noCommandLine(p.textContent));

    // The command's link: its card, in the folded turn, opened and in view.
    const card = rowFor(T, PARITY_ITEM);
    const fold = card.closest('details.agent-fold');
    check('the card sits in the finished turn\'s fold, closed', !!fold && !fold.open);
    items[0].querySelector('.agent-background-open').click();
    T.flushFrames();
    check('the link opens the fold around the card', fold.open);
    check('and brings the card into view', T.scrolled.includes(rowFor(T, PARITY_ITEM)));
    check('Details closes behind it', panel(T).hidden);
    eq('the main thread stays', T.agentView.thread, null);

    // The subagent's link opens its thread.
    line(T).querySelector('.agent-background-toggle').click();
    T.flushFrames();
    panel(T).querySelectorAll('.agent-background-open')[2].click();
    await settle();
    T.flushFrames();
    eq('a subagent opens its thread', T.agentView.thread, SURVEY_ITEM);
    await T.onHashChange();
    T.window.location.hash = '#/sessions/' + SDK.id;
    await T.onHashChange();
    T.flushFrames();
    eq('back on the main thread', T.agentView.thread, null);

    // Stop one: "Stopping…" until it leaves, through the stop RPC.
    line(T).querySelector('.agent-background-toggle').click();
    T.flushFrames();
    panel(T).querySelector('[data-task-id="' + MONITOR + '"] .agent-background-task-stop').click();
    T.flushFrames();
    const call = T.rpcCalls.filter((c) => c.method === 'stop-agent-task').pop();
    eq('it calls stop-agent-task for that task', [call.params.session_id, call.params.task_id, call.params.all],
      [SDK.id, MONITOR, undefined]);
    check('with a command id', typeof call.params.command_id === 'string' && call.params.command_id.length > 0);
    const stopBtn = () => panel(T).querySelector('[data-task-id="' + MONITOR + '"] .agent-background-task-stop');
    eq('the task reads Stopping…', [stopBtn().textContent, stopBtn().disabled], ['Stopping…', true]);
    T.pendingStops.shift().resolve({ session_id: SDK.id, task_id: MONITOR, stopped: true, status: 'stopped' });
    await settle();
    T.flushFrames();
    eq('stopped, it stays Stopping… until it leaves', stopBtn().textContent, 'Stopping…');
    live(stream, at(22));
    T.flushFrames();
    check('its end takes it out of Details', !panel(T).querySelector('[data-task-id="' + MONITOR + '"]'));
    T.setRow({ background_tasks: running(PARITY, SURVEY) });
    eq('the line counts what is left', text(line(T).querySelector('.agent-status-doing')), 'Running 1 subagent and 1 command');

    // A refusal says why, and offers Stop again.
    panel(T).querySelector('[data-task-id="' + PARITY + '"] .agent-background-task-stop').click();
    T.pendingStops.shift().resolve({ session_id: SDK.id, task_id: PARITY, stopped: false, reason: 'timeout' });
    await settle();
    T.flushFrames();
    const parityRow = panel(T).querySelector('[data-task-id="' + PARITY + '"]');
    eq('a timeout says so', text(parityRow.querySelector('.agent-background-error')), 'It didn’t stop within 5 s');
    eq('and Stop is back', [parityRow.querySelector('.agent-background-task-stop').textContent,
      parityRow.querySelector('.agent-background-task-stop').disabled], ['Stop', false]);
    panel(T).querySelector('[data-task-id="' + PARITY + '"] .agent-background-task-stop').click();
    T.pendingStops.shift().resolve({ session_id: SDK.id, task_id: PARITY, stopped: false, reason: 'unsupported' });
    await settle();
    T.flushFrames();
    eq('an unsupported kind says so', text(panel(T).querySelector('[data-task-id="' + PARITY + '"] .agent-background-error')),
      'This kind of task can’t be stopped from here');
    panel(T).querySelector('[data-task-id="' + PARITY + '"] .agent-background-task-stop').click();
    T.pendingStops.shift().reject(new Error('The SDK runtime didn’t take the task stop'));
    await settle();
    T.flushFrames();
    eq('a failed call says so', text(panel(T).querySelector('[data-task-id="' + PARITY + '"] .agent-background-error')),
      'Couldn’t stop it: The SDK runtime didn’t take the task stop');

    // Stop all: every task, never the session.
    panel(T).querySelector('.agent-background-stop-all').click();
    T.flushFrames();
    const all = T.rpcCalls.filter((c) => c.method === 'stop-agent-task').pop();
    eq('Stop all asks for all, not one', [all.params.all, all.params.task_id], [true, undefined]);
    check('it never interrupts the session', !T.rpcCalls.some((c) => c.method === 'interrupt'));
    eq('every task reads Stopping…', [...panel(T).querySelectorAll('.agent-background-task-stop')].map((b) => b.textContent),
      ['Stopping…', 'Stopping…']);
    eq('Stop all too', panel(T).querySelector('.agent-background-stop-all').textContent, 'Stopping…');
    eq('and the line\'s Stop all', line(T).querySelector('.agent-background-stop').textContent, 'Stopping…');
    T.pendingStops.shift().resolve({ session_id: SDK.id, all: true, stopped: false, tasks: [
      { task_id: PARITY, stopped: true, status: 'stopped' },
      { task_id: SURVEY, stopped: false, reason: 'failed', error: 'refused' },
    ] });
    await settle();
    T.flushFrames();
    eq('one that refused says why', text(panel(T).querySelector('[data-task-id="' + SURVEY + '"] .agent-background-error')),
      'Couldn’t stop it: refused');
    eq('one that stopped waits to leave', panel(T).querySelector('[data-task-id="' + PARITY + '"] .agent-background-task-stop').textContent,
      'Stopping…');
    T.setRow({ background_tasks: [] });
    check('when the last leaves, so do the line and Details', panel(T).hidden && !line(T).classList.contains('background'));
  }

  // -------------------------------------------------------------------------
  console.log('\nThe background Bash card:');
  {
    const T = load();
    T.setNow(START + 62000);
    const stream = await openSDK(T);
    replay(stream, upTo(15));
    T.setRow(AFTER_TURN);
    T.flushFrames();
    const card = () => rowFor(T, PARITY_ITEM);
    const chip = () => card().querySelector('.agent-chip-background');
    eq('"Running in background" with its time', text(chip()), 'Running in background 1m 02s');
    eq('timed from its task\'s start', chip().querySelector('.agent-timer').dataset.since, SUMMARY[PARITY].started_at);
    check('the launch placeholder isn\'t shown', !card().textContent.includes('Command running in background'));
    eq('its body says it runs in the background', text(card().querySelector('.agent-call-note')),
      'Running in background. Crow shows how it ends when it finishes.');
    // The Monitor, a generic row, is named by its description.
    eq('a Monitor reads by its description', parts(rowFor(T, MONITOR_ITEM).querySelector('.agent-call-head')),
      'Monitor Watch the build log for errors');

    // The task ends: its status and summary in place of the placeholder.
    for (const n of [28, 29]) live(stream, at(n));
    T.flushFrames();
    eq('then how it ended, and how long it ran', text(chip()), 'Completed · 1m 31s');
    check('no timer left', !chip().querySelector('[data-since]'));
    eq('its summary is the output', text(card().querySelector('.agent-output')),
      'Background command "Run make parity gates in the background" completed (exit code 0)');

    // A failed one, a stopped one, and one whose task left no summary.
    const ended = (status, extra) => T.agentBuildTimeline({ entries: [Object.assign({ item_id: 'b1', turn_id: 't',
      kind: 'tool_call', tool_name: 'Bash', tool_kind: 'command', status: 'completed',
      started_at: '2026-12-08T19:20:00.000Z', completed_at: '2026-12-08T19:20:30.000Z',
      input: { command: 'make test', run_in_background: true },
      output_text: 'Command running in background with ID: zz. Output is being written to: /tmp/zz.output' }, extra || {})],
    turns: new Map([['t', { status: 'completed', started_at: '2026-12-08T19:20:00.000Z', ended_at: '2026-12-08T19:20:01.000Z' }]]),
    tasks: new Map([['zz', { task_id: 'zz', kind: 'shell', status, item_id: 'b1', description: 'make test',
      started_at: '2026-12-08T19:20:00.000Z', ended_at: '2026-12-08T19:20:30.000Z', is_backgrounded: true }]]) });
    check('a timeline with no view builds', ended('failed').length > 0);
    // The card's own chip reads the open view's tasks: draw one into this view.
    T.agentView.tasks.set('zz', { task_id: 'zz', kind: 'shell', status: 'failed', item_id: 'b1', description: 'make test',
      started_at: '2026-12-08T19:20:00.000Z', ended_at: '2026-12-08T19:20:30.000Z', is_backgrounded: true });
    live(stream, { type: 'item.upserted', session_seq: 950, payload: { item_id: 'b1', turn_id: 'turn:claude:0a1b2c3d-1695-4a6b-8c7d-000000000001',
      kind: 'tool_call', tool_name: 'Bash', tool_kind: 'command', status: 'failed', is_error: true,
      started_at: '2026-12-08T19:20:00.000Z', completed_at: '2026-12-08T19:20:30.000Z',
      input: { command: 'make test', run_in_background: true },
      output_text: 'Background command "make test" failed with exit code 2' } });
    T.flushFrames();
    eq('a failed one says Failed and how long', text(rowFor(T, 'b1').querySelector('.agent-chip-background')), 'Failed · 30s');
    eq('with its summary', text(rowFor(T, 'b1').querySelector('.agent-output')), 'Background command "make test" failed with exit code 2');
    T.agentView.tasks.set('zz', Object.assign({}, T.agentView.tasks.get('zz'), { status: 'stopped' }));
    live(stream, { type: 'item.upserted', session_seq: 951, payload: Object.assign({}, T.agentView.items.get('b1'),
      { status: 'interrupted', is_error: false,
        output_text: 'Command running in background with ID: zz. Output is being written to: /tmp/zz.output' }) });
    T.flushFrames();
    eq('a stopped one says Stopped', text(rowFor(T, 'b1').querySelector('.agent-chip-background')), 'Stopped · 30s');
    eq('with no summary, never the placeholder', text(rowFor(T, 'b1').querySelector('.agent-call-note')), 'Stopped in background');
    check('the placeholder stays out', !rowFor(T, 'b1').textContent.includes('Command running in background'));
    // A foreground command keeps its own row.
    live(stream, { type: 'item.upserted', session_seq: 952, payload: { item_id: 'f1', turn_id: 'turn:claude:0a1b2c3d-1695-4a6b-8c7d-000000000001',
      kind: 'tool_call', tool_name: 'Bash', tool_kind: 'command', status: 'running', started_at: '2026-12-08T19:20:00.000Z',
      input: { command: 'swift build' } } });
    T.flushFrames();
    check('a foreground command is not a background one', !rowFor(T, 'f1').querySelector('.agent-chip-background')
      && text(rowFor(T, 'f1').querySelector('.agent-chip-running')).startsWith('Running '));

    // No task for it (a turn read back from a terminal transcript, crow#1686,
    // or a runner older than crow#1695): only its launch is known.
    const noTask = (id, seq, extra) => live(stream, { type: 'item.upserted', session_seq: seq, payload: Object.assign({
      item_id: id, turn_id: 'turn:claude:0a1b2c3d-1695-4a6b-8c7d-000000000001', kind: 'tool_call', tool_name: 'Bash',
      tool_kind: 'command', status: 'completed', started_at: '2026-12-08T19:20:00.000Z', completed_at: '2026-12-08T19:20:00.100Z',
      input: { command: 'npm run dev', description: 'Start the dev server', run_in_background: true },
      output_text: 'Command running in background with ID: nt' + seq + '. Output is being written to: /tmp/nt.output' }, extra || {}) });
    noTask('n1', 953);
    T.flushFrames();
    const n1 = rowFor(T, 'n1');
    eq('no task: it only started, as far as the view knows', text(n1.querySelector('.agent-chip-background')), 'Started in background');
    check('no outcome, no time', !/Completed|Failed|Stopped|\d+s\b/.test(text(n1.querySelector('.agent-chip-background')))
      && !n1.querySelector('.agent-chip-background [data-since]'));
    eq('its body says what isn\'t known', text(n1.querySelector('.agent-call-note')),
      'Started in background. Crow has no record of how it ended.');
    check('and never the launch placeholder', !n1.textContent.includes('Command running in background'));
    noTask('n2', 954, { output_text: 'Background command "Start the dev server" failed with exit code 1', is_error: true });
    T.flushFrames();
    eq('no task, but its own output says how it ended: that, with no time',
      [text(rowFor(T, 'n2').querySelector('.agent-chip-background')), text(rowFor(T, 'n2').querySelector('.agent-output'))],
      ['Failed', 'Background command "Start the dev server" failed with exit code 1']);
    noTask('n3', 955, { status: 'interrupted' });
    T.flushFrames();
    check('no task, interrupted: the call\'s own row says so', !rowFor(T, 'n3').querySelector('.agent-chip-background')
      && text(rowFor(T, 'n3')).includes('Stopped'));
  }

  // -------------------------------------------------------------------------
  console.log('\nSubagent rows show their task\'s progress; a group counts working and done:');
  {
    const T = load();
    T.setNow(START + 30000);
    const stream = await openSDK(T);
    replay(stream, upTo(15));
    T.flushFrames();
    const sub = () => rowFor(T, SURVEY_ITEM);
    eq('running, before any progress: its prompt', text(sub().querySelector('.agent-subagent-detail')),
      'List the open PRs and what each changes.');
    live(stream, at(16));
    T.flushFrames();
    eq('its task\'s latest progress', text(sub().querySelector('.agent-subagent-detail')), 'Listing open PRs');
    for (const n of [17, 18]) live(stream, at(n));
    T.flushFrames();
    eq('settled: its result', text(sub().querySelector('.agent-subagent-detail')), 'Async agent launched successfully.');

    const task = (id, status) => ({ item_id: id, turn_id: 'g', kind: 'tool_call', tool_name: 'Task', tool_kind: 'task',
      status, input: { description: id } });
    const rows = T.agentBuildTimeline({ entries: [task('a', 'running'), task('b', 'running'), task('c', 'completed'),
      task('d', 'failed')], turns: new Map() });
    eq('"2 working · 1 failed · 1 done"', rows[0].summary, '2 working · 1 failed · 1 done');
    const waiting = T.agentBuildTimeline({ entries: [task('a', 'waiting'), task('b', 'pending'), task('c', 'interrupted')],
      turns: new Map() });
    eq('waiting apart; queued counts as working; stopped', waiting[0].summary, '1 waiting · 1 working · 1 stopped');
  }

  // -------------------------------------------------------------------------
  console.log('\nA turn the agent began because background work ended is labelled:');
  {
    const T = load();
    T.setNow(START + 100000);
    const stream = await openSDK(T);
    replay(stream, SCENARIO.map(withSeq));
    T.flushFrames();
    const wakes = [...log(T).querySelectorAll('.agent-wake-text')].map(text);
    eq('the subagent\'s and the command\'s wakes', wakes,
      ['Woke when Survey the open PRs finished', 'Woke when make finished']);
    check('its mark is hidden from a reader', [...log(T).querySelectorAll('.agent-wake-mark')]
      .every((m) => m.getAttribute('aria-hidden') === 'true'));
    eq('a program reads as code', text(log(T).querySelectorAll('.agent-wake')[1].querySelector('code')), 'make');
    const order = [...log(T).children].map((n) => n.className.split(' ')[0]);
    const firstWake = order.indexOf('agent-wake');
    eq('a wake opens its turn: its label, then its fold', order.slice(firstWake, firstWake + 2), ['agent-wake', 'agent-fold']);
    check('a turn from a message has none', !text(log(T)).includes('Woke when Run make'));
    check('the wake label never holds the command line', noCommandLine([...log(T).querySelectorAll('.agent-wake')].map(text).join()));

    // A wake whose turn has nothing yet: labelled above its Thinking row.
    const T2 = load();
    const s2 = await openSDK(T2);
    replay(s2, upTo(29));
    live(s2, at(30));
    T2.flushFrames();
    const kids = [...log(T2).children].map((n) => n.className.split(' ')[0]);
    eq('the live wake\'s label sits before Thinking', kids.slice(-2), ['agent-wake', 'agent-row']);
    eq('and names its task', text([...log(T2).querySelectorAll('.agent-wake-text')].pop()), 'Woke when make finished');
    // Unknown task, a Monitor event, and a cause the harness named other.
    const wakeOf = (cause, tasks) => T2.agentBuildTimeline({ entries: [{ item_id: 'm', turn_id: 'w', kind: 'assistant_message',
      status: 'completed', text: 'hi' }], turns: new Map([['w', { status: 'completed', cause }]]), tasks: new Map(tasks || []) })
      .filter((r) => r.type === 'wake').map((r) => r.parts);
    eq('a task the view never saw', wakeOf({ kind: 'task_notification', task_id: 'gone' }), [['Woke when background work finished']]);
    eq('a Monitor\'s event', wakeOf({ kind: 'task_notification', task_id: 'mo' },
      [['mo', { task_id: 'mo', kind: 'monitor', status: 'running', description: 'Watch the log' }]]),
    [['Woke on an event from ', 'Watch the log']]);
    eq('a stopped subagent with no launch loaded', wakeOf({ kind: 'task_notification', task_id: 'sa' },
      [['sa', { task_id: 'sa', kind: 'subagent', status: 'stopped', description: 'Survey' }]]),
    [['Woke when ', 'Survey', ' stopped']]);
    eq('another cause has no label', wakeOf({ kind: 'other' }), []);
    eq('nor a turn without one', wakeOf(null), []);
  }

  // -------------------------------------------------------------------------
  console.log('\nA snapshot\'s tasks stand in for the events before it:');
  {
    const T = load();
    T.setNow(START + 45000);
    const stream = await openSDK(T);
    // The view opened after the first turn: crowd answers with a snapshot.
    const events = upTo(16);
    const items = [];
    const latest = new Map();
    events.forEach((e) => { if (e.type === 'item.upserted') latest.set(e.payload.item_id, e); });
    let ordinal = 0;
    for (const [, e] of latest) items.push({ item: e.payload, ordinal: ++ordinal, updated_session_seq: e.session_seq });
    const tasks = new Map();
    events.forEach((e) => { if (e.type === 'task.updated') tasks.set(e.payload.task_id, e.payload); });
    snapshot(stream, {
      items, snapshot_session_seq: 16, task_list: null, open_requests: [],
      turns: [{ turn_id: 'turn:claude:0a1b2c3d-1695-4a6b-8c7d-000000000001', status: 'completed',
        user_item_id: 'item:claude:0a1b2c3d-1695-4a6b-8c7d-000000000001',
        started_at: '2026-12-08T19:20:00.000Z', ended_at: '2026-12-08T19:20:00.200Z', duration_ms: 4000 }],
      tasks: [...tasks.values()],
    });
    T.setRow(AFTER_TURN);
    T.flushFrames();
    eq('the line has the subagent\'s progress', text(line(T).querySelector('.agent-status-detail')), 'Listing open PRs');
    line(T).querySelector('.agent-background-toggle').click();
    T.flushFrames();
    eq('Details links every task to its card', panel(T).querySelectorAll('.agent-background-open').length, 3);
    eq('the subagent row shows its progress', text(rowFor(T, SURVEY_ITEM).querySelector('.agent-subagent-detail')), 'Listing open PRs');
    eq('the Bash card is a background one', text(rowFor(T, PARITY_ITEM).querySelector('.agent-chip-background')),
      'Running in background 45s');
    // A wake turn read from a snapshot keeps its label.
    const T2 = load();
    const s2 = await openSDK(T2);
    snapshot(s2, {
      items: [{ item: at(31).payload, ordinal: 1 }], snapshot_session_seq: 32, open_requests: [],
      turns: [{ turn_id: 'turn:claude:44444444-0000-4000-8000-000000000041', status: 'completed',
        cause: { kind: 'task_notification', task_id: PARITY }, started_at: at(30).at, ended_at: at(32).at, duration_ms: 4000 }],
      tasks: [at(28).payload],
    });
    T2.flushFrames();
    eq('a snapshot\'s wake turn is labelled by its task', text(log(T2).querySelector('.agent-wake-text')),
      'Woke when Run make parity gates in the background finished');
  }

  // -------------------------------------------------------------------------
  console.log('\nA task whose launch is older than the loaded page:');
  {
    // crowd's snapshot holds the newest 200 items, a subagent's own among
    // them: a long-running task's launch can fall out of it.
    const TURN1 = 'turn:claude:0a1b2c3d-1695-4a6b-8c7d-000000000001';
    const child = { item_id: 'item:claude:toolu_01BgChild1', parent_item_id: SURVEY_ITEM, turn_id: TURN1,
      kind: 'tool_call', tool_name: 'Bash', tool_kind: 'command', status: 'running',
      started_at: '2026-12-08T19:20:20.000Z', input: { command: 'gh pr list', description: 'List open PRs' } };
    const tasks = [at(7).payload, at(9).payload, at(16).payload];
    eq('the subagent has reported progress', at(16).payload.last_tool_name, 'Bash');
    const open = async (items) => {
      const T = load();
      T.setNow(START + 45000);
      const stream = await openSDK(T);
      snapshot(stream, {
        items: items.map((item, i) => ({ item, ordinal: 500 + i, updated_session_seq: 16 })),
        snapshot_session_seq: 16, has_more_before: true, open_requests: [],
        turns: [{ turn_id: TURN1, status: 'completed', started_at: '2026-12-08T19:20:00.000Z',
          ended_at: '2026-12-08T19:20:00.200Z', duration_ms: 4000 }],
        tasks,
      });
      T.setRow(AFTER_TURN);
      return T;
    };

    // Its own items are loaded: its thread can still be opened.
    const T = await open([at(14).payload, child]);
    T.setRow({ background_tasks: running(SURVEY) });
    eq('one subagent: its title isn\'t its progress', parts(line(T).querySelector('.agent-status-main')),
      'Running · Earlier subagent · Listing open PRs · 44s');
    T.setRow({ background_tasks: running(PARITY, MONITOR, SURVEY) });
    eq('several: its progress is the detail', text(line(T).querySelector('.agent-status-detail')), 'Listing open PRs');
    line(T).querySelector('.agent-background-toggle').click();
    T.flushFrames();
    const row = (id) => panel(T).querySelector('[data-task-id="' + id + '"]');
    eq('a command whose call isn\'t loaded has no link', [!!row(PARITY).querySelector('.agent-background-open'),
      text(row(PARITY).querySelector('.agent-background-name'))], [false, 'Run make parity gates in the background']);
    check('nor a Monitor', !row(MONITOR).querySelector('.agent-background-open'));
    eq('the subagent: "Earlier subagent", its progress under it',
      [text(row(SURVEY).querySelector('.agent-background-open')), text(row(SURVEY).querySelector('.agent-background-detail'))],
      ['Earlier subagent', 'Listing open PRs']);
    row(SURVEY).querySelector('.agent-background-open').click();
    await settle();
    T.flushFrames();
    eq('its link opens its thread, through its stand-in', T.agentView.thread, SURVEY_ITEM);
    check('which shows its own call', !!rowFor(T, child.item_id));
    // A click on a task Details can't reach does nothing (no link is drawn).
    T.window.location.hash = '#/sessions/' + SDK.id;
    await T.onHashChange();
    T.agentView.backgroundOpen = true;
    T.agentOpenTaskCard(T.agentView, PARITY);
    eq('an unreachable card: nothing happens, Details stays', [T.agentView.thread, T.agentView.backgroundOpen], [null, true]);

    // Nothing of it loaded: no link at all.
    const T2 = await open([at(14).payload]);
    line(T2).querySelector('.agent-background-toggle').click();
    T2.flushFrames();
    check('a subagent with nothing loaded has no link',
      !panel(T2).querySelector('[data-task-id="' + SURVEY + '"] .agent-background-open'));
    eq('and still its progress', text(panel(T2).querySelector('[data-task-id="' + SURVEY + '"] .agent-background-detail')),
      'Listing open PRs');

    // Before any progress, its description is still its title.
    const T3 = load();
    const s3 = await openSDK(T3);
    snapshot(s3, { items: [{ item: at(14).payload, ordinal: 500 }], snapshot_session_seq: 11, open_requests: [],
      turns: [], tasks: [at(11).payload] });
    T3.setRow({ agent_state: 'idle', background_tasks: running(SURVEY) });
    eq('no progress yet: its description', text(line(T3).querySelector('.agent-status-doing')), 'Running · Survey the open PRs');
    check('and no detail', !line(T3).querySelector('.agent-status-detail'));

    // A wake for it, its launch out of the page.
    const T4 = load();
    const s4 = await openSDK(T4);
    snapshot(s4, {
      items: [{ item: at(24).payload, ordinal: 600 }], snapshot_session_seq: 26, open_requests: [],
      turns: [{ turn_id: at(19).payload.turn_id, status: 'completed', cause: { kind: 'task_notification', task_id: SURVEY },
        started_at: at(19).at, ended_at: at(26).at, duration_ms: 4000 }],
      tasks: [at(17).payload],
    });
    T4.flushFrames();
    eq('its wake doesn\'t name its progress', text(log(T4).querySelector('.agent-wake-text')),
      'Woke when an earlier subagent finished');
  }

  // -------------------------------------------------------------------------
  console.log('\nThe sidebar row\'s running-work badge:');
  {
    const T = load();
    const row = (patch) => T.sessionRow(Object.assign({}, SDK, { activity: 'working', running_subagents: 1,
      working_since: '2026-12-08T19:20:00.000Z', doing_now: 'Running 1 subagent and 1 background command' }, patch));
    const idle = row({ agent_state: 'idle', background_tasks: running(PARITY, SURVEY) });
    const badge = idle.querySelector('.background-badge');
    eq('"2 running" with no turn open', text(badge), '2 running');
    eq('spelled out for a reader', badge.getAttribute('aria-label'), '2 running in the background: 1 subagent and 1 command');
    eq('and on hover', badge.title, 'Running in the background: 1 subagent and 1 command');
    check('it counts the subagent: no bot badge beside it', !idle.querySelector('.subagent-badge'));
    check('no command line on the row', noCommandLine(idle.textContent) && noCommandLine(badge.title));
    const turn = row({ agent_state: 'working', background_tasks: running(PARITY, SURVEY) });
    check('during a turn: no badge', !turn.querySelector('.background-badge'));
    check('the bot badge counts subagents then', !!turn.querySelector('.subagent-badge'));
    check('a pending request: no badge',
      !row({ agent_state: 'waiting_permission', pending_request: { kind: 'command' }, background_tasks: running(PARITY) })
        .querySelector('.background-badge'));
    check('nothing running: no badge', !row({ agent_state: 'idle', background_tasks: [] }).querySelector('.background-badge'));
    check('an exited agent: no badge', !row({ agent_state: 'exited', background_tasks: running(PARITY) }).querySelector('.background-badge'));
    const monitor = row({ agent_state: 'idle', activity: 'done', working_since: null, running_subagents: 0,
      background_tasks: running(MONITOR) });
    eq('a Monitor alone, the session done: "1 running"', text(monitor.querySelector('.background-badge')), '1 running');
    const nested = row({ agent_state: 'idle', background_tasks: [SUMMARY[SURVEY],
      { task_id: 'child', kind: 'shell', description: 'grep', started_at: SUMMARY[SURVEY].started_at, parent_task_id: SURVEY }] });
    eq('a subagent\'s own command isn\'t counted apart', text(nested.querySelector('.background-badge')), '1 running');
    const terminal = T.sessionRow(Object.assign({}, SDK, { agent_runtime: 'terminal', agent_state: 'idle', background_tasks: running(PARITY) }));
    check('a terminal session never has one', !terminal.querySelector('.background-badge'));
  }

  // -------------------------------------------------------------------------
  console.log('\nAt phone width the line\'s buttons are finger-sized:');
  {
    const T = load({ coarse: true });
    const stream = await openSDK(T);
    replay(stream, upTo(15));
    T.setRow(AFTER_TURN);
    T.flushFrames();
    // jsdom evaluates no media queries: read the rule that applies there.
    check('a coarse-pointer rule sizes them to 44px', /@media \(max-width: 720px\), \(pointer: coarse\) \{[^]*?\.agent-status-btn \{ min-height: 44px; min-width: 44px;/.test(CSS));
    check('the line keeps its buttons from shrinking', /\.agent-status-btn \{\s*flex-shrink: 0;/.test(CSS));
  }

  // -------------------------------------------------------------------------
  console.log('\nLeaving the session clears the line and Details:');
  {
    const T = load({ sessions: [Object.assign({}, SDK), { id: 'sess-term', name: 'term-one', status: 'active',
      kind: 'work', agent_kind: 'claude-code', agent_runtime: 'terminal', worktree_path: '/wt/c' }] });
    const stream = await openSDK(T);
    replay(stream, upTo(15));
    T.setRow(AFTER_TURN);
    line(T).querySelector('.agent-background-toggle').click();
    T.flushFrames();
    check('Details is open', !panel(T).hidden);
    await T.selectSession('sess-term');
    await settle();
    check('both are cleared', panel(T).hidden && text(line(T)) === '');
  }

  console.log(failed ? '\n' + failed + ' failed' : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
