const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// #1621: SDK-runtime sessions report `activity` and `attention` from their
// runtime events, on the same `list-sessions` fields terminal sessions use, so
// notifications and Follow need no SDK branch. This feeds the browser's
// snapshot diff SDK-shaped rows and checks the same events fire. It also
// checks what calls `mark-session-visited`: opening a session of either kind
// (crow#1987: its idle week restarts), a refresh that finds the open one with
// an unseen completion, and an hour of staying open.
const epilogue = `
;globalThis.__t = {
  setSessions(v){ sessions = v; },
  getSessions(){ return sessions; },
  armSounds(){ _soundArmed = true; },
  resetSnapshots(){ _prevSessionSnap = null; },
  detectSessionSounds(){ return detectSessionSounds(); },
  selectSession(id){ return selectSession(id); },
  refreshSessions(){ return refreshSessions(); },
  setSelectedId(v){ selectedId = v; },
  setSelectedBoard(v){ selectedBoard = v; },
  stub(){
    globalThis.__events = [];
    globalThis.__rpcs = [];
    globalThis.__listRows = [];
    emitEvent = (event, key) => { globalThis.__events.push([event, key]); };
    rpc = (method, params) => {
      globalThis.__rpcs.push([method, params || {}]);
      if (method === 'list-sessions') return Promise.resolve({ sessions: globalThis.__listRows });
      return Promise.resolve({});
    };
    // selectSession's DOM and socket work is not what this file tests.
    navigate = () => {};
    touchSessionMRU = () => {};
    showSelectedSessionStrips = () => {};
    renderSidebar = () => {};
    renderHeader = () => {};
    ensureTerminal = () => {};
    fitTerminal = () => {};
    refreshArtifacts = () => {};
    refreshTerminals = async () => {};
    refreshLive = async () => {};
    persistSidebarCache = () => {};
  },
};
`;
const appjs = loadClientSource() + epilogue;

const dom = new JSDOM(
  `<!doctype html><html><body><div id="app"></div><div id="board"></div></body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.requestAnimationFrame = () => 0;
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(appjs, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
T.stub();

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };
const flush = () => new Promise((resolve) => setImmediate(resolve));

const SDK = '11111111-1621-4000-8000-000000000001';
const TERM = '22222222-1621-4000-8000-000000000002';
const sdkRow = (over) => Object.assign({
  id: SDK, name: 'sdk work', status: 'active', kind: 'work', agent_kind: 'claude-code',
  agent_runtime: 'sdk', activity: 'working', agent_state: 'working',
  doing_now: 'Running swift', pending_request: null, running_subagents: 0,
  last_error_class: null, working_since: '2026-12-08T20:00:00.000Z',
  latest_run_completed_at: null, unseen_completion: false,
}, over || {});
const termRow = (over) => Object.assign({
  id: TERM, name: 'terminal work', status: 'active', kind: 'work', agent_kind: 'claude-code',
  agent_runtime: 'terminal', activity: 'working', agent_state: 'working',
}, over || {});

(async () => {
  console.log('notifications from SDK-shaped snapshots');
  T.resetSnapshots();
  T.armSounds();
  T.setSessions([sdkRow()]);
  T.detectSessionSounds(); // baseline
  check('a baseline fires nothing', ctx.__events.length === 0);

  T.setSessions([sdkRow({
    activity: 'waiting', attention: 'permission_prompt', attention_since: '2026-12-08T20:00:05.000Z',
    agent_state: 'waiting_permission', doing_now: 'Waiting for approval: Bash',
    pending_request: { id: 'req:1', kind: 'command', tool_name: 'Bash', since: '2026-12-08T20:00:05.000Z',
      response_capability: 'live' },
  })]);
  T.detectSessionSounds();
  check('attention appearing fires agentWaiting',
    ctx.__events.length === 1 && ctx.__events[0][0] === 'agentWaiting' && ctx.__events[0][1] === SDK);

  T.setSessions([sdkRow({ activity: 'working' })]);
  T.detectSessionSounds();
  check('the approval answered fires nothing', ctx.__events.length === 1);

  T.setSessions([sdkRow({
    activity: 'done', agent_state: 'idle', doing_now: null, working_since: null,
    latest_run_completed_at: '2026-12-08T20:01:00.000Z', unseen_completion: true,
  })]);
  T.detectSessionSounds();
  check('activity becoming done fires taskComplete',
    ctx.__events.length === 2 && ctx.__events[1][0] === 'taskComplete' && ctx.__events[1][1] === SDK);

  T.detectSessionSounds();
  check('an unchanged snapshot fires nothing more', ctx.__events.length === 2);

  console.log('selectSession marks every session visited');
  T.setSessions([sdkRow(), termRow()]);
  ctx.__rpcs.length = 0;
  await T.selectSession(SDK);
  await flush();
  const marks = () => ctx.__rpcs.filter(([m]) => m === 'mark-session-visited');
  check('opening an SDK session calls mark-session-visited',
    marks().length === 1 && marks()[0][1].session_id === SDK);

  ctx.__rpcs.length = 0;
  await T.selectSession(TERM);
  await flush();
  check('opening a terminal session does too: its idle week restarts (crow#1987)',
    marks().length === 1 && marks()[0][1].session_id === TERM);

  console.log('a refresh that finds the open SDK session unseen marks it');
  T.setSelectedBoard(null);
  T.setSelectedId(SDK);
  ctx.__listRows = [sdkRow({ activity: 'done', unseen_completion: true }), termRow()];
  ctx.__rpcs.length = 0;
  await T.refreshSessions();
  await flush();
  check('the open, unseen SDK session is marked', marks().length === 1 && marks()[0][1].session_id === SDK);

  ctx.__listRows = [sdkRow({ activity: 'done', unseen_completion: false }), termRow()];
  ctx.__rpcs.length = 0;
  await T.refreshSessions();
  await flush();
  check('a seen one is not marked again', marks().length === 0);

  ctx.__listRows = [sdkRow({ activity: 'done', unseen_completion: true }), termRow({ unseen_completion: true })];
  T.setSelectedId(TERM);
  ctx.__rpcs.length = 0;
  await T.refreshSessions();
  await flush();
  check('an SDK session that is not open is not marked', !marks().some(([, p]) => p.session_id === SDK));

  console.log('a terminal session left open is visited again every hour');
  ctx.__listRows = [sdkRow(), termRow()];
  const refreshAt = async (ms) => {
    ctx.__rpcs.length = 0;
    vm.runInContext(`Date.now = () => ${ms}`, ctx);
    await T.refreshSessions();
    await flush();
    return marks().length;
  };
  const t0 = Date.now();
  check('not on every refresh', await refreshAt(t0 + 60 * 1000) === 0);
  check('after an hour', await refreshAt(t0 + 3700 * 1000) === 1);
  check('…and then not until the next', await refreshAt(t0 + 3800 * 1000) === 0);

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
