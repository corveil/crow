const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#2042: the SDK view draws a Grok Build session from the contract's own
// fields, by kind. Runs the real client scripts under jsdom with a fake
// `subscribeAgentEvents` and a stubbed rpc, and replays the Grok runner's
// goldens (Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/
// grok-*.json, from recordings of Grok Build 1.0.122 and 2.0.31):
//   - commands and new files, with their approval cards;
//   - a rejected command, a subagent, a question;
//   - a plan to approve, which the request itself carries;
//   - the controls: Steer shows, and there is no Tasks panel.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  agentTypedToolKind: (i, h) => agentTypedToolKind(i, h),
  agentFileDiff: (i, h) => agentFileDiff(i, h),
  agentHarnessForSession: (id) => agentHarnessForSession(id),
  agentHarnessReportsNoCost: (id) => agentHarnessReportsNoCost(id),
  agentToolRow(item) { return agentToolRenderers.file_change.body(item, { harness: 'grok', key: 'k' }); },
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

// The goldens ran in this folder.
const ROOT = '/scratch/w/repo';
const row = (id) => ({ id, name: 'grok-one', status: 'active', kind: 'work',
  agent_kind: 'grok', agent_runtime: 'sdk', worktree_path: ROOT, runtime_switchable: false,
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
const cardOf = (T, req) => T.$('#agent-log .agent-approval[data-request="' + req.request_id + '"]');

(async () => {
  for (const v of ['1x', '2x']) {
    console.log('A turn on ' + v + ' (grok-' + v + '-turn.json):');
    const events = golden('grok-' + v + '-turn');
    const T = await open(later(events));
    eq('the view knows the harness', T.agentView.harness, 'grok');
    const cmd = calls(events, 'run_terminal_command').find((c) => c.status === 'completed');
    check('a command draws the typed command row', T.row(cmd).dataset.tool === 'command');
    eq('and reads as its command', summary(T.row(cmd)), 'touch made.txt && ls');
    const [write] = calls(events, 'write');
    check('a write shows its file and its diff', / new\.txt \+1/.test(summary(T.row(write)))
      && T.row(write).querySelectorAll('.agent-diff-line.add').length === 1);
    eq('it is a file change', T.agentTypedToolKind(write, 'grok'), 'file_change');

    const reqs = requestsOf(events);
    const A = await open(upToRequest(events, 0));
    const card = cardOf(A, reqs[0]);
    eq('a file change approval', text(card.querySelector('.agent-request-title')), 'File change approval');
    eq('names the file', reqFields(card)[0], ['File', ROOT + '/new.txt']);
    const Q = await open(upToRequest(events, 1));
    check('a question opens its panel', /Which color\?/.test(text(Q.doc.getElementById('detail'))));

    const sub = golden('grok-' + v + '-subagent');
    const S = await open(later(sub));
    const [task] = calls(sub, 'spawn_subagent');
    const r = S.row(task);
    check('`spawn_subagent` is a subagent row', !!r && (r.classList.contains('agent-subagent')
      || !!r.querySelector('.agent-subagent') || !!r.closest('.agent-subagent')));
    check('its own calls stay out of the main log', !S.row(calls(sub, 'run_terminal_command')[0]));
  }

  console.log('\nA rejected command (grok-2x-rejection.json):');
  {
    const events = golden('grok-2x-rejection');
    const T = await open(later(events));
    check('says so', /Declined|Cancelled/.test(text(T.row(calls(events, 'run_terminal_command')[0]))));
    const card = cardOf(await open(upToRequest(events, 0)), requestsOf(events)[0]);
    eq('its approval leads with the command', text(card.querySelector('.agent-request-code')), 'python3 -c "print(2)"');
  }

  console.log('\nA plan to approve:');
  {
    const turn = golden('grok-2x-turn');
    const start = turn.filter((e) => e.type === 'session.started');
    const plan = '# Plan\n\n1. Read the code\n2. Fix it';
    const ask = (reason, feedback) => ({ ...start[0], event_id: 'plan', seq: 999, type: 'request.opened', payload: {
      request_id: 'request:grok:p', turn_id: 'turn:grok:p', kind: 'permission', status: 'pending', tool_name: 'exit_plan_mode',
      response_capability: { type: 'live', supports_feedback: feedback }, offered_decisions: ['accept', 'decline', 'cancel'],
      reason, created_at: '2026-12-29T10:00:00.000Z' } });
    const T = await open([...start, ask(plan, true)]);
    const card = T.$('#agent-log .agent-plan') || T.$('#agent-request-bar .agent-plan');
    eq('titled Plan approval', text(card.querySelector('.agent-request-title')), 'Plan approval');
    const body = card.querySelector('.agent-request-plan');
    check('the plan is in its own box, once', !!body && body.textContent.includes('Fix it')
      && card.textContent.split('Read the code').length === 2);
    eq('Keep planning and Approve, nothing else', [...card.querySelectorAll('.agent-request-actions button')].map((b) => b.textContent),
      ['Keep planning', 'Approve']);
    const input = T.doc.getElementById('agent-input');
    input.value = 'add tests first';
    input.dispatchEvent(new T.doc.defaultView.Event('input', { bubbles: true }));
    await T.sendAgentMessage();
    const sent = T.sent.find((c) => c.method === 'approve');
    eq('feedback keeps planning with it', sent && [sent.params.decision, sent.params.feedback], ['decline', 'add tests first']);
    const pill = T.sdkStatusPill({ ...row('s'), attention: 'permission_prompt', activity: 'waiting',
      pending_request: { id: 'p', kind: 'permission', tool_name: 'exit_plan_mode' } });
    eq('the sidebar reads Plan ready', pill && pill.label, 'Plan ready');
  }

  console.log('\nControls:');
  {
    const events = golden('grok-2x-turn');
    const running = events.slice(0, events.findIndex((e) => e.type === 'request.resolved') + 1);
    const T = await open(running);
    const input = T.doc.getElementById('agent-input');
    input.value = 'also check the docs';
    input.dispatchEvent(new T.doc.defaultView.Event('input', { bubbles: true }));
    eq('it can steer: Send says so mid-turn', T.doc.getElementById('agent-send').getAttribute('aria-label'), 'Steer message');
    check('no Tasks panel', !T.$('#agent-tasks') || T.$('#agent-tasks').hidden);
    const id = 'a0000000-0000-4000-8000-000000000001';
    eq('a session not open is placed by its agent', load(id).agentHarnessForSession(id), 'grok');
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
