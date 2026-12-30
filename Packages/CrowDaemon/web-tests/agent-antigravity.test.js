const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#2044: the SDK view draws an Antigravity session from the contract's own
// fields, by kind. Runs the real client scripts under jsdom with a fake
// `subscribeAgentEvents` and a stubbed rpc, and replays the Antigravity
// runner's goldens (Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/
// antigravity-*.json, from recordings of `agy` 1.6.5):
//   - commands and file changes, with their approval cards;
//   - a question, a steer, a rejected command and what declining does;
//   - a turn Antigravity started by itself, which ends with a notice;
//   - a subagent, and a turn that failed;
//   - the controls: Steer shows, and there is no Tasks panel.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  agentTypedToolKind: (i, h) => agentTypedToolKind(i, h),
  agentFileDiff: (i, h) => agentFileDiff(i, h),
  agentHarnessForSession: (id) => agentHarnessForSession(id),
  agentHarnessReportsNoCost: (id) => agentHarnessReportsNoCost(id),
  agentToolRow(item) { return agentToolRenderers.file_change.body(item, { harness: 'antigravity', key: 'k' }); },
  get agentView() { return agentView; },
  set sessions(v) { sessions = v; },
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
  sdkStatusPill: (s) => sdkStatusPill(s),
  sendAgentMessage: () => sendAgentMessage(),
  setRpc(fn) { rpc = fn; },
  setSubscribe(fn) { subscribeAgentEvents = fn; },
};
`;

const FIXTURES = path.join(__dirname, '../../CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime');
const golden = (name) => JSON.parse(fs.readFileSync(path.join(FIXTURES, name + '.json'), 'utf8'));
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

// The turn golden ran in this folder.
const ROOT = '/scratch/work/turn';
const row = (id) => ({ id, name: 'agy-one', status: 'active', kind: 'work',
  agent_kind: 'antigravity', agent_runtime: 'sdk', worktree_path: ROOT, runtime_switchable: false,
  agent_runner: { state: 'running', connected: true, runner_id: 'r1', turn_state: 'idle', pending_requests: [],
    stop: null, context: null, model: null },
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
async function settle() { for (let i = 0; i < 15; i++) await new Promise((r) => setImmediate(r)); }

function load(sessionId) {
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
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.HTMLElement.prototype.scrollIntoView = function () {};
  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.doc = window.document;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  T.setSubscribe((id, handlers) => {
    T.stream = { sessionId: id, handlers, items: new Map(), awaiting: true, closed: false,
      unsubscribe() { T.stream.closed = true; } };
    return T.stream;
  });
  const sessions = [row(sessionId)];
  T.sent = [];
  T.setRpc(async (method, params) => {
    T.sent.push({ method, params: params || {} });
    if (method === 'list-sessions') return { sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'get-config') return { config: '{}' };
    return {};
  });
  T.sessions = sessions;
  T.sessionsLoaded = true;
  T.$ = (sel) => T.doc.querySelector(sel);
  T.row = (item) => T.$('#agent-log [data-item-id="' + item.item_id + '"]');
  return T;
}

// Opens a session on `events` (a golden, or part of one).
async function open(events) {
  const T = load(events[0].session_id);
  await T.selectSession(events[0].session_id);
  await settle();
  const { stream } = T;
  for (const e of events) {
    if (e.type === 'item.upserted') stream.items.set(e.payload.item_id, e.payload);
    stream.handlers.onEvent(e, stream);
  }
  stream.awaiting = false;
  stream.handlers.onSync(stream);
  T.flushFrames();
  await settle();
  return T;
}

// A golden as a view opened later reads it. One that watched a request settle
// keeps its card in place of the call's row (agent-requests.js).
const later = (events) => events.filter((e) => !e.type.startsWith('request.'));

const text = (node) => (node ? node.textContent.replace(/\s+/g, ' ').trim() : null);
const summary = (node) => text(node && node.querySelector('.agent-row-summary'));
// The last upsert of each tool call in a golden, by tool name.
const calls = (events, name) => {
  const byId = new Map();
  for (const e of events) {
    if (e.type === 'item.upserted' && e.payload.kind === 'tool_call' && (!name || e.payload.tool_name === name)) {
      byId.set(e.payload.item_id, e.payload);
    }
  }
  return [...byId.values()];
};
const fields = (node) => [...node.querySelectorAll('.agent-tool-field')]
  .map((f) => [text(f.querySelector('.agent-tool-field-name')), text(f.querySelector('.agent-tool-field-value, .agent-link, .agent-link-text'))]);
const reqFields = (node) => [...node.querySelectorAll('.agent-request-field')]
  .map((f) => [text(f.querySelector('.agent-request-label')), text(f.querySelector('.agent-request-value'))]);
const requestsOf = (events) => events.filter((e) => e.type === 'request.opened').map((e) => e.payload);
// A golden up to and with its `n`th request.opened: that request still open.
const upToRequest = (events, n) => {
  let seen = -1;
  return events.slice(0, events.findIndex((e) => e.type === 'request.opened' && ++seen === n) + 1);
};
const notices = (T) => [...T.doc.querySelectorAll('#agent-log .agent-notice')].map(text);
const cardOf = (T, req) => T.$('#agent-log .agent-approval[data-request="' + req.request_id + '"]');

(async () => {
  console.log('A turn (antigravity-turn.json):');
  {
    const events = golden('antigravity-turn');
    const T = await open(later(events));
    eq('the view knows the harness', T.agentView.harness, 'antigravity');
    const cmd = calls(events, 'run_command')[0];
    check('a command draws the typed command row', T.row(cmd).dataset.tool === 'command');
    eq('and reads as its command', summary(T.row(cmd)), 'python3 -c "print(41+1)"');
    const [write] = calls(events, 'write_file');
    check('a write shows its file and its diff', / new\.txt \+2/.test(summary(T.row(write)))
      && T.row(write).querySelectorAll('.agent-diff-line.add').length === 2);
    eq('it is a file change', T.agentTypedToolKind(write, 'antigravity'), 'file_change');
    const [edit] = calls(events, 'edit_file');
    check('an edit shows both sides', / a\.txt \+1/.test(summary(T.row(edit)))
      && T.row(edit).querySelectorAll('.agent-diff-line.del').length === 1);
    check('a call cancelled while it asked says so', /Declined|Cancelled/.test(text(T.row(calls(events, 'run_command').pop()))));

    const reqs = requestsOf(events);
    const cmdCard = cardOf(await open(upToRequest(events, 0)), reqs[0]);
    eq('a command approval leads with the command', text(cmdCard.querySelector('.agent-request-code')), 'python3 -c "print(41+1)"');
    check('and says what declining does', /Declining ends Antigravity's turn/.test(text(cmdCard)));
    const fileCard = cardOf(await open(upToRequest(events, 1)), reqs[1]);
    eq('a file change approval', text(fileCard.querySelector('.agent-request-title')), 'File change approval');
    eq('names the file', reqFields(fileCard)[0], ['File', ROOT + '/new.txt']);
    const Q = await open(upToRequest(events, 3));
    check('a question opens its panel', /Which colour\?/.test(text(Q.doc.getElementById('detail'))));
  }

  console.log('\nA rejected command (antigravity-rejection.json):');
  {
    const events = golden('antigravity-rejection');
    const T = await open(later(events));
    check('says so', /Declined|Cancelled/.test(text(T.row(calls(events, 'run_command')[0]))));
    check('and that the turn is over', notices(T).some((n) => /ends its turn when you decline/.test(n)));
  }

  console.log('\nA turn it started by itself (antigravity-self-started.json):');
  {
    const events = golden('antigravity-self-started');
    const T = await open(later(events));
    const log = text(T.$('#agent-log'));
    check('its text shows', /WOKEN: the daemon ended\./.test(log) && /Self turn over\./.test(log));
    check('its end is a guess, and says so', notices(T).some((n) => /doesn't say when such a turn ends/.test(n)));
    check('a command left running is named', notices(T).some((n) => /left this running: sleep 4; echo daemon-end/.test(n)));
    const tasks = events.filter((e) => e.type === 'task.updated').map((e) => e.payload);
    const [daemon] = tasks.filter((t) => t.kind === 'shell' && t.status === 'running');
    const [schedule] = tasks.filter((t) => t.kind === 'monitor' && t.status === 'running');
    check('a daemon and a schedule are background work', !!daemon && !!schedule);
    const chip = (view, task) => text(view.row(task));
    const upTo = (task) => later(events.slice(0, events.findIndex((e) => e.type === 'task.updated' && e.payload.task_id === task.task_id) + 1));
    check('a daemon that still runs reads so', /Running in background/.test(chip(await open(upTo(daemon)), daemon)));
    check('and as ended once it has', !/Running in background/.test(chip(T, daemon)) && /Completed/.test(chip(T, daemon)));
    const at = events.findIndex((e) => e.type === 'turn.started' && /self1$/.test(e.payload.turn_id));
    const during = await open(later(events.slice(0, at + 2)));
    check('while it runs the session can be stopped', !during.doc.getElementById('agent-stop')
      || !during.doc.getElementById('agent-stop').hidden);
  }

  console.log('\nA subagent (antigravity-subagent.json):');
  {
    const events = golden('antigravity-subagent');
    const T = await open(later(events));
    const parent = calls(events).find((c) => c.tool_kind === 'task');
    const r = parent && T.row(parent);
    check('is a subagent row', !!r && (r.classList.contains('agent-subagent')
      || !!r.querySelector('.agent-subagent') || !!r.closest('.agent-subagent')));
    const own = calls(events).filter((c) => c.parent_item_id);
    check('its own calls stay out of the main log', own.length > 0 && own.every((c) => !T.row(c)));
  }

  console.log('\nA failed turn (antigravity-failed-turn.json):');
  {
    const events = golden('antigravity-failed-turn');
    const T = await open(later(events));
    const failure = events.find((e) => e.type === 'turn.completed' && e.payload.status === 'failed').payload.failure;
    check('shows Antigravity\'s own words', !!failure && text(T.$('#agent-log')).includes(failure.message.split('\n')[0].slice(0, 40)));
  }

  console.log('\nControls:');
  {
    const events = golden('antigravity-turn');
    const running = events.slice(0, events.findIndex((e) => e.type === 'request.resolved') + 1);
    const T = await open(running);
    const input = T.doc.getElementById('agent-input');
    input.value = 'also check the docs';
    input.dispatchEvent(new T.doc.defaultView.Event('input', { bubbles: true }));
    eq('it can steer: Send says so mid-turn', T.doc.getElementById('agent-send').getAttribute('aria-label'), 'Steer message');
    check('no Tasks panel', !T.$('#agent-tasks') || T.$('#agent-tasks').hidden);
    const id = 'a0000000-0000-4000-8000-000000000001';
    eq('a session not open is placed by its agent', load(id).agentHarnessForSession(id), 'antigravity');
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
