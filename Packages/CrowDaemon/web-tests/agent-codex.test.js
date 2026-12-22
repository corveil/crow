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
//   - codex-subagent, codex-plan-update: the subagent row, `wait` on the
//     generic row, the task list;
//   - approval cards built from the request's kind and the item it is about
//     (contract-shaped Codex requests, until crow#1871's goldens): a command
//     with its directory, a file change with its diff, an MCP server request,
//     a permission as JSON, no plan card, and no decline-with-feedback when
//     the request takes none;
//   - capabilities: Steer hidden (Queue) without active steering, no Send
//     mid-turn with neither, no attach button without images; and every
//     other route the same: a paste anywhere on the page, the attach sink,
//     Send now and Send next, a component's buttons;
//   - the header: Tokens and Context, never "Est. cost", for Codex from its
//     first turn; Claude keeps the chip when its turns carry no cost;
//     Tokens is the session's total (`usage_total`), whatever page is
//     loaded, and no partial sum without one;
//   - a change to several files: the card, the bar and the Inbox list
//     every file one approval covers; an MCP tool's request names its
//     server and lists what it asks;
//   - one item read for two harnesses keeps a diff for each;
//   - the runtime pill follows crowd's `runtime_switchable`.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  sendAgentMessage: (o) => sendAgentMessage(o),
  agentComposerRender: () => agentComposerRender(),
  agentRequestTitle: (r, i, h) => agentRequestTitle(r, i, h),
  agentRequestDetails: (r, i, h, l) => agentRequestDetails(r, i, h, l),
  inboxApprovalBody: (c, s, r, i, h, items) => inboxApprovalBody(c, s, r, i, h, items),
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
  console.log('\nApproval cards, by request kind:');
  {
    const events = golden('codex-command');
    const s = events[0].session_id;
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(events.slice(0, upto + 1));
    const turn = events[upto].payload.turn_id;
    const cmd = { item_id: 'item:codex:t:exec-ask', turn_id: turn, kind: 'tool_call', status: 'waiting',
      started_at: '2026-12-22T03:47:00.000Z', tool_name: 'shell', tool_kind: 'command',
      input: { command: 'curl -sS https://registry.npmjs.org/express', cwd: ROOT } };
    const req = { request_id: 'request:codex:t:1', item_id: cmd.item_id, turn_id: turn, kind: 'command', status: 'pending',
      response_capability: { type: 'live', supports_feedback: false }, created_at: '2026-12-22T03:47:00.000Z',
      tool_name: 'shell', reason: 'Network access is outside the sandbox', offered_decisions: ['accept', 'decline', 'cancel'] };
    live(T.stream(), ev(s, 'item.upserted', cmd));
    live(T.stream(), ev(s, 'request.opened', req));
    T.flushFrames();
    const card = T.$('#agent-log .agent-approval');
    eq('a command request is a Command approval', text(card.querySelector('.agent-request-title')), 'Command approval');
    eq('with the command', text(card.querySelector('.agent-request-code')), 'curl -sS https://registry.npmjs.org/express');
    eq('its directory', [...card.querySelectorAll('.agent-request-field')].map(reqField), [['Directory', ROOT]]);
    eq('and why Codex asks', text(card.querySelector('.agent-request-reason')), 'Network access is outside the sandbox');
    eq('no Always allow when it isn\'t offered', [...card.querySelectorAll('[data-decision]')].map((b) => b.dataset.decision),
      ['menu', 'cancel', 'decline', 'accept']);
    eq('the bar summarizes the command', text(T.$('#agent-request-bar .agent-request-summary')),
      'curl -sS https://registry.npmjs.org/express');
    // No feedback: the composer keeps sending messages (queued, with the request open).
    eq('no decline-with-feedback when the request takes none', T.doc.getElementById('agent-input').placeholder, 'Message the agent…');
    T.type('use the cached copy');
    eq('Send queues instead of declining', T.doc.getElementById('agent-send').textContent, 'Queue');

    const [, routes] = calls(golden('codex-multi-file-edit'), 'apply_patch');
    const patch = Object.assign({}, routes, { item_id: 'item:codex:t:patch-ask', turn_id: turn, status: 'waiting' });
    const fileReq = { request_id: 'request:codex:t:2', item_id: patch.item_id, turn_id: turn, kind: 'file_change', status: 'pending',
      response_capability: { type: 'live', supports_feedback: true }, created_at: '2026-12-22T03:47:01.000Z', tool_name: 'apply_patch',
      offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'] };
    live(T.stream(), ev(s, 'item.upserted', patch));
    live(T.stream(), ev(s, 'request.opened', fileReq));
    T.flushFrames();
    const fcard = T.$('#agent-log .agent-approval[data-request="request:codex:t:2"]');
    eq('a file change request is a File change approval', text(fcard.querySelector('.agent-request-title')), 'File change approval');
    eq('with its file', reqField(fcard.querySelector('.agent-request-field')), ['File', ROOT + '/src/routes.ts']);
    check('and its diff', fcard.querySelectorAll('.agent-diff-line.add').length === 1 && fcard.querySelectorAll('.agent-diff-line.del').length === 2);
    check('Always allow where it is offered', !!fcard.querySelector('[data-decision="accept_for_session"]'));

    const h = 'codex';
    const t = (r, i) => T.agentRequestTitle(r, i, h);
    eq('an MCP elicitation', t({ kind: 'mcp_elicitation', tool_name: 'linear' }), 'MCP server request');
    const el = T.agentRequestDetails({ kind: 'mcp_elicitation', tool_name: 'linear', reason: 'Pick a team' }, null, h);
    eq('names the server and its message', [reqField(el.querySelector('.agent-request-field')), text(el.querySelector('.agent-request-reason'))],
      [['Server', 'linear'], 'Pick a team']);
    // As #1900 sends one: the MCP tool's name, and what the server asks.
    const asks = T.agentRequestDetails({ kind: 'mcp_elicitation', tool_name: 'mcp__linear__pick_team', reason: 'Pick a team',
      questions: [{ id: 'team', header: 'Team', question: 'Which team?', multi_select: false,
        options: [{ label: 'Platform' }, { label: 'Web' }, { label: 'Mobile' }] }] }, null, h);
    eq('an MCP tool\'s request names its server, and lists what it asks', [...asks.querySelectorAll('.agent-request-field')].map(reqField),
      [['Server', 'linear'], ['Team', 'Platform, Web, Mobile']]);
    const perm = T.agentRequestDetails({ kind: 'permission', tool_name: 'request_permissions' },
      { kind: 'tool_call', tool_name: 'request_permissions', tool_kind: 'other', input: { network: true } }, h);
    eq('a permission shows its input as JSON', JSON.parse(perm.querySelector('.agent-request-code').textContent), { network: true });
    eq('and is a Tool approval', t({ kind: 'permission', tool_name: 'request_permissions' }), 'Tool approval');
    eq('a permission about a command reads by the item\'s kind', t({ kind: 'permission', tool_name: 'shell' }, cmd), 'Command approval');
    eq('Codex has no plan card, whatever the tool is called', t({ kind: 'permission', tool_name: 'ExitPlanMode' }), 'Tool approval');
    eq('Claude\'s still does', T.agentRequestTitle({ kind: 'permission', tool_name: 'ExitPlanMode' }, null, 'claude'), 'Plan approval');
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
  }

  // -------------------------------------------------------------------------
  console.log('\nCapabilities gate the composer:');
  {
    const events = golden('codex-command');
    const upto = events.findIndex((e) => e.type === 'turn.started');
    const T = await open(withCapabilities(events.slice(0, upto + 1), { turns: { supports_active_steering: false } }));
    T.type('also run the linter');
    const send = T.doc.getElementById('agent-send');
    eq('without active steering, Send queues', [send.textContent, send.getAttribute('aria-label')], ['Queue', 'Queue message']);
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
    eq('with Codex\'s own capabilities it steers', T.doc.getElementById('agent-send').textContent, 'Steer');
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
