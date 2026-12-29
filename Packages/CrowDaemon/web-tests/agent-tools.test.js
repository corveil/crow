const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1628: typed tool rows and the Tasks panel in the SDK session view
// (agent-tools.js). Runs the real client scripts under jsdom with a fake
// `subscribeAgentEvents`, and replays #1613's golden scenarios
// (Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/) through it:
//   - file-changes: an Edit with a structured patch (path relative to the
//     worktree, +N −M, hunk header, line numbers, + and − lines), a Write that
//     creates a file (every line added, from /dev/null), a MultiEdit diffed
//     from its input, a NotebookEdit, and their group's "Edited 4 files +8 −5";
//   - command-output: stdout then stderr with ANSI stripped, the description,
//     a failed `false`; plus a running command's timer, a stopped one, and a
//     1,000-line output behind "Show all";
//   - task-progress: the Tasks panel at "2/5 · Writing the tests", its list,
//     "All done", a reload from a snapshot, and no task list in the timeline;
//   - web-tools: links only for http(s), a `javascript:` URL as text, and
//     WebFetch's URL and prompt;
//   - file-reads: one-line Read, Grep, Glob and LS rows that expand to the
//     result;
//   - mcp-tool: "server · tool", arguments as JSON, and "[image]";
//   - a diff over 400 lines, a declined edit's proposed diff, tool data that
//     is never parsed as HTML, and tools that keep the generic row.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  refreshSessions: () => refreshSessions(),
  agentBuildTimeline: (m) => agentBuildTimeline(m),
  agentTypedToolKind: (i) => agentTypedToolKind(i),
  agentFileDiff: (i) => agentFileDiff(i),
  agentDiffLines: (a, b) => agentDiffLines(a, b),
  agentCommandOutput: (i) => agentCommandOutput(i),
  agentStripAnsi: (t) => agentStripAnsi(t),
  agentCleanOutput: (t) => agentCleanOutput(t),
  agentTasksSummary: (l) => agentTasksSummary(l),
  agentRelPath: (p, r) => agentRelPath(p, r),
  agentDiffNode: (d, c) => agentDiffNode(d, c),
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
      <div id="detail-empty"><div class="empty-msg">Select a session</div></div>
    </main>
  </div>
  <div id="statusbar"></div>
  <div id="session-switcher" hidden></div>
</body></html>`;

// The golden scenarios ran in this worktree.
const ROOT = '/Users/operator/Dev/Crow/crow-1613-adr-runtime-contract';
const SDK = { id: 'sess-sdk', name: 'sdk-one', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: ROOT };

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

function load() {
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
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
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
  T.intervals = intervals;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  T.setNow = (ms) => vm.runInContext('Date.now = () => ' + ms, ctx);
  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = { sessionId, handlers, items: new Map(), awaiting: true, closed: false,
      unsubscribe() { stream.closed = true; } };
    T.streams.push(stream);
    return stream;
  });
  T.setRpc(async (method) => {
    if (method === 'list-sessions') return { sessions: [SDK] };
    if (method === 'list-terminals') return { terminals: [] };
    return {};
  });
  T.sessions = [SDK];
  T.sessionsLoaded = true;
  T.stream = () => T.streams[T.streams.length - 1];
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

async function open(events) {
  const T = load();
  await T.selectSession(SDK.id);
  await settle();
  if (events) replay(T.stream(), events);
  T.flushFrames();
  return T;
}

const log = (T) => T.doc.getElementById('agent-log');
// The row of a tool call, by its tool use id.
const row = (T, toolUseId) => log(T).querySelector('[data-item-id="item:claude:' + toolUseId + '"]');
const text = (node) => (node ? node.textContent.replace(/\s+/g, ' ').trim() : null);
const summary = (node) => node && node.querySelector('.agent-row-summary');
const lines = (node, kind) => [...node.querySelectorAll('.agent-diff-line' + (kind ? '.' + kind : ''))];
const lineText = (l) => [...l.children].map((c) => c.textContent);

const ESC = String.fromCharCode(27);
let seq = 0;
const upsert = (item) => ({ type: 'item.upserted', session_seq: ++seq, payload: item });
const tool = (id, name, input, extra) => Object.assign({ item_id: 'item:claude:' + id, turn_id: 'turn:x', kind: 'tool_call',
  status: 'completed', tool_name: name, input }, extra || {});

(async () => {
  // -------------------------------------------------------------------------
  console.log('File changes (file-changes.json):');
  {
    const T = await open(golden('file-changes'));
    const edit = row(T, 'toolu_01EditFlag2');
    check('the Edit draws a typed file-change row', !!edit && edit.dataset.tool === 'file_change' && edit.tagName === 'DETAILS');
    eq('it reads Edited, the path relative to the worktree, +N −M', text(summary(edit)),
      'Edited Packages/CrowCore/Sources/CrowCore/Models/AppConfig.swift +2 −1');
    eq('the counts are colored apart', [text(edit.querySelector('.agent-diffstat-add')), text(edit.querySelector('.agent-diffstat-del'))], ['+2', '−1']);
    const diff = edit.querySelector('.agent-diff');
    check('expanded, it shows a unified diff', !!diff);
    eq('with the hunk header from the structured patch', text(diff.querySelector('.agent-diff-hunk')), '@@ -38,5 +38,6 @@');
    eq('one removed line, with its old line number', lines(diff, 'del').map(lineText),
      [['41', '', '-', '    public var agentSDKEnabled: Bool']]);
    eq('two added lines, with their new line numbers', lines(diff, 'add').map(lineText), [
      ['', '41', '+', '    public var sdkRuntimeEnabled: Bool'], ['', '42', '+', '    public var sdkRuntimeDefault: Bool = false']]);
    eq('context lines carry both numbers', lineText(lines(diff, 'ctx')[0]), ['38', '38', ' ', '    // line 38']);
    eq('the last context line', lineText(lines(diff, 'ctx').pop()), ['42', '43', ' ', '    public var skin: String']);

    const write = row(T, 'toolu_01WriteNotes1');
    eq('a Write that created a file reads Created', text(summary(write)), 'Created notes.txt +3');
    const wdiff = write.querySelector('.agent-diff');
    eq('its patch starts from /dev/null', text(wdiff.querySelector('.agent-diff-hunk')), '@@ -0,0 +1,3 @@');
    eq('every line is added', lines(wdiff).map((l) => l.className), ['agent-diff-line add', 'agent-diff-line add', 'agent-diff-line add']);
    eq('with its text', lines(wdiff).map((l) => l.querySelector('.agent-diff-text').textContent), ['alpha', 'beta', 'gamma']);

    const multi = row(T, 'toolu_01MultiEditToml3');
    eq('a MultiEdit with no structured result is diffed from its input', text(summary(multi)), 'Edited config/crow.toml +2 −3');
    const mdiff = multi.querySelector('.agent-diff');
    eq('one hunk per edit, without line numbers', [...mdiff.querySelectorAll('.agent-diff-hunk')].map(text),
      ['@@ edit 1 of 2 @@', '@@ edit 2 of 2 @@']);
    eq('removed then added lines', lines(mdiff).map((l) => l.querySelector('.agent-diff-sign').textContent + l.querySelector('.agent-diff-text').textContent),
      ['-timeout = 30', '+timeout = 60', '-retries = 1', '-verbose = true', '+retries = 3']);
    check('and blank line numbers', lines(mdiff).every((l) => l.querySelector('.agent-diff-ln').textContent === ''));

    const nb = row(T, 'toolu_01NotebookCell4');
    eq('a NotebookEdit diffs the cell before and after', text(summary(nb)), 'Edited notebooks/usage.ipynb +1 −1');
    eq('its changed line', lines(nb.querySelector('.agent-diff'), 'add').map((l) => l.querySelector('.agent-diff-text').textContent), ['df.describe()']);

    // The turn is over: its work folds, and the four edits are one group.
    const group = log(T).querySelector('.agent-group');
    eq('a group of file changes reads "Edited 4 files +8 −5"', text(group.querySelector('summary').querySelector('.agent-row-label'))
      + ' ' + text(group.querySelector('summary > .agent-diffstat')), 'Edited 4 files +8 −5');
    check('the diff renderer is a function others can call', typeof T.agentDiffNode === 'function');
  }

  // -------------------------------------------------------------------------
  console.log('\nCommands (command-output.json):');
  {
    const T = await open(golden('command-output'));
    const build = row(T, 'toolu_01BuildCli1');
    check('Bash draws a typed command row', build && build.dataset.tool === 'command');
    eq('the header shows the first line of the command, in monospace', build.querySelector('summary .agent-tool-target').textContent, 'swift build \\');
    check('it is a <code>', build.querySelector('summary .agent-tool-target').tagName === 'CODE');
    eq('and the description', text(build.querySelector('summary .agent-tool-meta')), 'Build the crow CLI');
    eq('expanded, the whole command', build.querySelector('pre.agent-cmd').textContent, 'swift build \\\n  --product crow');
    const out = build.querySelector('pre.agent-output');
    eq('the output is stdout, a newline, then stderr, ANSI stripped', out.textContent,
      'Compiling CrowCLI main.swift\nBuild complete! (4.21s)\nwarning: \'launch\' is deprecated');
    check('no escape character is left', !out.textContent.includes(ESC));
    check('a finished command has no chip', !build.querySelector('.agent-chip'));
    const fail = row(T, 'toolu_01RunFalse2');
    check('a failed command is marked failed', fail.classList.contains('state-failed') && text(fail.querySelector('.agent-chip')) === 'Failed');
    eq('its output is the result text', fail.querySelector('pre.agent-output').textContent, 'Exit code 1');
    check('in the error color', fail.querySelector('pre.agent-output').classList.contains('error'));
    eq('the group reads its summary', text(log(T).querySelector('.agent-group summary .agent-row-label')), 'Ran 2 commands');
  }

  {
    const T = await open([]);
    const stream = T.stream();
    const now = Date.parse('2026-12-08T19:00:00.000Z');
    T.setNow(now);
    live(stream, { type: 'turn.started', session_seq: ++seq, at: '2026-12-08T18:59:00.000Z', payload: { turn_id: 'turn:x', status: 'running' } });
    live(stream, upsert(tool('run1', 'Bash', { command: 'swift test' }, { status: 'running', started_at: '2026-12-08T18:59:48.000Z' })));
    T.flushFrames();
    const running = row(T, 'run1');
    eq('a running command shows Running with the elapsed time', text(running.querySelector('.agent-chip-running')), 'Running 12s');
    check('its timer ticks with the shared one-second tick', running.querySelector('.agent-chip-running [data-since]') !== null);
    T.setNow(now + 1000);
    T.intervals.filter((i) => i.ms === 1000 && i.fn).forEach((i) => i.fn());
    eq('a tick moves it', text(running.querySelector('.agent-chip-running')), 'Running 13s');
    live(stream, upsert(tool('run1', 'Bash', { command: 'swift test' }, { status: 'interrupted', is_error: true, output_text: 'Interrupted' })));
    T.flushFrames();
    eq('an interrupted command is marked stopped', text(row(T, 'run1').querySelector('.agent-chip')), 'Stopped');
    live(stream, upsert(tool('run2', 'Bash', { command: 'sleep 9' }, { output_text: '',
      result: { type: 'command', stdout: '', stderr: '', interrupted: true } })));
    T.flushFrames();
    eq('so is one whose result says it was interrupted', text(row(T, 'run2').querySelector('.agent-chip')), 'Stopped');

    // 1,000 lines of output, behind "Show all".
    const big = Array.from({ length: 1000 }, (_, i) => 'line ' + (i + 1)).join('\n');
    live(stream, upsert(tool('big1', 'Bash', { command: 'seq 1000' }, { output_text: big,
      result: { type: 'command', stdout: big, stderr: '', interrupted: false } })));
    T.flushFrames();
    const bigRow = row(T, 'big1');
    const pre = bigRow.querySelector('pre.agent-output');
    eq('a long output shows its first 200 lines', pre.textContent.split('\n').length, 200);
    const more = bigRow.querySelector('.agent-show-all');
    eq('and a Show all button', more && more.textContent, 'Show all 1,000 lines');
    more.click();
    eq('Show all shows every line', bigRow.querySelector('pre.agent-output').textContent.split('\n').length, 1000);
    check('and the button goes', !bigRow.querySelector('.agent-show-all'));
    // A redraw of the row keeps it shown.
    live(stream, upsert(tool('big1', 'Bash', { command: 'seq 1000' }, { output_text: big,
      result: { type: 'command', stdout: big, stderr: '', interrupted: false } })));
    T.flushFrames();
    eq('after a redraw it stays shown', row(T, 'big1').querySelector('pre.agent-output').textContent.split('\n').length, 1000);
    const css = T.window.getComputedStyle(row(T, 'big1').querySelector('pre.agent-output'));
    eq('the output box is capped at 20rem', css.maxHeight, '320px'); // computed at 16px per rem
    eq('and scrolls inside the row', [css.overflow || css.overflowY, css.whiteSpace], ['auto', 'pre']);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe Tasks panel (task-progress.json):');
  {
    const T = await open(golden('task-progress'));
    const panel = T.doc.getElementById('agent-tasks');
    check('the panel is up', !!panel && !panel.hidden);
    const status = T.doc.getElementById('agent-status');
    check('above the status line and the composer', panel.nextElementSibling === status
      && !!(panel.compareDocumentPosition(T.doc.getElementById('agent-composer')) & 4));
    eq('collapsed, it is one line: done/total and the current step', text(panel), 'Tasks 2/5 · Writing the tests');
    check('and lists no steps', !panel.querySelector('.agent-tasks-list'));
    eq('the TodoWrite call is a one-line row', text(row(T, 'toolu_01TodoProgress1')), 'Updated tasks 2/5');
    check('with no body', !row(T, 'toolu_01TodoProgress1').querySelector('.agent-row-body') && row(T, 'toolu_01TodoProgress1').tagName === 'DIV');
    check('the task list itself is not in the timeline', !log(T).querySelector('[data-item-id$="#todo_list"]')
      && !log(T).textContent.includes('Task list'));
    panel.querySelector('.agent-tasks-toggle').click();
    const steps = [...panel.querySelectorAll('.agent-task')];
    eq('expanded, it lists every step', steps.map((s) => s.querySelector('.agent-task-text').textContent), [
      'Carry the structured result', 'Draw diffs', 'Writing the tests', 'Style the rows for phones', 'Open the PR']);
    eq('with a done, in-progress or pending mark', steps.map((s) => s.querySelector('.agent-task-mark').getAttribute('aria-label')),
      ['Done', 'Done', 'In progress', 'Pending', 'Pending']);
    eq('the toggle says it is expanded', panel.querySelector('.agent-tasks-toggle').getAttribute('aria-expanded'), 'true');
    const stream = T.stream();
    const list = golden('task-progress').filter((e) => e.type === 'item.upserted' && e.payload.kind === 'todo_list').pop().payload;
    live(stream, upsert(Object.assign({}, list, { status: 'completed',
      todos: list.todos.map((t) => Object.assign({}, t, { status: 'completed' })) })));
    T.flushFrames();
    panel.querySelector('.agent-tasks-toggle').click();
    eq('all done', text(panel), 'Tasks 5/5 · All done');
    // A newer list, started in a later turn, takes over.
    live(stream, upsert({ item_id: 'item:claude:later#todo_list', turn_id: 'turn:later', kind: 'todo_list', status: 'running',
      todos: [{ content: 'Next', status: 'in_progress', active_form: 'Doing the next thing' }, { content: 'Last', status: 'pending' }] }));
    T.flushFrames();
    eq('the latest list shows, whichever turn it began in', text(panel), 'Tasks 0/2 · Doing the next thing');
    // An update to the first list makes it the latest again.
    live(stream, upsert(Object.assign({}, list, { todos: list.todos.slice(0, 2) })));
    T.flushFrames();
    eq('an update makes a list the latest', text(panel), 'Tasks 2/2 · All done');
    // A subagent's list is not the session's.
    live(stream, upsert({ item_id: 'item:claude:sub#todo_list', turn_id: 'turn:x', parent_item_id: 'item:claude:task1',
      kind: 'todo_list', status: 'running', todos: [{ content: 'Sub', status: 'pending' }] }));
    T.flushFrames();
    eq('a subagent\'s list is ignored', text(panel), 'Tasks 2/2 · All done');
  }

  {
    // A reload rebuilds the panel from the session's items (the snapshot).
    const T = await open([]);
    const stream = T.stream();
    const items = golden('task-progress').filter((e) => e.type === 'item.upserted').map((e) => e.payload);
    const byId = new Map();
    items.forEach((it) => byId.set(it.item_id, it));
    const older = { item_id: 'item:claude:old#todo_list', turn_id: 'turn:old', kind: 'todo_list', status: 'completed',
      todos: [{ content: 'Old', status: 'completed' }] };
    const rows = [{ item: older, ordinal: 0, updated_session_seq: 3 }]
      .concat([...byId.values()].map((item, i) => ({ item, ordinal: i + 1, updated_session_seq: 10 + i })));
    // The older list was updated last: it is the latest.
    rows[0].updated_session_seq = 99;
    stream.awaiting = true;
    stream.handlers.onSnapshot({ items: rows, turns: [], open_requests: [] }, stream);
    stream.awaiting = false;
    stream.handlers.onSync(stream);
    T.flushFrames();
    eq('a snapshot shows the most recently updated list', text(T.doc.getElementById('agent-tasks')), 'Tasks 1/1 · All done');
    rows[0].updated_session_seq = 1;
    stream.handlers.onSnapshot({ items: rows, turns: [], open_requests: [] }, stream);
    stream.handlers.onSync(stream);
    T.flushFrames();
    eq('and follows update order, not creation order', text(T.doc.getElementById('agent-tasks')), 'Tasks 2/5 · Writing the tests');
    // A long run pushes the list's item out of the newest page: the snapshot's
    // `task_list` still brings it.
    const list = items.filter((it) => it.kind === 'todo_list').pop();
    const listRow = rows.find((r) => r.item.item_id === list.item_id);
    const later = Array.from({ length: 3 }, (_, i) => ({ item: { item_id: 'item:claude:late' + i, turn_id: 'turn:late',
      kind: 'assistant_message', status: 'completed', text: 'later ' + i }, ordinal: 500 + i, updated_session_seq: 600 + i }));
    const page = { items: later, turns: [], open_requests: [], has_more_before: true, before_ordinal: 500 };
    stream.handlers.onSnapshot(page, stream);
    stream.handlers.onSync(stream);
    T.flushFrames();
    check('without it, a page with no task list shows no panel', T.doc.getElementById('agent-tasks').hidden === true);
    stream.handlers.onSnapshot(Object.assign({}, page, { task_list: Object.assign({}, listRow, { updated_session_seq: 650 }) }), stream);
    stream.handlers.onSync(stream);
    T.flushFrames();
    eq('a page whose window leaves the list out still rebuilds the panel from task_list',
      text(T.doc.getElementById('agent-tasks')), 'Tasks 2/5 · Writing the tests');
    check('and the list stays out of the timeline', !log(T).textContent.includes('Write the tests'));
    // A list in the page that was updated earlier doesn't win over task_list.
    stream.handlers.onSnapshot(Object.assign({}, page, { items: [{ item: older, ordinal: 499, updated_session_seq: 640 }].concat(later),
      task_list: Object.assign({}, listRow, { updated_session_seq: 650 }) }), stream);
    stream.handlers.onSync(stream);
    T.flushFrames();
    eq('task_list is the latest, over an older list in the page', text(T.doc.getElementById('agent-tasks')), 'Tasks 2/5 · Writing the tests');
    // Leaving the session hides it.
    T.ctx.leaveAgentView ? T.ctx.leaveAgentView() : vm.runInContext('leaveAgentView()', T.ctx);
    check('closing the view hides the panel', T.doc.getElementById('agent-tasks').hidden === true);
  }

  // -------------------------------------------------------------------------
  console.log('\nWeb tools (web-tools.json):');
  {
    const T = await open(golden('web-tools'));
    const search = row(T, 'toolu_01SearchDocs1');
    eq('a WebSearch row shows its query', text(summary(search)), 'Searched the web agent sdk structured tool result');
    const anchors = [...search.querySelectorAll('a')];
    eq('http and https results are links', anchors.map((a) => a.getAttribute('href')),
      ['https://docs.example.com/agent-sdk/tool-results', 'http://example.org/changelog']);
    check('opened in a new tab without an opener', anchors.every((a) => a.target === '_blank' && /\bnoopener\b/.test(a.rel)));
    const items = [...search.querySelectorAll('.agent-links-item')];
    eq('all three results are listed', items.length, 3);
    check('the javascript: URL is text, not a link', !items[2].querySelector('a') && items[2].textContent.includes('javascript:alert(1)'));
    check('no javascript: href anywhere', ![...log(T).querySelectorAll('[href]')].some((n) => /^\s*javascript:/i.test(n.getAttribute('href'))));
    const fetch = row(T, 'toolu_01FetchDocs2');
    eq('a WebFetch row reads Fetched and the host', text(summary(fetch)), 'Fetched docs.example.com');
    eq('expanded, the URL as a link', fetch.querySelector('.agent-tool-field a').getAttribute('href'), 'https://docs.example.com/agent-sdk/tool-results');
    check('and the prompt', fetch.textContent.includes('List the fields of a Bash result.'));
    eq('and the result', fetch.querySelector('pre.agent-output').textContent, 'A Bash result has stdout, stderr and interrupted.');
    // Without a structured result, the links come from the result text.
    const stream = T.stream();
    const fromText = golden('web-tools').filter((e) => e.type === 'item.upserted' && e.payload.item_id === 'item:claude:toolu_01SearchDocs1').pop().payload;
    const copy = Object.assign({}, fromText, { item_id: 'item:claude:search2' });
    delete copy.result;
    live(stream, upsert(copy));
    T.flushFrames();
    eq('a search without a structured result reads its links from the text', [...row(T, 'search2').querySelectorAll('a')].length, 2);
    check('still leaving javascript: as text', row(T, 'search2').textContent.includes('javascript:alert(1)'));
  }

  // -------------------------------------------------------------------------
  console.log('\nFile reads (file-reads.json):');
  {
    const T = await open(golden('file-reads'));
    eq('Read with a line range', text(summary(row(T, 'toolu_01ReadProto2'))),
      'Read Packages/CrowCore/Sources/CrowCore/AgentRuntime/AgentRuntimeProtocol.swift · lines 58–61');
    eq('Grep', text(summary(row(T, 'toolu_01GrepCap1'))), 'Searched for maxToolInputBytes in Packages/CrowCore');
    eq('Glob', text(summary(row(T, 'toolu_01GlobFixtures3'))), 'Found files matching **/*.ndjson in Packages/CrowDaemon/agent-runtime/fixtures');
    eq('LS', text(summary(row(T, 'toolu_01ListTests4'))), 'Listed Packages/CrowCore/Tests');
    check('each is collapsed to one line', ['toolu_01ReadProto2', 'toolu_01GrepCap1', 'toolu_01GlobFixtures3', 'toolu_01ListTests4']
      .every((id) => row(T, id).tagName === 'DETAILS' && !row(T, id).open));
    eq('and expands to the result text', row(T, 'toolu_01GrepCap1').querySelector('pre.agent-output').textContent,
      'Found 1 file\nPackages/CrowCore/Sources/CrowCore/AgentRuntime/AgentRuntimeProtocol.swift');
  }

  // -------------------------------------------------------------------------
  console.log('\nMCP tools (mcp-tool.json):');
  {
    const T = await open(golden('mcp-tool'));
    const mcp = row(T, 'toolu_01Screenshot1');
    eq('it reads server · tool', text(summary(mcp)), 'playwright · browser_take_screenshot');
    const args = mcp.querySelector('details.agent-tool-args');
    check('its arguments are collapsed by default', !!args && !args.open);
    eq('as indented JSON', args.querySelector('pre').textContent,
      JSON.stringify({ fullPage: true, filename: 'board.png', viewport: { width: 1280, height: 860 } }, null, 2));
    eq('the result, with its image as [image]', mcp.querySelector(':scope > .agent-row-body > .agent-output-wrap pre').textContent,
      'Took a screenshot of the current page.\n[image]');
  }

  // -------------------------------------------------------------------------
  console.log('\nResults that change what a row may claim (tool-result-flags.json):');
  {
    const T = await open(golden('tool-result-flags'));
    const image = row(T, 'toolu_01CatChart1');
    eq('a command whose stdout is an image reads [image]', image.querySelector('pre.agent-output').textContent, '[image]');
    check('and no image data reaches the page', !log(T).textContent.includes('base64') && !log(T).textContent.includes('iVBORw0K'));
    eq('a command whose result only repeats its text shows the text', row(T, 'toolu_01ListFixtures2').querySelector('pre.agent-output').textContent,
      'edit-tool.ndjson\nfile-changes.ndjson');

    const held = row(T, 'toolu_01HeldEdit3');
    eq('an edit held for review reads Edit and Held for review, with no counts', text(summary(held)), 'Edit Sources/Crow/Release.swift Held for review');
    check('not Edited, and no diffstat', !text(summary(held)).includes('Edited') && !held.querySelector('summary .agent-diffstat'));
    eq('it shows the proposed change and says the file is unchanged', text(held.querySelector('.agent-call-note')), 'Proposed change. The file is unchanged.');
    eq('the proposal, from the result', lines(held).map((l) => l.querySelector('.agent-diff-sign').textContent + l.querySelector('.agent-diff-text').textContent),
      [' import Foundation', '-let channel = "beta"', '+let channel = "stable"']);

    const slow = row(T, 'toolu_01SlowEdit4');
    eq('an edit whose diff timed out is diffed from its input', text(summary(slow)), 'Edited Sources/Crow/Generated/Strings.swift +1');
    eq('without line numbers', text(slow.querySelector('.agent-diff-hunk')), '@@ edit @@');
    check('and never reads No changes', !slow.textContent.includes('No changes'));

    const big = row(T, 'toolu_01BigWrite5');
    eq('a write over a file too large to diff reads Edited, with no counts', text(summary(big)), 'Edited data/catalog.json');
    eq('and says there is no diff, not No changes', text(big.querySelector('.agent-call-note')), 'No diff: the file was too large to diff, or the diff timed out.');
    check('with no made-up diff', !big.querySelector('.agent-diff'));

    const same = row(T, 'toolu_01SameWrite6');
    eq('a write that changed nothing still reads No changes', text(same.querySelector('.agent-call-note')), 'No changes');

    // The turn folds: one group, whose label and counts leave the held edit out.
    const group = log(T).querySelector('.agent-group');
    eq('the group counts only edits that were made and whose counts are known',
      text(group.querySelector('summary > .agent-diffstat')), '+1');
    eq('and its label counts the three edits that were made', text(group.querySelector('summary > .agent-row-label')),
      'Ran 2 commands, edited 3 files');
    eq('a held edit is named apart', vm.runInContext(`agentGroupSummary(${JSON.stringify([
      { kind: 'tool_call', tool_name: 'Edit', status: 'completed', input: { file_path: '/w/a' },
        result: { type: 'file_change', change: 'update', file_path: '/w/a', hunks: [], staged: true } },
      { kind: 'tool_call', tool_name: 'Edit', status: 'completed', input: { file_path: '/w/b' } },
    ])})`, T.ctx), 'Held 1 edit for review, edited 1 file');
  }

  {
    // Paths read relative to a root that shows up after the rows were drawn.
    const T = load();
    T.sessions = [Object.assign({}, SDK, { worktree_path: undefined })];
    await T.selectSession(SDK.id);
    await settle();
    const stream = T.stream();
    replay(stream, []);
    live(stream, upsert(tool('rel1', 'Read', { file_path: ROOT + '/docs/a.md' }, { output_text: 'a' })));
    T.flushFrames();
    eq('with no root, a path reads whole', text(summary(row(T, 'rel1'))), 'Read ' + ROOT + '/docs/a.md');
    const before = row(T, 'rel1');
    live(stream, { type: 'session.started', session_seq: ++seq, payload: { cwd: ROOT } });
    // A reply draws the next frame; the Read row itself hasn't changed.
    live(stream, upsert({ item_id: 'item:claude:reply1', turn_id: 'turn:x', kind: 'assistant_message', status: 'completed', text: 'Done.' }));
    T.flushFrames();
    check('the Read row is still its own row', !!row(T, 'rel1') && !row(T, 'rel1').closest('.agent-group'));
    eq('once the working directory is known, a drawn row redraws relative to it', text(summary(row(T, 'rel1'))), 'Read docs/a.md');
    check('(in the node it has)', row(T, 'rel1') === before);
  }

  console.log('\nLimits, safety and the generic row:');
  {
    const T = await open([]);
    const stream = T.stream();
    // A diff over 400 lines shows the first 400 and a button.
    const hunkLines = Array.from({ length: 450 }, (_, i) => '+line ' + i);
    live(stream, upsert(tool('long1', 'Write', { file_path: ROOT + '/long.txt', content: '' }, {
      result: { type: 'file_change', change: 'update', file_path: ROOT + '/long.txt',
        hunks: [{ old_start: 1, old_lines: 0, new_start: 1, new_lines: 450, lines: hunkLines }] } })));
    T.flushFrames();
    const long = row(T, 'long1');
    eq('a long diff shows its first 400 lines', lines(long).length, 400);
    const more = long.querySelector('.agent-show-all');
    eq('and "Show all N lines"', more && more.textContent, 'Show all 450 lines');
    more.click();
    eq('which shows them all', lines(row(T, 'long1')).length, 450);
    // A declined Edit shows the change it proposed, from its input.
    live(stream, upsert(tool('no1', 'Edit', { file_path: ROOT + '/a.txt', old_string: 'one\ntwo\n', new_string: 'one\n2\n' },
      { status: 'cancelled', is_error: true, output_text: 'The user declined this edit.' })));
    T.flushFrames();
    const declined = row(T, 'no1');
    eq('a declined Edit reads Edit, with its chip', text(summary(declined)), 'Edit a.txt Declined');
    check('and shows the proposed diff', text(declined.querySelector('.agent-call-note')) === 'Proposed change'
      && lines(declined, 'del').length === 1 && lines(declined, 'add').length === 1);
    eq('with its context line', lines(declined, 'ctx').map((l) => l.querySelector('.agent-diff-text').textContent), ['one']);
    // A cut input isn't diffed.
    live(stream, upsert(tool('cut1', 'Edit', { file_path: ROOT + '/b.txt', old_string: 'aaa', new_string: 'bb' }, { input_truncated: true })));
    T.flushFrames();
    check('a cut input shows no diff', !row(T, 'cut1').querySelector('.agent-diff') && row(T, 'cut1').textContent.includes('too large'));
    // Tool data is never markup.
    const evil = '<img src=x onerror="window.__pwned=1">';
    live(stream, upsert(tool('x1', 'Bash', { command: evil, description: evil }, { output_text: evil })));
    live(stream, upsert(tool('x2', 'Edit', { file_path: ROOT + '/' + evil, old_string: evil, new_string: 'ok' })));
    live(stream, upsert(tool('x3', 'mcp__s__t', { html: evil }, { output_text: evil })));
    live(stream, upsert(tool('x4', 'WebSearch', { query: evil }, { result: { type: 'web_search', query: evil, links: [{ title: evil, url: 'https://e.com/' + evil }] } })));
    T.flushFrames();
    for (const id of ['x1', 'x2', 'x3', 'x4']) row(T, id).open = true;
    check('no element is made from tool data', !log(T).querySelector('img') && T.window.__pwned === undefined);
    check('it shows as text', row(T, 'x1').querySelector('summary .agent-tool-target').textContent === evil);
    // Tools without a typed row keep the generic one.
    live(stream, upsert(tool('g1', 'SomeNewTool', { a: 1 }, { output_text: 'done' })));
    live(stream, upsert(tool('g2', 'Agent', { prompt: 'p' }, { tool_kind: 'task' })));
    live(stream, upsert(tool('g3', 'AskUserQuestion', { questions: [] }, { tool_kind: 'question' })));
    T.flushFrames();
    eq('an unknown tool keeps the generic row', text(row(T, 'g1').querySelector('.agent-call-label')), 'Used SomeNewTool');
    check('and is not typed', !row(T, 'g1').classList.contains('agent-typed'));
    eq('kinds left to other tickets', ['g2', 'g3'].map((id) => T.agentTypedToolKind(tool(id, id === 'g2' ? 'Agent' : 'AskUserQuestion', {}))), [null, null]);
  }

  // -------------------------------------------------------------------------
  console.log('\nRows update in place (crow#1898):');
  {
    const T = await open([]);
    const stream = T.stream();
    const send = (item) => { live(stream, upsert(item)); T.flushFrames(); };
    const run = (id, status, output) => tool(id, 'Bash', { command: 'make ' + id }, { status, output_text: output,
      started_at: '2026-12-08T12:00:00Z', result: output ? { type: 'command', stdout: output, stderr: '' } : undefined });
    const opened = (node) => { node.open = true; node.dispatchEvent(new T.window.Event('toggle')); };

    send(run('c1', 'running'));
    const one = row(T, 'c1');
    const label = one.querySelector('.agent-row-label'), cmd = one.querySelector('.agent-cmd');
    check('a running command is an expandable row', one.tagName === 'DETAILS' && /Running/.test(text(summary(one))));
    opened(one);
    send(run('c1', 'completed', 'built'));
    check('finished, it is the same row, still open', row(T, 'c1') === one && one.open);
    check('its label and command keep their nodes', one.querySelector('.agent-row-label') === label
      && one.querySelector('.agent-cmd') === cmd);
    check('the chip went and the output came', !one.querySelector('.agent-chip') && text(one.querySelector('.agent-output')) === 'built');
    check('its classes follow the state', one.classList.contains('state-done') && !one.classList.contains('state-in_progress'));

    // The reader closed it while the `toggle` event is still to come.
    one.open = false;
    send(run('c1', 'failed', 'built'));
    check('a redraw never reopens a row the reader closed', row(T, 'c1') === one && !one.open);

    send(run('c2', 'running'));
    const group = log(T).querySelector('.agent-group');
    opened(group);
    const first = row(T, 'c1'), second = row(T, 'c2');
    const sum = group.querySelector('.agent-row-label'), count = group.querySelector('.agent-row-count');
    const moved = new T.window.MutationObserver(() => {});
    moved.observe(log(T), { childList: true, subtree: true });
    send(run('c3', 'running'));
    check('a group that gains a call keeps its node, open', log(T).querySelector('.agent-group') === group && group.open);
    check('and its label, count and calls', group.querySelector('.agent-row-label') === sum
      && group.querySelector('.agent-row-count') === count && text(count) === '3'
      && row(T, 'c1') === first && row(T, 'c2') === second && !!row(T, 'c3'));
    send(run('c2', 'completed', 'ok'));
    check('a call that finishes inside it keeps its node', row(T, 'c2') === second && text(second.querySelector('.agent-output')) === 'ok');
    const out = moved.takeRecords().flatMap((r) => [...r.removedNodes]);
    check('none of them left the log meanwhile', ![group, first, second, sum, count].some((n) => out.includes(n)));

    // Two edits: the group's own counts.
    send({ item_id: 'item:claude:say', turn_id: 'turn:x', kind: 'assistant_message', status: 'completed', text: 'Next.' });
    const change = (id, status) => tool(id, 'Edit', { file_path: ROOT + '/a.js', old_string: 'a', new_string: 'b' }, { status });
    send(change('e1', 'completed'));
    send(change('e2', 'running'));
    const edits = [...log(T).querySelectorAll('.agent-group')].pop();
    eq('a group counts its finished edits', text(edits.querySelector('.agent-diffstat')), '+1 −1');
    send(change('e2', 'completed'));
    check('and again, in the same group', [...log(T).querySelectorAll('.agent-group')].pop() === edits
      && edits.querySelectorAll('.agent-diffstat').length >= 1 && text(edits.querySelector('summary .agent-diffstat')) === '+2 −2');

    // Long output: "Show all" always shows the row's own text.
    const long = (tail) => Array.from({ length: 300 }, (_, i) => 'line ' + i).join('\n') + '\n' + tail;
    send({ item_id: 'item:claude:say2', turn_id: 'turn:x', kind: 'assistant_message', status: 'completed', text: 'Then.' });
    send(run('l1', 'completed', long('old')));
    send(run('l1', 'completed', long('new')));
    row(T, 'l1').querySelector('.agent-show-all').click();
    check('Show all shows the latest output', /new$/.test(row(T, 'l1').querySelector('.agent-output').textContent));
  }

  // -------------------------------------------------------------------------
  console.log('\nThe pure helpers:');
  {
    const T = load();
    eq('kinds', ['Bash', 'Edit', 'MultiEdit', 'Write', 'NotebookEdit', 'WebSearch', 'WebFetch', 'Read', 'Grep', 'Glob', 'LS', 'TodoWrite', 'mcp__a__b_c', 'mcp__bad', 'Task']
      .map((n) => T.agentTypedToolKind({ kind: 'tool_call', tool_name: n })),
    ['command', 'file_change', 'file_change', 'file_change', 'file_change', 'web', 'web', 'file_read', 'file_read', 'file_read', 'file_read', 'todo', 'mcp', null, null]);
    eq('stdout gets a newline before stderr', T.agentCommandOutput({ result: { type: 'command', stdout: 'a', stderr: 'b' } }), 'a\nb');
    eq('but not a second one', T.agentCommandOutput({ result: { type: 'command', stdout: 'a\n', stderr: 'b' } }), 'a\nb');
    eq('an empty result falls back to the text', T.agentCommandOutput({ output_text: 'x', result: { type: 'command', stdout: '', stderr: '' } }), 'x');
    eq('ANSI: colors, cursor moves and OSC titles go',
      T.agentStripAnsi(ESC + '[1;31mred' + ESC + '[0m' + ESC + '[2K' + ESC + ']0;title' + String.fromCharCode(7) + ' ok'), 'red ok');
    eq('a progress bar keeps what it showed last', T.agentCleanOutput('10%\r50%\r100%\ndone'), '100%\ndone');
    eq('relative paths', [T.agentRelPath('/w/a/b.txt', '/w/a'), T.agentRelPath('/w/a', '/w/a/'), T.agentRelPath('/x/b', '/w/a'), T.agentRelPath('/w/ab', '/w/a')],
      ['b.txt', '.', '/x/b', '/w/ab']);
    eq('a line diff', T.agentDiffLines(['a', 'b', 'c'], ['a', 'x', 'c', 'd']).map((o) => o.join('')), [' a', '-b', '+x', ' c', '+d']);
    eq('tasks summary', T.agentTasksSummary({ todos: [{ content: 'a', status: 'completed' }, { content: 'b', status: 'in_progress', active_form: 'Bing' }] }),
      { total: 2, done: 1, todos: [{ content: 'a', status: 'completed' }, { content: 'b', status: 'in_progress', active_form: 'Bing' }], allDone: false, current: 'Bing' });
    eq('no list, no panel', T.agentTasksSummary({ todos: [] }), null);
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
