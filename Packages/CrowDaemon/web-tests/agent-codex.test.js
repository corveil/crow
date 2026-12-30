const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1873: the SDK view draws a Codex session from its tool kinds, its
// request kinds and its capabilities. Runs the real client scripts under
// jsdom with a fake `subscribeAgentEvents` and a stubbed rpc, and replays the
// Codex runner's goldens (crow#1870,
// Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/codex-*.json):
//   - codex-command: `shell` rows by kind, with the command, its working
//     directory, its exit code and its output; a failed one reads Failed with
//     exit code 1; a running one streams its output;
//   - codex-multi-file-edit: one `apply_patch` row per file, Deleted, Edited
//     and Created with their counts and diffs, and the group's total;
//   - codex-web-search, codex-mcp-call: the search, an opened page and a
//     search in one; "server · tool" for MCP and dynamic tools;
//   - codex-mcp-task, codex-mcp-task-interrupt (crow#1931): what a running
//     MCP task says it is doing, on its row and its group's header, gone when
//     the call or its turn ends, and never drawn as output;
//   - codex-subagent, codex-plan-update: the subagent row, `wait` on the
//     generic row, the task list;
//   - approval cards from crow#1871's request goldens (codex-command-
//     approval, -file-change-approval, -elicitation, -question,
//     -interrupt-approval): a command with its directory and why, a
//     subcommand's or stdin approval leading with the command the request
//     names, a file change with its diff, an MCP server request with its
//     server and its form, filled in and sent with Approve (one that needs
//     answers too, its default picked to start, Clear, the cursor kept
//     across a redraw), Codex's question panel and its row in the log, a
//     cancelled request; a request that names no call (Codex's permission
//     request, a form with no call running, a reload) with its card in the
//     log where it was opened, and none for a settled request whose call a
//     later snapshot dropped; a permission about another call as JSON and
//     no plan card (no golden asks those); no decline-with-feedback when the
//     request takes none;
//   - capabilities: Steer hidden (Queue) without active steering, no Send
//     mid-turn with neither, no attach button without images; and every
//     other route the same: a paste anywhere on the page, the attach sink,
//     Send now and Send next, a component's buttons;
//   - the header: Tokens and Context, never "Est. cost", for Codex from its
//     first turn; Claude keeps the chip when its turns carry no cost;
//     Tokens is the session's total (`usage_total`), whatever page is
//     loaded, and no partial sum without one;
//   - a change to several files: the card, the bar and the Inbox list
//     every file one approval covers, and count the ones they don't show
//     (left out of a snapshot, or past 256); an MCP tool's request names
//     its server and lists what it asks;
//   - one item read for two harnesses keeps a diff for each;
//   - the runtime pill follows crowd's `runtime_switchable`.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  sendAgentMessage: (o) => sendAgentMessage(o),
  agentComposerRender: () => agentComposerRender(),
  agentRequestTitle: (r, i, h) => agentRequestTitle(r, i, h),
  agentRequestDetails: (r, i, h, l, o) => agentRequestDetails(r, i, h, l, o),
  inboxApprovalBody: (c, s, r, i, h, items, o) => inboxApprovalBody(c, s, r, i, h, items, o),
  agentTypedToolKind: (i, h) => agentTypedToolKind(i, h),
  agentFileDiff: (i, h) => agentFileDiff(i, h),
  agentComposerAddFiles: (f) => agentComposerAddFiles(f),
  agentSessionUsage: (id) => agentSessionUsage(id),
  renderSessionAnalyticsStrip: (s, root) => renderSessionAnalyticsStrip(s, root),
  runtimeSwitchOffered: (s) => runtimeSwitchOffered(s),
  get agentView() { return agentView; },
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  set live(v) { liveById = v; },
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
const ROOT = '/home/replay-user/work/acme-api';
const codexRow = (id) => ({ id, name: 'codex-one', status: 'active', kind: 'work',
  agent_kind: 'codex', agent_runtime: 'sdk', worktree_path: ROOT, runtime_switchable: false,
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
const tick = () => new Promise((r) => setImmediate(r));
async function settle() { for (let i = 0; i < 15; i++) await tick(); }

function load(sessionId, rowPatch) {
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
  Object.defineProperty(window.navigator, 'platform', { value: 'MacIntel', configurable: true });
  // An attachment's upload: recorded, and stored under its own name.
  const uploads = [];
  window.fetch = async (url, init) => {
    if (String(url).startsWith('/artifacts/')) uploads.push(url);
    return { ok: true, status: 200, json: async () => ({ name: decodeURIComponent(init.headers['X-Filename']) }) };
  };
  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.uploads = uploads;
  T.window = window;
  T.doc = window.document;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  T.streams = [];
  T.setSubscribe((id, handlers) => {
    const stream = { sessionId: id, handlers, items: new Map(), awaiting: true, closed: false,
      unsubscribe() { stream.closed = true; } };
    T.streams.push(stream);
    return stream;
  });
  T.calls = [];
  T.server = {
    sessions: [Object.assign(codexRow(sessionId), rowPatch || {})],
    send: () => ({ sent: true, route: 'sdk' }),
    approve: (p) => ({ session_id: p.session_id, request_id: p.request_id, decision: p.decision }),
  };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') return { sessions: T.server.sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'get-config') return { config: '{}' };
    if (typeof T.server[method] === 'function') return T.server[method](params);
    return {};
  });
  T.sessions = T.server.sessions;
  T.sessionsLoaded = true;
  T.called = (m) => T.calls.filter((c) => c.method === m);
  T.stream = () => T.streams[T.streams.length - 1];
  T.$ = (sel) => T.doc.querySelector(sel);
  T.$$ = (sel) => [...T.doc.querySelectorAll(sel)];
  T.click = (node, init) => node.dispatchEvent(new window.MouseEvent('click',
    Object.assign({ bubbles: true, cancelable: true }, init)));
  T.type = (value) => {
    const input = T.doc.getElementById('agent-input');
    input.value = value;
    input.dispatchEvent(new window.Event('input', { bubbles: true }));
    return input;
  };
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

// Opens a session on `events` (a golden, or part of one).
async function open(events, rowPatch) {
  const T = load(events[0].session_id, rowPatch);
  await T.selectSession(events[0].session_id);
  await settle();
  replay(T.stream(), events);
  T.flushFrames();
  await settle();
  return T;
}

const text = (node) => (node ? node.textContent.replace(/\s+/g, ' ').trim() : null);
const summary = (node) => node && node.querySelector('.agent-row-summary');
const rowOf = (T, item) => T.$('#agent-log [data-item-id="' + item + '"]');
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
const reqField = (node) => node && [text(node.querySelector('.agent-request-label')), text(node.querySelector('.agent-request-value'))];
const fields = (node) => [...node.querySelectorAll('.agent-tool-field')]
  .map((f) => [text(f.querySelector('.agent-tool-field-name')), text(f.querySelector('.agent-tool-field-value, .agent-link, .agent-link-text'))]);
// Sets one capability flag in a golden's session.started.
function withCapabilities(events, patch) {
  return events.map((e) => {
    if (e.type !== 'session.started') return e;
    const caps = JSON.parse(JSON.stringify(e.payload.capabilities));
    for (const [group, flags] of Object.entries(patch)) Object.assign(caps[group], flags);
    return Object.assign({}, e, { payload: Object.assign({}, e.payload, { capabilities: caps }) });
  });
}

// A request's body as the view draws it now (settled or open).
const T2body = (T, req) => T.agentRequestDetails(T.agentView.resolved.get(req.request_id) || T.agentView.requests.get(req.request_id)
  || req, null, 'codex');
// A golden's requests, as each first opened.
const requestsOf = (events) => events.filter((e) => e.type === 'request.opened').map((e) => e.payload);
// A golden up to and with its `n`th request.opened: that request still open.
const upToRequest = (events, n) => {
  let seen = -1;
  const at = events.findIndex((e) => e.type === 'request.opened' && ++seen === n);
  return events.slice(0, at + 1);
};

let seq = 100000;
const ev = (session, type, payload) => ({ v: 1, session_id: session, session_seq: ++seq, at: '2026-12-22T03:47:00.000Z', type, payload });

(async () => {
  // -------------------------------------------------------------------------
  console.log('Commands (codex-command.json):');
  {
    const events = golden('codex-command');
    const T = await open(events);
    eq('the view knows the harness', T.agentView.harness, 'codex');
    const [tests, ls] = calls(events, 'shell');
    const ok = rowOf(T, tests.item_id);
    check('`shell` draws the typed command row', !!ok && ok.dataset.tool === 'command' && ok.tagName === 'DETAILS');
    eq('it reads the command', text(summary(ok)), 'node --test');
    eq('the command in full', text(ok.querySelector('.agent-cmd')), 'node --test');
    eq('its working directory and exit code', fields(ok), [['Directory', ROOT], ['Exit code', '0']]);
    check('and its output', ok.querySelector('.agent-output').textContent.startsWith('TAP version 13\n# Subtest: lowercases'));
    check('not marked as an error', !ok.querySelector('.agent-output.error'));
    const bad = rowOf(T, ls.item_id);
    eq('a nonzero exit reads Failed', text(summary(bad)), 'ls dist/ Failed');
    eq('with exit code 1', fields(bad), [['Directory', ROOT], ['Exit code', '1']]);
    eq('and its output, in the error color', text(bad.querySelector('.agent-output.error')), 'ls: dist/: No such file or directory');

    // A command still running streams its output (Claude's would mean it went
    // to the background).
    const stream = T.stream();
    live(stream, ev(events[0].session_id, 'turn.started', { turn_id: 'turn:codex:t2', status: 'running' }));
    live(stream, ev(events[0].session_id, 'item.upserted', { item_id: 'item:codex:t:exec-live', turn_id: 'turn:codex:t2',
      kind: 'tool_call', status: 'running', started_at: '2026-12-22T03:47:00.000Z', tool_name: 'shell', tool_kind: 'command',
      input: { command: 'npm run build', cwd: ROOT }, output_text: 'building…\n' }));
    T.flushFrames();
    const running = rowOf(T, 'item:codex:t:exec-live');
    check('a running command reads Running, not Running in background',
      /Running/.test(text(running.querySelector('.agent-chip'))) && !/background/.test(text(running)));
    eq('and shows its output so far', text(running.querySelector('.agent-output')), 'building…');
    check('with no exit code yet', !fields(running).some(([n]) => n === 'Exit code'));
  }

  // -------------------------------------------------------------------------
  console.log('\nFile changes (codex-multi-file-edit.json):');
  {
    const events = golden('codex-multi-file-edit');
    const T = await open(events);
    const [gone, routes, slug] = calls(events, 'apply_patch');
    const del = rowOf(T, gone.item_id);
    check('`apply_patch` draws the file-change row', !!del && del.dataset.tool === 'file_change');
    eq('a deletion reads Deleted with what it removed', text(summary(del)), 'Deleted NOTES.old −2');
    eq('its diff removes every line', [...del.querySelectorAll('.agent-diff-line.del .agent-diff-text')].map((n) => n.textContent),
      ['Old notes.', 'Nothing here.']);
    const edit = rowOf(T, routes.item_id);
    eq('an update reads Edited, relative to the worktree', text(summary(edit)), 'Edited src/routes.ts +1 −2');
    eq('with the hunk from the result', text(edit.querySelector('.agent-diff-hunk')), '@@ -1,4 +1,3 @@');
    const add = rowOf(T, slug.item_id);
    eq('a new file reads Created', text(summary(add)), 'Created src/slug.ts +2');
    check('the group adds the counts up', /Edited 3 files \+3 −4/.test(text(T.$('#agent-log .agent-fold'))));

    // A move names both paths.
    const moved = Object.assign({}, routes, { item_id: 'item:codex:t:moved',
      input: { file_path: ROOT + '/src/paths.ts', kind: 'update', moved_from: ROOT + '/src/routes.ts' },
      result: Object.assign({}, routes.result, { file_path: ROOT + '/src/paths.ts' }) });
    live(T.stream(), ev(events[0].session_id, 'item.upserted', moved));
    T.flushFrames();
    eq('a move reads Moved from to', text(summary(rowOf(T, 'item:codex:t:moved'))), 'Moved src/routes.ts to src/paths.ts +1 −2');

    // One item read for two harnesses (the Inbox draws a card for a session
    // the view isn't on): each reads it its own way, whichever came first.
    // Codex's `kind: delete` is a deletion; Claude's reader has no such
    // input, so the same item is an update there.
    const both = Object.assign({}, gone);
    eq('Claude\'s reader reads the deletion as an update', T.agentFileDiff(both, 'claude').change, 'update');
    eq('Codex\'s, on the same item, as a deletion', T.agentFileDiff(both, 'codex').change, 'delete');
    eq('and Claude\'s still reads its own', T.agentFileDiff(both, 'claude').change, 'update');
  }

  // -------------------------------------------------------------------------
  console.log('\nWeb and MCP (codex-web-search.json, codex-mcp-call.json):');
  {
    const events = golden('codex-web-search');
    const T = await open(events);
    const [search] = calls(events, 'web_search');
    const row = rowOf(T, search.item_id);
    check('`web_search` draws the web row', !!row && row.dataset.tool === 'web');
    eq('it reads the query', text(summary(row)), 'Searched the web Node.js LTS release schedule');
    const s = events[0].session_id;
    live(T.stream(), ev(s, 'item.upserted', { item_id: 'item:codex:t:open', turn_id: search.turn_id, kind: 'tool_call',
      status: 'completed', tool_name: 'web_search', tool_kind: 'web', input: { url: 'https://nodejs.org/en/about/previous-releases' } }));
    live(T.stream(), ev(s, 'item.upserted', { item_id: 'item:codex:t:find', turn_id: search.turn_id, kind: 'tool_call',
      status: 'completed', tool_name: 'web_search', tool_kind: 'web', input: { url: 'https://nodejs.org/en/about/previous-releases', pattern: 'Maintenance' } }));
    T.flushFrames();
    eq('an opened page reads its host', text(summary(rowOf(T, 'item:codex:t:open'))), 'Opened nodejs.org');
    eq('a search in a page reads the pattern and host', text(summary(rowOf(T, 'item:codex:t:find'))), 'Searched Maintenance in nodejs.org');
    eq('with its URL and pattern', fields(rowOf(T, 'item:codex:t:find')),
      [['URL', 'https://nodejs.org/en/about/previous-releases'], ['Pattern', 'Maintenance']]);
  }
  {
    const events = golden('codex-mcp-call');
    const T = await open(events);
    const [call] = calls(events, 'mcp__linear__get_issue');
    const row = rowOf(T, call.item_id);
    check('an MCP call draws the MCP row', !!row && row.dataset.tool === 'mcp');
    eq('"server · tool"', text(summary(row)), 'linear · get_issue');
    eq('its arguments as JSON', JSON.parse(row.querySelector('.agent-tool-json').textContent), { id: 'CROW-12' });
    check('and its result', /CROW-12: Sidebar pill stays gray/.test(text(row.querySelector('.agent-output-wrap .agent-output'))));
    const s = events[0].session_id;
    live(T.stream(), ev(s, 'item.upserted', { item_id: 'item:codex:t:dyn', turn_id: call.turn_id, kind: 'tool_call',
      status: 'completed', tool_name: 'ontology__search', tool_kind: 'mcp', input: { q: 'x' } }));
    live(T.stream(), ev(s, 'item.upserted', { item_id: 'item:codex:t:bare', turn_id: call.turn_id, kind: 'tool_call',
      status: 'completed', tool_name: 'lookup', tool_kind: 'mcp', input: {} }));
    live(T.stream(), ev(s, 'item.upserted', { item_id: 'item:codex:t:img', turn_id: call.turn_id, kind: 'tool_call',
      status: 'completed', tool_name: 'view_image', tool_kind: 'file_read', input: { file_path: ROOT + '/docs/diagram.png' } }));
    T.flushFrames();
    eq('a dynamic tool reads its namespace and name', text(summary(rowOf(T, 'item:codex:t:dyn'))), 'ontology · search');
    eq('a bare dynamic tool reads its name', text(summary(rowOf(T, 'item:codex:t:bare'))), 'lookup');
    eq('view_image reads Viewed', text(summary(rowOf(T, 'item:codex:t:img'))), 'Viewed docs/diagram.png');
  }

  // -------------------------------------------------------------------------
  console.log('\nMCP task progress (codex-mcp-task.json, codex-mcp-task-interrupt.json):');
  for (const name of ['codex-mcp-task', 'codex-mcp-task-interrupt']) {
    const events = golden(name);
    const said = events.map((e, i) => [i, e.payload.progress]).filter(([, p]) => p);
    const [at, first] = said[said.length - 1];
    const id = events[at].payload.item_id;
    const T = await open(events.slice(0, at + 1));
    eq(name + ': a running call says what it is doing', text(summary(rowOf(T, id))), 'warehouse · export_rows ' + first);
    // A second call in the turn puts both in a group.
    live(T.stream(), ev(events[0].session_id, 'item.upserted', { item_id: 'item:codex:t:ls', turn_id: events[at].payload.turn_id,
      kind: 'tool_call', status: 'completed', tool_name: 'shell', tool_kind: 'command', input: { command: 'ls' } }));
    T.flushFrames();
    const group = T.$('.agent-group');
    eq('so does its group, beside the call\'s name', [text(group.querySelector('.agent-row-label')), text(group.querySelector('.agent-row-preview'))],
      ['Calling warehouse: export_rows', first]);
    check('it is not output', !text(rowOf(T, id).querySelector('.agent-output')).includes(first));
    for (const e of events.slice(at + 1)) live(T.stream(), e);
    T.flushFrames();
    eq('it goes when the call ends', text(summary(rowOf(T, id))),
      'warehouse · export_rows' + (name.endsWith('interrupt') ? ' Stopped' : ''));
    check('and from the group', !T.$('.agent-group > .agent-row-summary .agent-row-preview'));
  }

  // -------------------------------------------------------------------------
  console.log('\nSubagents and the task list (codex-subagent.json, codex-plan-update.json):');
  {
    const events = golden('codex-subagent');
    const T = await open(events);
    const [spawn] = calls(events, 'spawn_agent');
    const [wait] = calls(events, 'wait');
    check('spawn_agent (kind task) is a subagent row', !!T.$('#agent-log .agent-subagent[data-item-id="' + spawn.item_id + '"]')
      || !!(rowOf(T, spawn.item_id) && rowOf(T, spawn.item_id).classList.contains('agent-subagent')));
    const w = rowOf(T, wait.item_id);
    check('wait (kind other) keeps the generic row', !!w && !w.classList.contains('agent-typed'));
    eq('no Codex call reads as a todo row', calls(events).map((i) => T.agentTypedToolKind(i, 'codex')).filter((k) => k === 'todo'), []);
  }
  {
    const T = await open(golden('codex-plan-update'));
    check('the plan update fills the Tasks panel', !T.$('#agent-tasks').hidden);
  }

  // -------------------------------------------------------------------------
  console.log('\nApproval cards, by request kind (crow#1871\'s goldens):');
  {
    // codex-command-approval, up to its first request: what Codex asks is the
    // command, its directory and why.
    const events = golden('codex-command-approval');
    const s = events[0].session_id;
    const T = await open(upToRequest(events, 0));
    const req = requestsOf(events)[0];
    const card = T.$('#agent-log .agent-approval[data-request="' + req.request_id + '"]');
    eq('a command request is a Command approval', text(card.querySelector('.agent-request-title')), 'Command approval');
    eq('with the command', text(card.querySelector('.agent-request-code')), 'git push origin HEAD');
    eq('its directory', [...card.querySelectorAll('.agent-request-field')].map(reqField), [['Directory', ROOT]]);
    eq('and why Codex asks, without the command and directory again', card.querySelector('.agent-request-reason').textContent,
      'Push the fix so CI runs on it.');
    eq('no Always allow when it isn\'t offered', [...card.querySelectorAll('[data-decision]')].map((b) => b.dataset.decision),
      ['menu', 'cancel', 'decline', 'accept']);
    eq('the bar summarizes the command', text(T.$('#agent-request-bar .agent-request-summary')), 'git push origin HEAD');
    // No feedback: the composer keeps sending messages (queued, with the request open).
    eq('no decline-with-feedback when the request takes none', T.doc.getElementById('agent-input').placeholder, 'Message the agent…');
    T.type('use the cached copy');
    eq('Send queues instead of declining', T.doc.getElementById('agent-send').getAttribute('aria-label'), 'Queue message');
    const inbox = T.doc.createElement('div');
    T.inboxApprovalBody(inbox, T.sessions[0], req, T.agentView.items.get(req.item_id), 'codex', new Map());
    eq('the Inbox card leads with the same command', text(inbox.querySelector('.agent-request-code')), 'git push origin HEAD');

    // A subcommand's approval (crow#1873 review): Codex asks about one
    // command its running call starts (`approvalId`), and the request names
    // it. The card and the bar lead with it, not with the call's command.
    const sub = Object.assign({}, req, { request_id: req.request_id + '#sub-1', command: 'npm publish',
      reason: 'Publish the release.\nCommand: npm publish\nWorking directory: ' + ROOT + '/pkg', cwd: ROOT + '/pkg' });
    const T2 = await open(upToRequest(events, 0).filter((e) => e.type !== 'request.opened'));
    live(T2.stream(), ev(s, 'item.upserted', Object.assign({}, T.agentView.items.get(req.item_id), { status: 'running' })));
    live(T2.stream(), ev(s, 'request.opened', sub));
    T2.flushFrames();
    const subCard = T2.$('#agent-log .agent-approval[data-request="' + sub.request_id + '"]');
    eq('a subcommand\'s card leads with the command asked about', text(subCard.querySelector('.agent-request-code')), 'npm publish');
    eq('in its own directory, saying which command it runs inside', [...subCard.querySelectorAll('.agent-request-field')].map(reqField),
      [['Directory', ROOT + '/pkg'], ['Runs inside', 'git push origin HEAD']]);
    eq('and the reason is only why', subCard.querySelector('.agent-request-reason').textContent, 'Publish the release.');
    eq('the bar, where Approve is, names it too', text(T2.$('#agent-request-bar .agent-request-summary')), 'npm publish');
    // A stdin approval is about input to the running process, not running it.
    const stdin = Object.assign({}, req, { request_id: req.request_id + '#stdin-1', tool_name: 'write_stdin',
      command: 'git push origin HEAD', reason: 'Command: git push origin HEAD\nWorking directory: ' + ROOT, cwd: ROOT });
    const stdinCard = T2.agentRequestDetails(stdin, T.agentView.items.get(req.item_id), 'codex');
    eq('a stdin approval says it sends input to the running command', [...stdinCard.querySelectorAll('.agent-request-field')].map(reqField),
      [['Asks to', 'Send input to this running command'], ['Directory', ROOT]]);
    eq('naming that command', text(stdinCard.querySelector('.agent-request-code')), 'git push origin HEAD');
    check('with no reason left to repeat', !stdinCard.querySelector('.agent-request-reason'));

    // A reason that is more than the command keeps its line breaks.
    const kept = T2.agentRequestDetails(Object.assign({}, req, {
      reason: 'Push the fix so CI runs on it.\nNetwork access to github.com (https).\nCommand: git push origin HEAD' }), null, 'codex');
    const reasonNode = kept.querySelector('.agent-request-reason');
    eq('a reason of several lines keeps them', reasonNode.textContent, 'Push the fix so CI runs on it.\nNetwork access to github.com (https).');
    T2.doc.body.appendChild(kept);
    eq('and the card shows them as lines', T2.window.getComputedStyle(reasonNode).whiteSpace, 'pre-line');
  }

  {
    // codex-interrupt-approval: a request a Stop cancels reads Cancelled.
    const events = golden('codex-interrupt-approval');
    const T = await open(events);
    const req = requestsOf(events)[0];
    const row = rowOf(T, req.item_id);
    check('a request the turn\'s stop cancelled is no longer a card', !T.$('#agent-log .agent-approval[data-request="' + req.request_id + '"]'));
    eq('its call\'s row reads Cancelled', row && [text(row.querySelector('.agent-row-label')), text(row.querySelector('.agent-row-preview')),
      text(row.querySelector('.agent-chip-outcome'))], ['Command approval', 'git push --force origin HEAD', 'Cancelled']);
    check('and the bar is gone', T.$('#agent-request-bar').hidden);
  }

  {
    // codex-file-change-approval: a file outside the workspace, its diff,
    // and Always allow (Codex offers it).
    const events = golden('codex-file-change-approval');
    const T = await open(upToRequest(events, 0));
    const req = requestsOf(events)[0];
    const fcard = T.$('#agent-log .agent-approval[data-request="' + req.request_id + '"]');
    eq('a file change request is a File change approval', text(fcard.querySelector('.agent-request-title')), 'File change approval');
    eq('with its file and what happens to it', [...fcard.querySelectorAll('.agent-request-field')].map(reqField),
      [['File', '/home/replay-user/.config/acme/deploy.json'], ['Change', 'Create the file']]);
    eq('and its diff', fcard.querySelectorAll('.agent-diff-line.add').length, 1);
    check('Always allow where it is offered', !!fcard.querySelector('[data-decision="accept_for_session"]'));
    eq('the bar names the file', text(T.$('#agent-request-bar .agent-request-summary')), '/home/replay-user/.config/acme/deploy.json');
  }

  {
    // codex-elicitation: an MCP server's form, then an MCP tool's approval.
    const events = golden('codex-elicitation');
    const [form, tool] = requestsOf(events);
    const T = await open(upToRequest(events, 0));
    const card = T.$('#agent-log .agent-approval[data-request="' + form.request_id + '"]');
    eq('an MCP elicitation is an MCP server request', text(card.querySelector('.agent-request-title')), 'MCP server request');
    eq('it names its server', [...card.querySelectorAll('.agent-request-field')].map(reqField), [['Server', 'linear']]);
    const choices = (node) => [...node.querySelectorAll('.agent-request-form-choice')]
      .map((c) => [c.querySelector('input').type, text(c.querySelector('.agent-request-form-label')), c.querySelector('input').checked]);
    const legend = card.querySelector('.agent-request-form legend');
    eq('and its form: the field with its choices, its default picked (crow#1873)', [legend.firstChild.textContent, choices(card)],
      ['Team', [['radio', 'Platform', true], ['radio', 'Web', false], ['radio', 'Mobile', false]]]);
    eq('a field the form needs says so', text(legend.querySelector('.agent-request-form-required')), 'Required');
    check('and can\'t be cleared', !card.querySelector('.agent-request-form-clear'));
    eq('with the server\'s message: the field shows its default, so no line repeats it', card.querySelector('.agent-request-reason').textContent,
      'Which team should own the new issue?');
    eq('the bar names the server and reads the message', text(T.$('#agent-request-bar .agent-request-summary')),
      'linear: Which team should own the new issue?');
    // Pick Web and approve: crowd gets the answer, as the recorded run sent it.
    const web = [...card.querySelectorAll('.agent-request-form-choice input')].find((i) => i.value === 'Web');
    web.checked = true;
    web.dispatchEvent(new T.window.Event('change', { bubbles: true }));
    T.click(card.querySelector('[data-decision="accept"]'));
    await settle();
    const sent = T.called('approve').pop();
    eq('Approve sends the form\'s answer', [sent.params.request_id, sent.params.decision, sent.params.answers],
      [form.request_id, 'accept', { team: ['Web'] }]);
    // The run goes on as recorded: the settled request lists what was sent.
    replay(T.stream(), events.slice(upToRequest(events, 0).length, events.findIndex((e) => e.type === 'request.resolved') + 1));
    T.flushFrames();
    const done = T2body(T, form);
    eq('the settled request lists the answer sent', [...done.querySelectorAll('.agent-request-field')].map(reqField),
      [['Server', 'linear'], ['Team', 'Web']]);
    const T2 = await open(upToRequest(events, 1));
    const toolCard = T2.$('#agent-log .agent-approval[data-request="' + tool.request_id + '"]');
    eq('an MCP tool\'s approval names its server', reqField(toolCard.querySelector('.agent-request-field')), ['Server', 'linear']);
    check('and offers Always allow', !!toolCard.querySelector('[data-decision="accept_for_session"]'));
    // One that names no tool comes as `mcp__<server>`.
    const bare = T2.agentRequestDetails(Object.assign({}, form, { tool_name: 'mcp__linear' }), null, 'codex');
    eq('a server\'s request that names no tool still reads its server', reqField(bare.querySelector('.agent-request-field')), ['Server', 'linear']);
  }

  {
    // What the form shows is what Approve sends (crow#1873 review): a field
    // that starts with its default and is emptied goes empty, not with that
    // default. The fields are the runner's own (formQuestions), and what the
    // card sends goes through the runner's formContent, as the bridge does.
    const { formQuestions, formContent } = await import(
      require('url').pathToFileURL(path.join(__dirname, '../agent-runtime/codex-requests.mjs')).href);
    const schema = { type: 'object', required: ['title'], properties: {
      title: { type: 'string', title: 'Title' },
      labels: { type: 'array', items: { enum: ['bug', 'chore'] }, default: ['bug'] },
      note: { type: 'string', default: 'please triage' },
      urgent: { type: 'boolean', default: false },
    } };
    const events = golden('codex-elicitation');
    const s = events[0].session_id;
    const base = requestsOf(events)[0];
    const req = Object.assign({}, base, { request_id: base.request_id + '-defaults', offered_decisions: ['decline', 'cancel'],
      reason: 'File it.', questions: formQuestions(schema) });
    const T = await open(upToRequest(events, 0).filter((e) => e.type !== 'request.opened'));
    live(T.stream(), ev(s, 'request.opened', req));
    T.flushFrames();
    const card = () => T.$('#agent-log .agent-approval[data-request="' + req.request_id + '"]');
    const field = (q) => card().querySelector('.agent-request-form-field[data-question="' + q + '"]');
    eq('each field starts from its default', [
      [...field('labels').querySelectorAll('input')].map((i) => [i.value, i.checked]),
      field('note').querySelector('input').value,
      [...field('urgent').querySelectorAll('input')].map((i) => [i.value, i.checked])],
      [[['bug', true], ['chore', false]], 'please triage', [['Yes', false], ['No', true]]]);
    eq('only the field the form needs is Required', [...card().querySelectorAll('.agent-request-form-field')]
      .map((f) => !!f.querySelector('.agent-request-form-required')), [true, false, false, false]);
    check('no line on the card repeats a default', !text(card()).includes('default'));
    // Uncheck bug, empty the note, Clear urgent, fill in the title.
    const bug = field('labels').querySelector('input[value="bug"]');
    bug.checked = false;
    bug.dispatchEvent(new T.window.Event('change', { bubbles: true }));
    const note = field('note').querySelector('input');
    note.value = '';
    note.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    const clear = field('urgent').querySelector('.agent-request-form-clear');
    T.click(clear);
    eq('Clear unpicks the radio button', [...field('urgent').querySelectorAll('input')].map((i) => i.checked), [false, false]);
    check('and goes away', clear.hidden);
    const title = field('title').querySelector('input');
    title.value = 'Sidebar bug';
    title.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    T.click(card().querySelector('[data-decision="accept"]'));
    await settle();
    const sent = T.called('approve').pop().params.answers;
    eq('Approve sends the emptied fields empty', sent, { title: ['Sidebar bug'], labels: [], note: [], urgent: [] });
    const filled = formContent(schema, sent);
    eq('and Codex gets none of their defaults', filled.content, { title: 'Sidebar bug', labels: [] });
    // Settled, the request lists what was sent: nothing, for the emptied fields.
    live(T.stream(), ev(s, 'request.resolved', Object.assign({}, req, { status: 'resolved', decision: 'accept',
      answers: filled.contract, resolved_at: '2026-12-22T03:47:09.000Z' })));
    T.flushFrames();
    eq('the settled request says the emptied fields went empty',
      [...T2body(T, req).querySelectorAll('.agent-request-question')].map(reqField),
      [['Title', 'Sidebar bug'], ['labels', '—'], ['note', '—'], ['urgent', '—']]);

    // Left as it starts, the form sends its defaults, as Codex would fill them.
    const req2 = Object.assign({}, req, { request_id: base.request_id + '-defaults-2', tool_name: 'mcp__linear',
      created_at: '2026-12-22T03:47:10.000Z' });
    delete req2.item_id;
    live(T.stream(), ev(s, 'request.opened', req2));
    T.flushFrames();
    const card2 = T.$('#agent-log .agent-approval[data-request="' + req2.request_id + '"]');
    const title2 = card2.querySelector('.agent-request-form-field[data-question="title"] input');
    title2.value = 'Sidebar bug';
    title2.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    T.click(card2.querySelector('[data-decision="accept"]'));
    await settle();
    const sent2 = T.called('approve').pop().params.answers;
    eq('a field that holds its default is left out, for the runner to send the server\'s own', sent2, { title: ['Sidebar bug'] });
    eq('which is what the card showed', formContent(schema, sent2).content,
      { title: 'Sidebar bug', labels: ['bug'], note: 'please triage', urgent: false });
    eq('and the settled card lists it, before the runner\'s record arrives',
      [...T2body(T, req2).querySelectorAll('.agent-request-question')].map(reqField),
      [['Title', 'Sidebar bug'], ['labels', 'bug'], ['note', 'please triage'], ['urgent', 'No']]);

    // A default no typed answer carries as it is (crow#1873 review): "" and
    // "  - " are trimmed away as answers, and a line break needs a box that
    // keeps it. Untouched, each goes out exactly as the server gave it, and a
    // required field whose default is "" can be approved.
    const odd = { type: 'object', required: ['note'], properties: {
      note: { type: 'string', default: '' },
      memo: { type: 'string', default: '' },
      pad: { type: 'string', default: '  - ' },
      body: { type: 'string', default: 'a\nb' },
    } };
    const exact = { note: '', memo: '', pad: '  - ', body: 'a\nb' };
    const openOdd = (n, at) => {
      const r = Object.assign({}, req, { request_id: base.request_id + '-odd-' + n, created_at: at, questions: formQuestions(odd) });
      delete r.item_id;
      live(T.stream(), ev(s, 'request.opened', r));
      T.flushFrames();
      return [r, T.$('#agent-log .agent-approval[data-request="' + r.request_id + '"]')];
    };
    const [, oddCard] = openOdd(1, '2026-12-22T03:47:11.000Z');
    const box = (c, q) => c.querySelector('.agent-request-form-field[data-question="' + q + '"] .agent-request-form-input');
    eq('each box starts from its default as given', ['note', 'memo', 'pad', 'body'].map((q) => box(oddCard, q).value), ['', '', '  - ', 'a\nb']);
    eq('a default with a line break gets a box that keeps it', [box(oddCard, 'body').tagName, box(oddCard, 'note').tagName], ['TEXTAREA', 'INPUT']);
    T.click(oddCard.querySelector('[data-decision="accept"]'));
    await settle();
    const oddSent = T.called('approve').pop().params.answers;
    eq('untouched, Approve sends no answers', oddSent, undefined);
    eq('so the runner sends every default exactly, the required "" too', formContent(odd, oddSent || {}), { content: exact,
      contract: { note: [''], memo: [''], pad: ['  - '], body: ['a\nb'] } });
    // Typed in and put back, a field holds its default again; an edit to
    // the multi-line box keeps its line break.
    const [, oddCard2] = openOdd(2, '2026-12-22T03:47:12.000Z');
    const type = (q, v) => {
      const b = box(oddCard2, q);
      b.value = v;
      b.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    };
    type('note', 'x');
    type('note', '');
    type('body', 'a\nc');
    T.click(oddCard2.querySelector('[data-decision="accept"]'));
    await settle();
    const oddSent2 = T.called('approve').pop().params.answers;
    eq('a box put back to its default is left out, an edit keeps its line break', oddSent2, { body: ['a\nc'] });
    eq('and the runner sends the rest as given', formContent(odd, oddSent2).content, Object.assign({}, exact, { body: 'a\nc' }));

    // A list of free text shows its whole default, one value a line, and
    // takes one a line; a choice whose label ends in a space can be sent
    // (crow#1873 review).
    const listy = { type: 'object', properties: {
      tags: { type: 'array', items: { type: 'string' }, default: ['a', 'b'] },
      team: { type: 'string', enum: ['Web ', 'Ops'] },
    } };
    const lr = Object.assign({}, req, { request_id: base.request_id + '-list', created_at: '2026-12-22T03:47:13.000Z',
      questions: formQuestions(listy) });
    delete lr.item_id;
    live(T.stream(), ev(s, 'request.opened', lr));
    T.flushFrames();
    const listCard = T.$('#agent-log .agent-approval[data-request="' + lr.request_id + '"]');
    const tags = box(listCard, 'tags');
    eq('the list shows its whole default, one a line', [tags.tagName, tags.value, tags.placeholder], ['TEXTAREA', 'a\nb', 'One per line']);
    tags.value = 'a\nb\nc\n';
    tags.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    const spacedWeb = [...listCard.querySelectorAll('[data-question="team"] input')].find((i) => i.value === 'Web ');
    spacedWeb.checked = true;
    spacedWeb.dispatchEvent(new T.window.Event('change', { bubbles: true }));
    T.click(listCard.querySelector('[data-decision="accept"]'));
    await settle();
    const listSent = T.called('approve').pop().params.answers;
    eq('Approve sends each line, and the picked label', listSent, { tags: ['a', 'b', 'c'], team: ['Web'] });
    eq('which the runner takes as the list and the choice', formContent(listy, listSent), { content: { tags: ['a', 'b', 'c'], team: 'Web ' },
      contract: { tags: ['a', 'b', 'c'], team: ['Web'] } });

    // Two choices with one title read their values too, and Approve sends
    // the one picked; fields named `constructor` and `toString` draw and
    // send as any other (crow#1873 review).
    const twins = { type: 'object', properties: {
      p: { type: 'string', oneOf: [{ const: 'id1', title: 'Web' }, { const: 'id2', title: 'Web' }] },
      constructor: { type: 'string', enum: ['a', 'b'], default: 'a' },
      toString: { type: 'string' },
    } };
    const tr = Object.assign({}, req, { request_id: base.request_id + '-twins', created_at: '2026-12-22T03:47:14.000Z',
      questions: formQuestions(twins) });
    delete tr.item_id;
    live(T.stream(), ev(s, 'request.opened', tr));
    T.flushFrames();
    const twinCard = T.$('#agent-log .agent-approval[data-request="' + tr.request_id + '"]');
    const radios = (q) => [...twinCard.querySelectorAll('.agent-request-form-field[data-question="' + q + '"] input')];
    eq('choices with one title read apart', radios('p').map((i) => i.value), ['Web (id1)', 'Web (id2)']);
    eq('a field named constructor draws, its default picked', radios('constructor').map((i) => [i.value, i.checked]),
      [['a', true], ['b', false]]);
    check('and one named toString has its box', !!box(twinCard, 'toString') && box(twinCard, 'toString').value === '');
    radios('p')[1].checked = true;
    radios('p')[1].dispatchEvent(new T.window.Event('change', { bubbles: true }));
    T.click(twinCard.querySelector('[data-decision="accept"]'));
    await settle();
    const twinSent = T.called('approve').pop().params.answers;
    eq('Approve sends the one picked', twinSent, { p: ['Web (id2)'] });
    eq('and Codex gets its value, and constructor its default', formContent(twins, twinSent).content, { p: 'id2', constructor: 'a' });

    // A field left alone takes no other field's answer, even when its
    // description or title reads as that field's key (crow#1873 review).
    const named = { type: 'object', required: ['owner'], properties: {
      repo: { type: 'string', description: 'project', default: 'crow' }, project: { type: 'string' },
      owner: { type: 'string', title: 'team' }, team: { type: 'string' } } };
    const nr = Object.assign({}, req, { request_id: base.request_id + '-named', created_at: '2026-12-22T03:47:15.000Z',
      questions: formQuestions(named) });
    delete nr.item_id;
    live(T.stream(), ev(s, 'request.opened', nr));
    T.flushFrames();
    const namedCard = T.$('#agent-log .agent-approval[data-request="' + nr.request_id + '"]');
    for (const [q, v] of [['project', 'Apollo'], ['team', 'Web']]) {
      const b = box(namedCard, q);
      b.value = v;
      b.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    }
    eq('the card shows repo\'s default and owner blank', [box(namedCard, 'repo').value, box(namedCard, 'owner').value], ['crow', '']);
    T.click(namedCard.querySelector('[data-decision="accept"]'));
    await settle();
    const namedSent = T.called('approve').pop().params.answers;
    eq('Approve sends the two fields filled in', namedSent, { project: ['Apollo'], team: ['Web'] });
    eq('the required owner left blank is refused, not filled with team\'s answer', formContent(named, namedSent),
      { error: 'answer owner: the form needs it' });
    eq('and repo keeps its default, not project\'s answer', formContent(Object.assign({}, named, { required: [] }), namedSent).content,
      { repo: 'crow', project: 'Apollo', team: 'Web' });

    // A number with titled choices: the card's title reaches Codex as its
    // number (crow#1873 review).
    const level = { type: 'object', properties: { p: { type: 'integer', oneOf: [{ const: 1, title: 'Low' }, { const: 2, title: 'High' }] } } };
    const vr = Object.assign({}, req, { request_id: base.request_id + '-level', created_at: '2026-12-22T03:47:16.000Z',
      questions: formQuestions(level) });
    delete vr.item_id;
    live(T.stream(), ev(s, 'request.opened', vr));
    T.flushFrames();
    const levelCard = T.$('#agent-log .agent-approval[data-request="' + vr.request_id + '"]');
    const low = [...levelCard.querySelectorAll('.agent-request-form-field[data-question="p"] input')].find((i) => i.value === 'Low');
    low.checked = true;
    low.dispatchEvent(new T.window.Event('change', { bubbles: true }));
    T.click(levelCard.querySelector('[data-decision="accept"]'));
    await settle();
    const levelSent = T.called('approve').pop().params.answers;
    eq('Approve sends the title picked, and Codex gets its number', [levelSent, formContent(level, levelSent).content],
      [{ p: ['Low'] }, { p: 1 }]);

    // A blank choice is drawn as "(blank)" and can be picked again after
    // another: every choice the form offers can be sent (crow#1873 review).
    const blank = { type: 'object', required: ['p'], properties: {
      p: { type: 'string', enum: ['', 'a'], default: '' }, o: { type: 'string', enum: ['', 'a'], default: 'a' } } };
    const br = Object.assign({}, req, { request_id: base.request_id + '-blank', created_at: '2026-12-22T03:47:17.000Z',
      questions: formQuestions(blank) });
    delete br.item_id;
    live(T.stream(), ev(s, 'request.opened', br));
    T.flushFrames();
    const blankCard = T.$('#agent-log .agent-approval[data-request="' + br.request_id + '"]');
    const blankRadios = (q) => [...blankCard.querySelectorAll('.agent-request-form-field[data-question="' + q + '"] input')];
    const pick = (q, i) => {
      blankRadios(q)[i].checked = true;
      blankRadios(q)[i].dispatchEvent(new T.window.Event('change', { bubbles: true }));
    };
    eq('both choices are drawn, the blank one picked', blankRadios('p').map((i) => [i.value, i.checked]), [['(blank)', true], ['a', false]]);
    pick('p', 1);
    pick('p', 0);
    pick('o', 0);
    T.click(blankCard.querySelector('[data-decision="accept"]'));
    await settle();
    const blankSent = T.called('approve').pop().params.answers;
    eq('the blank one picked back holds its default; picked over "a" it is sent', blankSent, { o: ['(blank)'] });
    eq('and Codex gets "" for both', formContent(blank, blankSent).content, { p: '', o: '' });
  }

  {
    // A form that needs answers (as codex-requests.mjs sends one: no
    // one-click accept): Approve is there, the fields are filled on the card
    // and in the Inbox, and crowd's refusal shows on the card.
    const events = golden('codex-elicitation');
    const s = events[0].session_id;
    const base = requestsOf(events)[0];
    const req = Object.assign({}, base, { request_id: base.request_id + '-needs', offered_decisions: ['decline', 'cancel'],
      reason: 'Pick a team.\nA field you leave unanswered gets its default: urgent = false.',
      questions: [
        { id: 'team', header: 'Team', question: 'Which team?', multi_select: false, options: [{ label: 'Platform' }, { label: 'Web' }] },
        { id: 'count', question: 'How many', multi_select: false, options: [] },
        { id: 'labels', question: 'labels', multi_select: true, options: [{ label: 'bug' }, { label: 'chore' }] },
      ] });
    const T = await open(upToRequest(events, 0).filter((e) => e.type !== 'request.opened'));
    live(T.stream(), ev(s, 'request.opened', req));
    T.flushFrames();
    const card = () => T.$('#agent-log .agent-approval[data-request="' + req.request_id + '"]');
    eq('a form that needs answers still offers Approve', [...card().querySelectorAll('[data-decision]')].map((b) => b.dataset.decision),
      ['menu', 'cancel', 'decline', 'accept']);
    eq('each field: a header and its question, a text box, check boxes for several',
      [...card().querySelectorAll('.agent-request-form-field')].map((f) => [text(f.querySelector('legend')),
        text(f.querySelector('.agent-request-desc')), [...f.querySelectorAll('input')].map((i) => i.type)]),
      [['Team', 'Which team?', ['radio', 'radio']], ['How many', null, ['text']], ['labels', null, ['checkbox', 'checkbox']]]);
    const fill = (node, q, value) => {
      const f = node.querySelector('.agent-request-form-field[data-question="' + q + '"]');
      const input = value === undefined ? f.querySelector('input[type="text"]') : [...f.querySelectorAll('input')].find((i) => i.value === value);
      if (input.type === 'text') { input.value = '2'; input.dispatchEvent(new T.window.Event('input', { bubbles: true })); return; }
      input.checked = !input.checked;
      input.dispatchEvent(new T.window.Event('change', { bubbles: true }));
    };
    fill(card(), 'team', 'Web');
    // A redraw while the operator types (the request sent again) keeps the
    // cursor in the box, where it was.
    const box = card().querySelector('.agent-request-form-field[data-question="count"] input');
    box.focus();
    box.value = '12';
    box.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    box.setSelectionRange(1, 1);
    live(T.stream(), ev(s, 'request.opened', Object.assign({}, req)));
    T.flushFrames();
    await settle();
    const again = card().querySelector('.agent-request-form-field[data-question="count"] input');
    check('the card was drawn again', again !== box);
    eq('the cursor stays in the box, where it was', [T.doc.activeElement === again, again.value, again.selectionStart],
      [true, '12', 1]);
    again.value = '';
    again.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    again.blur();
    await settle();
    live(T.stream(), ev(s, 'request.opened', Object.assign({}, req)));
    T.flushFrames();
    await settle();
    check('a box the operator left isn\'t focused again', T.doc.activeElement !== card().querySelector('.agent-request-form-field[data-question="count"] input'));
    // crowd refuses a form missing a field it needs: the card says so, and keeps what was filled.
    T.server.approve = () => { throw new Error('The SDK runtime didn\'t take the answer: answer count: the form needs it'); };
    T.click(card().querySelector('[data-decision="accept"]'));
    await settle();
    T.flushFrames();
    eq('a refused form says why', text(card().querySelector('.agent-request-error')),
      'Couldn’t send: The SDK runtime didn\'t take the answer: answer count: the form needs it');
    eq('what was sent', T.called('approve').pop().params.answers, { team: ['Web'] });
    // Drawn again (the Inbox's card; inbox.test.js sends from it), the form
    // keeps what was filled, and what is filled there is the card's too.
    const inbox = T.doc.createElement('div');
    T.inboxApprovalBody(inbox, T.sessions[0], req, null, 'codex', new Map());
    eq('the Inbox card shows the same form, filled in as far as it goes', inbox.querySelector('input[value="Web"]').checked, true);
    fill(inbox, 'count');
    fill(inbox, 'labels', 'bug');
    fill(inbox, 'labels', 'chore');
    T.server.approve = (p) => ({ session_id: p.session_id, request_id: p.request_id, decision: p.decision });
    T.click(card().querySelector('[data-decision="accept"]'));
    await settle();
    const sent = T.called('approve').pop().params;
    eq('Approve sends every field filled in', [sent.session_id, sent.decision, sent.answers],
      [s, 'accept', { team: ['Web'], count: ['2'], labels: ['bug', 'chore'] }]);
    T.flushFrames();
    check('and the card settles', !T.$('#agent-log .agent-approval[data-request="' + req.request_id + '"]'));
    // Decline sends no answers.
    const declined = T.agentRequestDetails(Object.assign({}, req, { request_id: req.request_id + '-2' }), null, 'codex');
    check('a fresh form starts empty', ![...declined.querySelectorAll('input')].some((i) => i.checked || i.value === '2'));
  }

  {
    // codex-question: Codex's question is the question panel, each question
    // with its header and choices.
    const events = golden('codex-question');
    const T = await open(upToRequest(events, 0));
    eq('it asks the first question', text(T.$('.agent-question-text')), 'Where should short links be stored?');
    eq('under its header', text(T.$('.agent-question-header')), 'Store');
    eq('with its choices', T.$$('.agent-question-option-label').map(text), ['Postgres (Recommended)', 'SQLite']);
    eq('and no approval bar', T.$('#agent-request-bar').hidden, true);
    // Codex's question names no call: it has a row of its own in the log,
    // as a call's question has (crow#1873 review).
    const [q] = requestsOf(events);
    const row = rowOf(T, 'request:' + q.request_id);
    eq('and a row in the log', [text(row && row.querySelector('.agent-row-label')), text(row && row.querySelector('.agent-chip-outcome'))],
      ['Question', 'Waiting']);
  }

  {
    // Kinds the goldens have no request for.
    const T = await open(upToRequest(golden('codex-command-approval'), 0));
    const h = 'codex';
    const t = (r, i) => T.agentRequestTitle(r, i, h);
    const cmd = { kind: 'tool_call', tool_name: 'shell', tool_kind: 'command', input: { command: 'ls' } };
    const other = { kind: 'tool_call', tool_name: 'some_tool', tool_kind: 'other', input: { network: true } };
    const perm = T.agentRequestDetails({ kind: 'permission', tool_name: 'some_tool' }, other, h);
    eq('a permission about another call shows its input as JSON', JSON.parse(perm.querySelector('.agent-request-code').textContent), { network: true });
    eq('and is a Tool approval', t({ kind: 'permission', tool_name: 'some_tool' }, other), 'Tool approval');
    eq('a permission about a command reads by the item\'s kind', t({ kind: 'permission', tool_name: 'shell' }, cmd), 'Command approval');
    eq('Codex has no plan card, whatever the tool is called', t({ kind: 'permission', tool_name: 'ExitPlanMode' }), 'Permission request');
    eq('Claude\'s still does', T.agentRequestTitle({ kind: 'permission', tool_name: 'ExitPlanMode' }, null, 'claude'), 'Plan approval');
  }

  {
    // Requests that name no call the view holds (crow#1873 review), each as
    // the runner opens it (codex-runner.test.mjs pins them): Codex's
    // permission request, which has no item, and an MCP server's form while
    // no call of its runs. Codex's question is the codex-question golden's,
    // above. Each has its card in the log, where it was opened, with all it
    // asks, and its form.
    const events = golden('codex-command');
    const s = events[0].session_id;
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(events.slice(0, upto + 1));
    const turn = events[upto].payload.turn_id;
    const perm = { request_id: 'request:codex:t:T1', turn_id: turn, kind: 'permission', status: 'pending',
      response_capability: { type: 'live', supports_feedback: false }, created_at: '2026-12-22T03:47:01.000Z',
      tool_name: 'request_permissions',
      reason: 'Cache the build. Codex asks for write access to /home/u/.cache/acme; network access.',
      blocked_path: '/home/u/.cache/acme', offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'] };
    live(T.stream(), ev(s, 'request.opened', perm));
    T.flushFrames();
    const card = (id) => T.$('#agent-log .agent-approval[data-request="' + id + '"]');
    check('a permission request has its card in the log', !!card(perm.request_id));
    eq('named for what it is', text(card(perm.request_id).querySelector('.agent-request-title')), 'Permission request');
    eq('with the folder it asks for', [...card(perm.request_id).querySelectorAll('.agent-request-field')].map(reqField),
      [['Outside the allowed folders', '/home/u/.cache/acme']]);
    eq('and all it asks', text(card(perm.request_id).querySelector('.agent-request-reason')), perm.reason);
    eq('the bar says what it asks too', [text(T.$('#agent-request-bar .agent-request-title')), text(T.$('#agent-request-bar .agent-request-summary'))],
      ['Permission request', perm.reason]);
    // Work that starts later draws below it.
    const msg = { item_id: 'item:codex:t:msg_after', turn_id: turn, kind: 'assistant_message', status: 'completed',
      text: 'Cached.', started_at: '2026-12-22T03:47:05.000Z', completed_at: '2026-12-22T03:47:05.000Z' };
    live(T.stream(), ev(s, 'item.upserted', msg));
    T.flushFrames();
    const reply = [...T.doc.querySelectorAll('#agent-log .agent-md')].find((n) => text(n) === 'Cached.');
    check('it stays where it was opened, above what came after',
      !!reply && !!(card(perm.request_id).compareDocumentPosition(reply) & T.window.Node.DOCUMENT_POSITION_FOLLOWING));
    T.click(card(perm.request_id).querySelector('[data-decision="accept"]'));
    await settle();
    eq('Approve answers it', [T.called('approve').pop().params.request_id, T.called('approve').pop().params.decision],
      [perm.request_id, 'accept']);
    live(T.stream(), ev(s, 'request.resolved', Object.assign({}, perm, { status: 'resolved', decision: 'accept', resolved_at: '2026-12-22T03:47:02.000Z' })));
    T.flushFrames();
    const done = rowOf(T, 'request:' + perm.request_id);
    eq('settled, it reads Approved where it was', [text(done && done.querySelector('.agent-row-label')),
      text(done && done.querySelector('.agent-chip-outcome'))], ['Permission request', 'Approved']);
    check('and still above what came after', !!(done.compareDocumentPosition(reply) & T.window.Node.DOCUMENT_POSITION_FOLLOWING));

    // An MCP server's form with no call of its running: no item_id, named
    // `mcp__<server>`.
    const [base] = requestsOf(golden('codex-elicitation'));
    const form = Object.assign({}, base, { request_id: 'request:codex:t:T1#elicitation-2', turn_id: turn,
      tool_name: 'mcp__linear', created_at: '2026-12-22T03:47:06.000Z' });
    delete form.item_id;
    live(T.stream(), ev(s, 'request.opened', form));
    T.flushFrames();
    const formCard = card(form.request_id);
    check('a form with no call has its card in the log', !!formCard);
    eq('naming its server', reqField(formCard && formCard.querySelector('.agent-request-field')), ['Server', 'linear']);
    eq('with its form, its default picked', [...formCard.querySelectorAll('.agent-request-form-choice input')].map((i) => [i.value, i.checked]),
      [['Platform', true], ['Web', false], ['Mobile', false]]);
    eq('the bar names the server', text(T.$('#agent-request-bar .agent-request-summary')),
      'linear: Which team should own the new issue?');
    const web = [...formCard.querySelectorAll('.agent-request-form-choice input')].find((i) => i.value === 'Web');
    web.checked = true;
    web.dispatchEvent(new T.window.Event('change', { bubbles: true }));
    // The bar's Approve sends what the card's form holds.
    T.click(T.$('#agent-request-bar [data-decision="accept"]'));
    await settle();
    eq('Approve sends the form', T.called('approve').pop().params.answers, { team: ['Web'] });
  }

  {
    // The same from a snapshot: a reload draws the card of an open request
    // that names no call.
    const events = golden('codex-command');
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(events.slice(0, upto + 1));
    const turn = events[upto].payload.turn_id;
    const perm = { request_id: 'request:codex:t:T9', turn_id: turn, kind: 'permission', status: 'pending',
      response_capability: { type: 'live', supports_feedback: false }, created_at: '2026-12-22T03:47:01.000Z',
      tool_name: 'request_permissions', reason: 'Codex asks for network access.',
      offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'] };
    snapshot(T.stream(), { status: null, items: [], turns: [], tasks: [], has_more_before: false, snapshot_session_seq: seq,
      open_requests: [perm], request_items: [], request_items_left_out: [] });
    T.flushFrames();
    const c = T.$('#agent-log .agent-approval[data-request="' + perm.request_id + '"]');
    eq('a reload draws its card', [text(c && c.querySelector('.agent-request-title')), text(c && c.querySelector('.agent-request-reason'))],
      ['Permission request', 'Codex asks for network access.']);
  }

  {
    // After the view starts over from a snapshot that no longer holds a
    // settled request's call (a long disconnect), that request adds no row
    // of its own, as on main: its call's row draws it again once the call
    // loads. A settled request about no call keeps its row, and so does an
    // open one whose call isn't held (crow#1873 review).
    const events = golden('codex-command-approval');
    const s = events[0].session_id;
    const T = await open(events);
    const [asked] = requestsOf(events);
    const settled = T.agentView.resolved.get(asked.request_id);
    check('the golden\'s request settled while the view watched', !!settled && settled.status !== 'pending');
    check('its card is on its call\'s row', !!rowOf(T, asked.item_id) && !rowOf(T, 'request:' + asked.request_id));
    const outcome = text(rowOf(T, asked.item_id).querySelector('.agent-chip-outcome'));
    check('with its outcome', !!outcome);
    const turn = asked.turn_id;
    const perm = { request_id: 'request:codex:t:T7', turn_id: turn, kind: 'permission', status: 'pending',
      response_capability: { type: 'live', supports_feedback: false }, created_at: '2026-12-22T03:47:30.000Z',
      tool_name: 'request_permissions', reason: 'Codex asks for network access.',
      offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'] };
    live(T.stream(), ev(s, 'request.opened', perm));
    live(T.stream(), ev(s, 'request.resolved', Object.assign({}, perm, { status: 'resolved', decision: 'accept',
      resolved_at: '2026-12-22T03:47:31.000Z' })));
    T.flushFrames();
    check('a settled request about no call has its row', !!rowOf(T, 'request:' + perm.request_id));
    // A snapshot far ahead: the asked call isn't in it, nor its turn.
    const later = 'turn:codex:t-later';
    const msg = { item_id: 'item:codex:t:msg-later', turn_id: later, kind: 'assistant_message', status: 'completed',
      text: 'Much later.', started_at: '2026-12-22T05:00:00.000Z', completed_at: '2026-12-22T05:00:00.000Z' };
    const waiting = { request_id: 'request:codex:t:exec-gone', item_id: 'item:codex:t:exec-gone', turn_id: later, kind: 'command',
      status: 'pending', response_capability: { type: 'live', supports_feedback: false }, created_at: '2026-12-22T05:00:01.000Z',
      tool_name: 'shell', command: 'make deploy', offered_decisions: ['accept', 'decline', 'cancel'] };
    seq += 5000;
    snapshot(T.stream(), { status: null, items: [msg], turns: [], tasks: [], has_more_before: true, snapshot_session_seq: seq,
      open_requests: [waiting], request_items: [], request_items_left_out: [waiting.item_id] });
    T.flushFrames();
    check('the settled request whose call is gone adds no row',
      !rowOf(T, 'request:' + asked.request_id) && !T.$('#agent-log [data-request="' + asked.request_id + '"]'));
    check('one about no call keeps its row', !!rowOf(T, 'request:' + perm.request_id));
    check('and an open one whose call isn\'t held keeps its card', !!T.$('#agent-log .agent-approval[data-request="' + waiting.request_id + '"]'));
    // The call loads again (an older page, here live): its row draws the
    // request as before.
    const call = calls(events).find((c) => c.item_id === asked.item_id);
    live(T.stream(), ev(s, 'item.upserted', call));
    T.flushFrames();
    const back = rowOf(T, asked.item_id);
    eq('once its call loads, its row reads the outcome again', [back && back.dataset.itemId, text(back && back.querySelector('.agent-chip-outcome'))],
      [asked.item_id, outcome]);
  }

  {
    // A change to several files asks once, about the first file's call
    // (Codex): the card, the bar and the Inbox show every file it covers
    // (crow#1873 review).
    const events = golden('codex-command');
    const s = events[0].session_id;
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(events.slice(0, upto + 1));
    const turn = events[upto].payload.turn_id;
    const files = calls(golden('codex-multi-file-edit'), 'apply_patch')
      .map((f) => Object.assign({}, f, { turn_id: turn, status: 'waiting', completed_at: null }));
    const req = { request_id: 'request:codex:t:patch', item_id: files[0].item_id, turn_id: turn, kind: 'file_change',
      status: 'pending', response_capability: { type: 'live', supports_feedback: true }, created_at: '2026-12-22T03:47:02.000Z',
      tool_name: 'apply_patch', offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'] };
    for (const f of files) live(T.stream(), ev(s, 'item.upserted', f));
    live(T.stream(), ev(s, 'request.opened', req));
    T.flushFrames();
    const filesOf = (node) => [...node.querySelectorAll('.agent-request-file .agent-request-field')]
      .map(reqField).filter(([label]) => label === 'File' || label === 'Change');
    const all = [['File', ROOT + '/NOTES.old'], ['Change', 'Delete the file'], ['File', ROOT + '/src/routes.ts'],
      ['File', ROOT + '/src/slug.ts'], ['Change', 'Create the file']];
    const card = T.$('#agent-log .agent-approval[data-request="request:codex:t:patch"]');
    eq('the card says one approval covers three files', reqField(card.querySelector('.agent-request-body > .agent-request-field')),
      ['Files', '3, one approval for all of them']);
    eq('and lists each, with what happens to it', filesOf(card), all);
    eq('with each file\'s diff', [card.querySelectorAll('.agent-request-file .agent-diff').length,
      card.querySelectorAll('.agent-diff-line.add').length, card.querySelectorAll('.agent-diff-line.del').length], [3, 3, 4]);
    eq('the bar names every file', text(T.$('#agent-request-bar .agent-request-summary')),
      '3 files: NOTES.old, src/routes.ts, src/slug.ts');
    // The Inbox, from the calls the snapshot carried beside the request.
    const inbox = T.doc.createElement('div');
    T.inboxApprovalBody(inbox, T.sessions[0], req, files[0], 'codex', new Map(files.map((f) => [f.item_id, f])));
    eq('the Inbox card lists every file too', filesOf(inbox), all);
    // A later file arriving redraws the card.
    const fourth = Object.assign({}, files[2], { item_id: files[0].item_id + '#3',
      input: Object.assign({}, files[2].input, { file_path: ROOT + '/src/extra.ts' }), result: null });
    live(T.stream(), ev(s, 'item.upserted', fourth));
    T.flushFrames();
    const again = T.$('#agent-log .agent-approval[data-request="request:codex:t:patch"]');
    eq('a file that comes later joins it', reqField(again.querySelector('.agent-request-body > .agent-request-field')),
      ['Files', '4, one approval for all of them']);

    // A frame too tight for every file (crow#1873 review): crowd names the
    // ones it left out, and the card counts them instead of showing fewer
    // files as if they were all. Here the Inbox got the first and the last.
    const partial = T.doc.createElement('div');
    T.inboxApprovalBody(partial, T.sessions[0], req, files[0], 'codex',
      new Map([files[0], files[2]].map((f) => [f.item_id, f])), new Set([files[1].item_id]));
    eq('the Inbox card counts every file of the change', reqField(partial.querySelector('.agent-request-body > .agent-request-field')),
      ['Files', '3, one approval for all of them']);
    eq('shows the ones it has', filesOf(partial).filter(([l]) => l === 'File').map(([, v]) => v), [ROOT + '/NOTES.old', ROOT + '/src/slug.ts']);
    eq('and says how many it couldn\'t load', text(partial.querySelector('.agent-request-missing')),
      '1 more file of this change isn’t shown.');
    const alone = T.doc.createElement('div');
    T.inboxApprovalBody(alone, T.sessions[0], req, files[0], 'codex', new Map([[files[0].item_id, files[0]]]),
      new Set([files[1].item_id, files[2].item_id]));
    eq('one file and two left out is still a change to three', [reqField(alone.querySelector('.agent-request-body > .agent-request-field')),
      text(alone.querySelector('.agent-request-missing'))],
      [['Files', '3, one approval for all of them'], '2 more files of this change aren’t shown.']);
    // A change past the 256 files a card shows (crow#1873 review): the rest
    // are counted, not dropped without a word.
    const many = new Map();
    for (let n = 0; n < 258; n++) {
      const id = n ? files[0].item_id + '#' + n : files[0].item_id;
      many.set(id, Object.assign({}, files[2], { item_id: id, turn_id: files[0].turn_id,
        input: Object.assign({}, files[2].input, { file_path: ROOT + '/src/f' + n + '.ts' }) }));
    }
    const big = T.agentRequestDetails(req, many.get(files[0].item_id), 'codex', (id) => many.get(id) || null);
    eq('a change to 258 files shows 256 and counts the rest',
      [reqField(big.querySelector('.agent-request-body > .agent-request-field')), big.querySelectorAll('.agent-request-file').length,
        text(big.querySelector('.agent-request-missing'))],
      [['Files', '258, one approval for all of them'], 256, '2 more files of this change aren’t shown.']);
  }

  {
    // The same in the open view, from a snapshot whose frame carried only
    // the request's own call: the card and the bar say two files are
    // missing, until one arrives.
    const events = golden('codex-command');
    const s = events[0].session_id;
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(events.slice(0, upto + 1));
    const turn = events[upto].payload.turn_id;
    const files = calls(golden('codex-multi-file-edit'), 'apply_patch')
      .map((f) => Object.assign({}, f, { turn_id: turn, status: 'waiting', completed_at: null }));
    const req = { request_id: 'request:codex:t:patch', item_id: files[0].item_id, turn_id: turn, kind: 'file_change',
      status: 'pending', response_capability: { type: 'live', supports_feedback: true }, created_at: '2026-12-22T03:47:02.000Z',
      tool_name: 'apply_patch', offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'] };
    snapshot(T.stream(), { status: null, items: [], turns: [], tasks: [], has_more_before: false, snapshot_session_seq: seq,
      open_requests: [req], request_items: [{ item: files[0] }], request_items_left_out: [files[1].item_id, files[2].item_id] });
    T.flushFrames();
    eq('the bar counts the files it can\'t name', text(T.$('#agent-request-bar .agent-request-summary')),
      '3 files: NOTES.old and 2 more');
    const card = () => T.$('#agent-log .agent-approval[data-request="request:codex:t:patch"]');
    eq('the card says so', text(card().querySelector('.agent-request-missing')), '2 more files of this change aren’t shown.');
    live(T.stream(), ev(s, 'item.upserted', files[1]));
    T.flushFrames();
    eq('a file that arrives is named', text(T.$('#agent-request-bar .agent-request-summary')),
      '3 files: NOTES.old, src/routes.ts and 1 more');
    eq('and the card counts one fewer missing', text(card().querySelector('.agent-request-missing')),
      '1 more file of this change isn’t shown.');
  }

  {
    // The request's own call didn't fit (crow#1873 review): a call larger
    // than its share of the frame, which crowd names as left out. The card
    // says so, counts it, and lists the files it holds; so do the bar and
    // the Inbox.
    const events = golden('codex-command');
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(events.slice(0, upto + 1));
    const turn = events[upto].payload.turn_id;
    const files = calls(golden('codex-multi-file-edit'), 'apply_patch')
      .map((f) => Object.assign({}, f, { turn_id: turn, status: 'waiting', completed_at: null }));
    const req = { request_id: 'request:codex:t:patch-big', item_id: files[0].item_id, turn_id: turn, kind: 'file_change',
      status: 'pending', response_capability: { type: 'live', supports_feedback: false }, created_at: '2026-12-22T03:47:02.000Z',
      tool_name: 'apply_patch', offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'] };
    snapshot(T.stream(), { status: null, items: [], turns: [], tasks: [], has_more_before: false, snapshot_session_seq: seq,
      open_requests: [req], request_items: [{ item: files[1] }, { item: files[2] }], request_items_left_out: [files[0].item_id] });
    T.flushFrames();
    const card = T.$('#agent-log .agent-approval[data-request="' + req.request_id + '"]');
    const shown = (node) => [...node.querySelectorAll('.agent-request-file .agent-request-field')].map(reqField)
      .filter(([l]) => l === 'File').map(([, v]) => v);
    check('the card is drawn', !!card);
    eq('it counts every file', reqField(card.querySelector('.agent-request-body > .agent-request-field')),
      ['Files', '3, one approval for all of them']);
    eq('lists the ones it holds', shown(card), [ROOT + '/src/routes.ts', ROOT + '/src/slug.ts']);
    eq('and says the one it doesn\'t hold isn\'t shown', text(card.querySelector('.agent-request-missing')),
      '1 more file of this change isn’t shown.');
    eq('the bar counts it too', text(T.$('#agent-request-bar .agent-request-summary')), '3 files: src/routes.ts, src/slug.ts and 1 more');
    const inbox = T.doc.createElement('div');
    T.inboxApprovalBody(inbox, T.sessions[0], req, null, 'codex', new Map([files[1], files[2]].map((f) => [f.item_id, f])),
      new Set([files[0].item_id]));
    eq('and the Inbox', [shown(inbox), text(inbox.querySelector('.agent-request-missing'))],
      [[ROOT + '/src/routes.ts', ROOT + '/src/slug.ts'], '1 more file of this change isn’t shown.']);
    // A change to one file whose call didn't fit: the card says so, not blank.
    const solo = Object.assign({}, req, { request_id: 'request:codex:t:solo', item_id: 'item:codex:t:solo' });
    const one = T.agentRequestDetails(solo, null, 'codex', () => null, new Set([solo.item_id]));
    eq('a one-file change whose call didn\'t fit says so', text(one.querySelector('.agent-request-missing')), 'The change’s file isn’t shown.');
    // None of a change's calls held: the count says so.
    const none = T.agentRequestDetails(req, null, 'codex', () => null, new Set(files.map((f) => f.item_id)));
    eq('nor any of three', [reqField(none.querySelector('.agent-request-field')), text(none.querySelector('.agent-request-missing'))],
      [['Files', '3, one approval for all of them'], 'The change’s 3 files aren’t shown.']);
  }

  // -------------------------------------------------------------------------
  console.log('\nCapabilities gate the composer:');
  {
    const events = golden('codex-command');
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(withCapabilities(events.slice(0, upto + 1), { turns: { supports_active_steering: false } }));
    T.type('also run the linter');
    const send = T.doc.getElementById('agent-send');
    eq('without active steering, Send queues', send.getAttribute('aria-label'), 'Queue message');
    T.click(send);
    await settle();
    const sent = T.called('send').pop();
    eq('and the send is a queue', sent && sent.params.mode, 'queue');
  }
  {
    const events = golden('codex-command');
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(withCapabilities(events.slice(0, upto + 1),
      { turns: { supports_active_steering: false, supports_queued_messages: false } }));
    T.type('also run the linter');
    const send = T.doc.getElementById('agent-send');
    check('with neither, Steer is hidden mid-turn', send.hidden);
    check('Stop stays', !T.doc.getElementById('agent-stop').hidden);
    await T.sendAgentMessage({});
    await settle();
    eq('and nothing is sent until the turn ends', T.called('send').length, 0);
  }
  {
    const events = golden('codex-command');
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(events.slice(0, upto + 1));
    T.type('also run the linter');
    eq('with Codex\'s own capabilities it steers', T.doc.getElementById('agent-send').getAttribute('aria-label'), 'Steer message');
    check('and attaches images', !T.doc.getElementById('agent-attach').hidden);
    const T2 = await open(withCapabilities(events.slice(0, upto + 1), { input: { images_as_content_blocks: false } }));
    check('without images as content, no attach button', T2.doc.getElementById('agent-attach').hidden);
    const file = new T2.window.File([new Uint8Array([0x89, 0x50, 0x4e, 0x47])], 'shot.png', { type: 'image/png' });
    const paste = new T2.window.Event('paste', { bubbles: true, cancelable: true });
    Object.defineProperty(paste, 'clipboardData', { value: { files: [file], items: [] } });
    T2.doc.getElementById('agent-input').dispatchEvent(paste);
    await settle();
    check('and a pasted image isn\'t taken', !paste.defaultPrevented && T2.$('#agent-attachments').hidden);
  }
  {
    // Every other route follows the capabilities too (crow#1873 review): a
    // paste anywhere on the page, the attach sink itself, the queue's Send
    // now, and a component's buttons.
    const events = golden('codex-command');
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const pasteOnPage = (T) => {
      if (T.doc.activeElement && T.doc.activeElement.blur) T.doc.activeElement.blur();
      const file = new T.window.File([new Uint8Array([0x89, 0x50, 0x4e, 0x47])], 'shot.png', { type: 'image/png' });
      const paste = new T.window.Event('paste', { bubbles: true, cancelable: true });
      Object.defineProperty(paste, 'clipboardData', { value: { files: [file], items: [], types: ['Files'], getData: () => '' } });
      T.doc.body.dispatchEvent(paste);
      return { paste, file };
    };
    const T = await open(withCapabilities(events.slice(0, upto + 1), { input: { images_as_content_blocks: false } }));
    const page = pasteOnPage(T);
    await settle();
    check('a paste on the page attaches nothing without images',
      !page.paste.defaultPrevented && T.$('#agent-attachments').hidden && T.uploads.length === 0);
    await T.agentComposerAddFiles([page.file]);
    T.agentComposerRender();
    check('nor does the attach sink, whatever calls it', T.$('#agent-attachments').hidden && T.uploads.length === 0);
    const T2 = await open(events.slice(0, upto + 1));
    const page2 = pasteOnPage(T2);
    await settle();
    T2.agentComposerRender();
    check('with images, the same paste uploads and attaches',
      page2.paste.defaultPrevented && T2.uploads.length === 1 && !T2.$('#agent-attachments').hidden);
  }
  {
    const events = golden('codex-command');
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const s = events[0].session_id;
    const turn = events[upto].payload.turn_id;
    const component = ev(s, 'item.upserted', { item_id: 'item:codex:t:card#component', turn_id: turn, kind: 'component',
      status: 'completed', component: { key: 'lint', title: 'Lint', buttons: [
        { label: 'Fix', message: 'Fix the lint errors.' }, { label: 'Skip', message: 'Skip the lint errors.' }] } });
    const button = (T, label) => T.$$('#agent-log .agent-component-btn').find((b) => b.textContent === label);
    const queued = { paused: false, pause_reason: null, entries: [{ id: 'q1', text: 'also run the tests', attachments: [] }] };
    const withQueue = (T, q) => { T.sessions[0].agent_queue = q; T.agentComposerRender(); };

    const T = await open(withCapabilities(events.slice(0, upto + 1), { turns: { supports_active_steering: false } }));
    withQueue(T, queued);
    check('without active steering, no Send now mid-turn', !T.$('#agent-queue .agent-queue-send-now') && !!T.$('#agent-queue .agent-queue-edit'));
    withQueue(T, Object.assign({}, queued, { paused: true, pause_reason: 'stopped' }));
    check('nor Send next on a paused queue', !T.$('#agent-queue .agent-queue-send-next'));
    live(T.stream(), component);
    T.flushFrames();
    check('a component\'s hint offers no steer', /can't take a message mid-turn/.test(button(T, 'Fix').title) && !/to steer/.test(button(T, 'Fix').title));
    T.click(button(T, 'Fix'), { metaKey: true });
    await settle();
    eq('and ⌘-click queues', T.called('send').map((c) => c.params.mode), ['queue']);
    live(T.stream(), ev(s, 'turn.completed', { turn_id: turn, status: 'completed', duration_ms: 900,
      usage: { total_input_tokens: 10, output_tokens: 1 } }));
    T.agentComposerRender();
    check('between turns, Send next and Send now are back', !!T.$('#agent-queue .agent-queue-send-next')
      && (withQueue(T, queued), !!T.$('#agent-queue .agent-queue-send-now')));

    const T2 = await open(withCapabilities(events.slice(0, upto + 1),
      { turns: { supports_active_steering: false, supports_queued_messages: false } }));
    live(T2.stream(), component);
    T2.flushFrames();
    check('with neither, a component\'s buttons wait for the turn to end', button(T2, 'Fix').disabled
      && /once the turn ends/.test(button(T2, 'Fix').title));
    T2.click(button(T2, 'Skip'));
    await settle();
    eq('and a click sends nothing', T2.called('send').length, 0);

    const T3 = await open(events.slice(0, upto + 1));
    withQueue(T3, queued);
    check('with Codex\'s own capabilities, Send now shows mid-turn', !!T3.$('#agent-queue .agent-queue-send-now'));
    live(T3.stream(), component);
    T3.flushFrames();
    T3.click(button(T3, 'Fix'), { metaKey: true });
    T3.click(button(T3, 'Skip'));
    await settle();
    eq('and ⌘-click steers, a plain click queues', T3.called('send').map((c) => c.params.mode), ['steer', 'queue']);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe header: tokens and context, no cost chip:');
  {
    const events = golden('codex-command');
    const T = await open(events);
    const s = T.sessions[0];
    const usage = T.agentSessionUsage(s.id);
    check('Codex reports no cost', usage.noCost === true);
    const root = T.doc.createElement('div');
    T.renderSessionAnalyticsStrip(s, root);
    const chips = [...root.querySelectorAll('.score-chip')]
      .map((c) => [text(c.querySelector('.score-chip-label')), text(c.querySelector('.score-chip-value'))]);
    check('no Est. cost', !chips.some(([label]) => /Est\. cost/.test(label)));
    eq('Tokens (the turn\'s input and output) and Context (the last usage) instead', chips,
      [['Tokens', '19.1K'], ['Context', '7.0K / 258.4K']]);
    T.live = { [s.id]: { analytics: { totalCost: 1.5, totalTokens: 20000, toolCallCount: 2, activeTimeSeconds: 30 } } };
    const root2 = T.doc.createElement('div');
    T.renderSessionAnalyticsStrip(s, root2);
    check('with analytics too, still no cost', ![...root2.querySelectorAll('.score-chip')].some((c) => /Est\. cost/.test(c.textContent)));
  }
  {
    // A Claude session that reports its cost keeps the chip.
    const events = golden('command-output');
    const T = load(events[0].session_id, { agent_kind: 'claude-code', runtime_switchable: true });
    await T.selectSession(events[0].session_id);
    await settle();
    replay(T.stream(), events);
    T.flushFrames();
    const s = T.sessions[0];
    T.live = { [s.id]: { analytics: { totalCost: 0.04, totalTokens: 29750, toolCallCount: 2, activeTimeSeconds: 8 } } };
    const root = T.doc.createElement('div');
    T.renderSessionAnalyticsStrip(s, root);
    check('Claude\'s turns carry cost_usd, so Est. cost stays', /Est\. cost/.test(text(root)));
    eq('and its view knows its harness', T.agentView.harness, 'claude');
  }
  {
    // A Claude session resumed from the terminal: its live turns can carry
    // no cost (the runner leaves it out of a resumed query's first result),
    // and it keeps its chip all the same (crow#1873 review).
    const events = golden('command-output').map((e) => (e.type === 'turn.completed'
      ? Object.assign({}, e, { payload: Object.assign({}, e.payload, { cost_usd: undefined }) }) : e));
    check('the replay\'s turns carry no cost', events.every((e) => e.type !== 'turn.completed' || e.payload.cost_usd === undefined));
    const T = load(events[0].session_id, { agent_kind: 'claude-code', runtime_switchable: true });
    await T.selectSession(events[0].session_id);
    await settle();
    replay(T.stream(), events);
    T.flushFrames();
    const s = T.sessions[0];
    T.live = { [s.id]: { analytics: { totalCost: 12.34, totalTokens: 29750, toolCallCount: 2, activeTimeSeconds: 8 } } };
    const root = T.doc.createElement('div');
    T.renderSessionAnalyticsStrip(s, root);
    check('a resumed Claude session keeps Est. cost', /Est\. cost\s*\$12\.34/.test(text(root)));
    // The same from a snapshot whose turns carry none.
    snapshot(T.stream(), { items: [], turns: [{ turn_id: 'turn:claude:r1', status: 'completed', ordinal: 1,
      usage: { total_input_tokens: 900, output_tokens: 10 }, duration_ms: 500 }], open_requests: [], tasks: [],
    has_more_before: true, before_ordinal: 9, snapshot_session_seq: 99, thread_id: 'main',
    status: { harness: 'claude' }, usage_total: { tokens: 29750 } });
    const root2 = T.doc.createElement('div');
    T.renderSessionAnalyticsStrip(s, root2);
    check('and from a snapshot', /Est\. cost\s*\$12\.34/.test(text(root2)));
  }
  {
    // Opened, before its view has synced: the session row says Codex, so no
    // Est. cost for a moment either; a Claude session keeps its chip
    // (crow#1873 review).
    const events = golden('codex-command');
    const T = load(events[0].session_id);
    await T.selectSession(events[0].session_id);
    await settle();
    const s = T.sessions[0];
    check('the view hasn\'t synced yet', T.agentSessionUsage(s.id) === null);
    T.live = { [s.id]: { analytics: { totalCost: 1.5, totalTokens: 20000, toolCallCount: 2, activeTimeSeconds: 30 } } };
    const root = T.doc.createElement('div');
    T.renderSessionAnalyticsStrip(s, root);
    check('no Est. cost before sync either', !/Est\. cost/.test(text(root)) && /Tokens\s*20\.0K/.test(text(root)));
    T.live = {};
    const bare = T.doc.createElement('div');
    T.renderSessionAnalyticsStrip(s, bare);
    eq('with no analytics and nothing synced, no strip', bare.children.length, 0);
    const C = load(events[0].session_id, { agent_kind: 'claude-code' });
    await C.selectSession(events[0].session_id);
    await settle();
    C.live = { [s.id]: { analytics: { totalCost: 1.5, totalTokens: 20000, toolCallCount: 2, activeTimeSeconds: 30 } } };
    const claude = C.doc.createElement('div');
    C.renderSessionAnalyticsStrip(C.sessions[0], claude);
    check('a Claude session keeps Est. cost before sync', /Est\. cost\s*\$1\.50/.test(text(claude)));
  }
  {
    // A Codex session in its first turn, before any turn ended: never a
    // cost chip, though analytics has a figure.
    const events = golden('codex-command');
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(events.slice(0, upto + 1));
    const s = T.sessions[0];
    T.live = { [s.id]: { analytics: { totalCost: 0, totalTokens: 0, toolCallCount: 0, activeTimeSeconds: 2 } } };
    const root = T.doc.createElement('div');
    T.renderSessionAnalyticsStrip(s, root);
    check('a Codex session\'s first turn shows no Est. cost', !/Est\. cost/.test(text(root)) && /Tokens/.test(text(root)));
  }
  {
    // A long session opens on its newest page: Tokens is the session's
    // total, whatever page is loaded (crow#1873 review).
    const id = 'C0DEC0DE-0000-4000-8000-000000001873';
    const turnRow = (n, input, output) => ({ turn_id: 'turn:codex:' + n, status: 'completed', ordinal: n,
      user_item_id: null, usage: { total_input_tokens: input, output_tokens: output }, duration_ms: 900 });
    const itemRow = (n) => ({ item: { item_id: 'item:codex:' + n, turn_id: 'turn:codex:' + n, kind: 'assistant_message',
      status: 'completed', text: 'Reply ' + n }, ordinal: n, updated_session_seq: n });
    const newest = (total) => Object.assign({ items: [itemRow(3)], turns: [turnRow(3, 3000, 300)], open_requests: [], tasks: [],
      has_more_before: true, before_ordinal: 3, snapshot_session_seq: 30, thread_id: 'main', status: { harness: 'codex' } },
    total ? { usage_total: total } : {});
    const older = { items: [itemRow(1), itemRow(2)], turns: [turnRow(1, 1000, 100), turnRow(2, 2000, 200)], open_requests: [],
      tasks: [], has_more_before: false, before_ordinal: null, snapshot_session_seq: 31, thread_id: 'main' };
    const tokensChip = (T) => {
      const root = T.doc.createElement('div');
      T.renderSessionAnalyticsStrip(T.sessions[0], root);
      const chip = [...root.querySelectorAll('.score-chip')].find((c) => /Tokens/.test(c.textContent));
      return chip ? text(chip.querySelector('.score-chip-value')) : null;
    };

    const T = load(id);
    T.server['get-agent-snapshot'] = () => older;
    await T.selectSession(id);
    await settle();
    snapshot(T.stream(), newest({ tokens: 6600 }));
    eq('a page of the newest turn reads the session\'s total', T.agentSessionUsage(id).tokens, 6600);
    eq('and the header shows it', tokensChip(T), '6.6K');
    live(T.stream(), ev(id, 'turn.started', { turn_id: 'turn:codex:4', status: 'running' }));
    live(T.stream(), ev(id, 'turn.completed', { turn_id: 'turn:codex:4', status: 'completed', duration_ms: 800,
      usage: { total_input_tokens: 4000, output_tokens: 400 } }));
    eq('a turn that completes live adds what it used', T.agentSessionUsage(id).tokens, 11000);
    T.flushFrames();
    await settle();
    eq('paging back fetched the older turns', T.called('get-agent-snapshot').length, 1);
    check('and holds them', T.agentView.turns.has('turn:codex:1'));
    eq('which the total already counts', T.agentSessionUsage(id).tokens, 11000);
    snapshot(T.stream(), Object.assign(newest({ tokens: 11000 }),
      { items: [itemRow(4)], turns: [turnRow(4, 4000, 400)], snapshot_session_seq: 40 }));
    eq('a later snapshot\'s total replaces it', T.agentSessionUsage(id).tokens, 11000);

    // A crowd that sends no total: the turns held are part of the session,
    // so no Tokens chip, until the whole conversation is loaded.
    const T2 = load(id);
    T2.server['get-agent-snapshot'] = () => older;
    await T2.selectSession(id);
    await settle();
    snapshot(T2.stream(), newest(null));
    eq('without a total, a page\'s sum isn\'t presented as one', [T2.agentSessionUsage(id).tokens, tokensChip(T2)], [null, null]);
    T2.flushFrames();
    await settle();
    eq('once every page is loaded, it is the sum', [T2.agentSessionUsage(id).tokens, tokensChip(T2)], [6600, '6.6K']);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe runtime pill:');
  {
    const T = load('s');
    T.uiConfig.sdkRuntimeEnabled = true;
    const row = (patch) => Object.assign({ id: 's', kind: 'work', agent_kind: 'codex', agent_runtime: 'terminal' }, patch);
    check('a harness crowd can\'t switch has no pill', !T.runtimeSwitchOffered(row({ runtime_switchable: false })));
    check('one it can has the pill, Codex included (crow#1874)', T.runtimeSwitchOffered(row({ runtime_switchable: true })));
    check('an older crowd: Claude Code only', T.runtimeSwitchOffered(row({ agent_kind: 'claude-code' }))
      && !T.runtimeSwitchOffered(row({})));
    check('never a job', !T.runtimeSwitchOffered(row({ kind: 'job', runtime_switchable: true })));
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
