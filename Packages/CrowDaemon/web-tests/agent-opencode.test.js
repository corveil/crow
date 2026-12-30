const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#2037: the SDK view draws an OpenCode session as it does a Codex one.
// Runs the real client scripts under jsdom with a fake `subscribeAgentEvents`
// and a stubbed rpc, and replays the OpenCode runner's goldens (crow#2036,
// Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/opencode-*.json,
// recorded from a real OpenCode):
//   - commands, with their exit code and output, a background one, and their
//     approval cards;
//   - edits, a new file and a patch of several files, with their diffs;
//   - reads, searches and MCP calls;
//   - subagents and questions;
//   - the controls: Steer shows (its capabilities have it), a set without it
//     hides it, and there is no Tasks panel.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  agentTypedToolKind: (i, h) => agentTypedToolKind(i, h),
  agentFileDiff: (i, h) => agentFileDiff(i, h),
  agentHarnessForSession: (id) => agentHarnessForSession(id),
  agentHarnessReportsNoCost: (id) => agentHarnessReportsNoCost(id),
  agentToolRow(item) { return agentToolRenderers.file_change.body(item, { harness: 'opencode', key: 'k' }); },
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
const ROOT = '/Users/jane/project';
const row = (id) => ({ id, name: 'opencode-one', status: 'active', kind: 'work',
  agent_kind: 'opencode', agent_runtime: 'sdk', worktree_path: ROOT, runtime_switchable: false,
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
  T.setRpc(async (method) => {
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
  console.log('Commands (opencode-command.json, opencode-background-command.json):');
  {
    const events = golden('opencode-command');
    const T = await open(later(events));
    eq('the view knows the harness', T.agentView.harness, 'opencode');
    const [cmd] = calls(events, 'shell');
    const r = T.row(cmd);
    check('`shell` draws the typed command row', !!r && r.dataset.tool === 'command');
    eq('a nonzero exit reads Failed', summary(r), cmd.input.command.replace(/\s+/g, ' ') + ' Failed');
    eq('with its exit code', fields(r), [['Exit code', '1']]);
    check('and its output', /2 passed\s+1 failed/.test(text(r.querySelector('.agent-output'))));

    const bgEvents = golden('opencode-background-command');
    const [bg] = calls(bgEvents, 'shell');
    const at = bgEvents.findIndex((e) => e.type === 'request.resolved');
    const during = await open(later(bgEvents.slice(0, at + 1)));
    check('a background command says so while it runs', /Running in background/.test(text(during.row(bg))));
    const after = await open(later(bgEvents));
    check('and how it ended, with its output', /Completed/.test(summary(after.row(bg))) && /built/.test(text(after.row(bg))));
  }

  console.log('\nFile changes (opencode-file-changes.json, opencode-patch.json):');
  {
    const events = golden('opencode-file-changes');
    const T = await open(later(events));
    const [edit] = calls(events, 'edit');
    const [write] = calls(events, 'write');
    eq('an edit reads Edited, relative to the worktree', summary(T.row(edit)), 'Edited src/slug.ts +1 −1');
    check('with its hunk from the result', /^@@ -1,\d+ \+1,\d+ @@$/.test(text(T.row(edit).querySelector('.agent-diff-hunk'))));
    check('a declined new file reads Create, with what it would have held', /^Create CHANGELOG\.md/.test(summary(T.row(write)))
      && T.row(write).querySelectorAll('.agent-diff-line.add').length === 3);

    const patch = golden('opencode-patch');
    const P = await open(later(patch));
    const [readme, notes] = calls(patch, 'patch');
    check('a patch draws a row per file', /^Edited README\.md \+/.test(summary(P.row(readme))));
    check('a deleted one reads Deleted', /^Deleted NOTES\.old −2$/.test(summary(P.row(notes))));
    eq('the group adds the files up', /Edited 2 files/.test(text(P.$('#agent-log .agent-fold'))), true);

    // No result: the edit asked for is in the input.
    const asked = T.agentFileDiff({ ...edit, result: undefined, status: 'failed' }, 'opencode');
    eq('an edit with no result shows the edit it asked for', [asked.from, asked.removed, asked.added], ['input', 1, 1]);
    const writing = { kind: 'tool_call', tool_name: 'write', tool_kind: 'file_change', status: 'running',
      input: { file_path: ROOT + '/a.txt', kind: 'update', content: 'one\ntwo\n' } };
    const w = T.agentFileDiff(writing, 'opencode');
    eq('a write still running doesn\'t claim to know whether the file is new', [w.change, w.added], ['write', 2]);
    // OpenCode reports no diff for a write over an existing file.
    const over = { ...writing, status: 'completed',
      result: { type: 'file_change', change: 'update', file_path: ROOT + '/a.txt', hunks: [], diff_unavailable: true } };
    eq('a write over a file has no diff', T.agentFileDiff(over, 'opencode').unavailable, true);
    eq('and says why', text(T.agentToolRow(over)), 'No diff: OpenCode reports none when it writes over a file.');
  }

  console.log('\nReads, searches and MCP (opencode-file-reads.json, opencode-mcp-call.json):');
  {
    const events = golden('opencode-file-reads');
    const T = await open(events);
    const [readme, , outside] = calls(events, 'read');
    eq('a read', summary(T.row(readme)), 'Read README.md');
    eq('a grep, with where it looked', summary(T.row(calls(events, 'grep')[0])), 'Searched for TODO in src');
    eq('a glob', summary(T.row(calls(events, 'glob')[0])), 'Found files matching **/*.ts');
    check('a declined read says so', /Declined/.test(text(T.row(outside))));
    eq('every read and search is a file_read row', calls(events).map((i) => T.agentTypedToolKind(i, 'opencode')),
      calls(events).map(() => 'file_read'));
    const mcp = golden('opencode-mcp-call');
    const M = await open(later(mcp));
    eq('"server · tool"', summary(M.row(calls(mcp, 'mcp__linear__get_issue')[0])), 'linear · get_issue');
  }

  console.log('\nSubagents and questions (opencode-subagent.json, opencode-question.json):');
  {
    const events = golden('opencode-subagent');
    const T = await open(events);
    const [sub] = calls(events, 'subagent');
    const r = T.row(sub);
    check('`subagent` is a subagent row', !!r && (r.classList.contains('agent-subagent') || !!r.querySelector('.agent-subagent')
      || !!r.closest('.agent-subagent')));
    check('named by its description', /Count the TODOs/.test(text(r)));
    const [grep] = calls(events, 'grep');
    check('its own calls stay out of the main log', !T.row(grep));
    const q = golden('opencode-question');
    const Q = await open(upToRequest(q, 0));
    check('a question opens its panel', /Where should the slugs be kept\?/.test(text(Q.doc.getElementById('detail'))));
  }

  console.log('\nApproval cards (opencode-command-approval.json, -file-changes.json, -file-reads.json):');
  {
    const events = golden('opencode-command-approval');
    const T = await open(upToRequest(events, 0));
    const req = requestsOf(events)[0];
    const card = cardOf(T, req);
    eq('a command approval', text(card.querySelector('.agent-request-title')), 'Command approval');
    eq('leads with the command', text(card.querySelector('.agent-request-code')), 'ls src');
    eq('and says what Always allow would allow, without the command again', text(card.querySelector('.agent-request-reason')),
      'For the session, it would allow commands like ls *.');
    check('Always allow is offered', !!card.querySelector('[data-decision="accept_for_session"]'));

    const files = golden('opencode-file-changes');
    const F = await open(upToRequest(files, 0));
    const fcard = cardOf(F, requestsOf(files)[0]);
    eq('a file change approval', text(fcard.querySelector('.agent-request-title')), 'File change approval');
    eq('names the file', reqFields(fcard)[0], ['File', ROOT + '/src/slug.ts']);
    check('with its diff', fcard.querySelectorAll('.agent-diff-line').length > 0);
    check('and doesn\'t call a file in the project outside it', !/Outside the allowed folders/.test(text(fcard)));

    const reads = golden('opencode-file-reads');
    const R = await open(upToRequest(reads, 0));
    const rcard = cardOf(R, requestsOf(reads)[0]);
    check('a read approval names the file', /\.env/.test(text(rcard)));
    const O = await open(upToRequest(reads, 1));
    eq('a read outside the project says where', reqFields(cardOf(O, requestsOf(reads)[1])),
      [['File', '/Users/jane/outside.txt'], ['Outside the allowed folders', '/Users/jane']]);
  }

  console.log('\nControls:');
  {
    const events = golden('opencode-steer');
    const running = events.slice(0, events.findIndex((e) => e.type === 'request.resolved') + 1);
    const send = async (evs) => {
      const T = await open(evs);
      const input = T.doc.getElementById('agent-input');
      input.value = 'also check the docs';
      input.dispatchEvent(new T.doc.defaultView.Event('input', { bubbles: true }));
      return T.doc.getElementById('agent-send').getAttribute('aria-label');
    };
    eq('it can steer: Send says so mid-turn', await send(running), 'Steer message');
    eq('a set without steering hides it', await send(running.map((e) => {
      if (e.type !== 'session.started') return e;
      const capabilities = JSON.parse(JSON.stringify(e.payload.capabilities));
      capabilities.turns.supports_active_steering = false;
      return { ...e, payload: { ...e.payload, capabilities } };
    })), 'Queue message');
    const T = await open(golden('opencode-command'));
    check('no Tasks panel', !T.$('#agent-tasks') || T.$('#agent-tasks').hidden);
    const other = load('a0000000-0000-4000-8000-000000000001');
    eq('a session not open is placed by its agent', other.agentHarnessForSession('a0000000-0000-4000-8000-000000000001'), 'opencode');
    check('its cost shows: OpenCode reports one', !other.agentHarnessReportsNoCost('a0000000-0000-4000-8000-000000000001'));
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
