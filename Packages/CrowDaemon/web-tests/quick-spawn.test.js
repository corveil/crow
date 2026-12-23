const { JSDOM } = require('jsdom');
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// crow#1834: starting a coding session from the sidebar with no ticket and no
// Manager turn, behind the threads.quickSpawn trial flag (quick-spawn.js).
// Runs the real client scripts under jsdom against a stubbed rpc:
//   - flag off, a plain "+" takes the New Manager fast path (create-manager)
//     and opens no draft;
//   - flag on, a plain "+" opens the new-session draft in the main pane
//     (#/new-session) with the default workspace and that workspace's repos;
//     ⌥-click, right-click and the draft's "Start a Manager instead" open the
//     New Manager dialog;
//   - Enter calls spawn-child once, with no parent and the workspace, repo
//     and prompt as its task, and nothing else; the session shows under
//     Starting at once and gives way to its own row; once crowd answers, the
//     session opens;
//   - ⌘/Ctrl+Enter does the same in the background and leaves a fresh draft
//     with the same workspace and repo, which is also remembered for the
//     next "+";
//   - a refusal keeps the text and shows crowd's message, in the draft or on
//     a Couldn't start row that puts it back; a background refusal never
//     undoes a picker changed since;
//   - a lost answer (the socket closed, even for another message's size, or
//     the call timed out) is not a refusal: the prompt leaves the draft so
//     Enter can't start it twice, a
//     Lost touch row stays under Starting until its session arrives or a
//     late answer settles it, and putting it back asks first;
//   - two background starts in one repo each keep their own Starting row
//     until their own session arrives, told apart by the name crowd gives
//     it (`{repo}-{slug}`, the slug from fixtures/task-slugs.json's rule);
//     a lost start that made no session keeps its row and its prompt when
//     another start's session arrives, even one named alike (prompts that
//     begin with the same words) while that start is open;
//   - before crowd's first answer, "+" follows the flag the sidebar cache
//     kept, and with none it asks crowd first (again, when a newer refresh
//     overtakes its answer): it never makes a Manager on a guess;
//   - one prompt refused in two repos keeps a Couldn't start row for each
//     until the draft holds that very start;
//   - a failed repo listing keeps the draft's repo (the picker shows it),
//     and while listings lack it the picker asks, however often the draft
//     reopens, rather than pick another; a workspace gone from the list
//     likewise;
//   - Enter can't send a started prompt again while the draft still shows
//     it, and a late answer clears the draft only when it holds that start;
//   - an agent that didn't start is said, even when crowd's answer comes
//     after the row settled on its session;
//   - a draft whose workspaces or repos didn't load, or came back empty,
//     looks again when /rpc is back, on the 20 s poll, and from its note's
//     button;
//   - in a session's composer, ⌘/Ctrl+Enter still queues.
const epilogue = `
;globalThis.__t = {
  render(list){ sessions = list; sessionsLoaded = true; selectionMode = false; lastSidebarSig = null; renderSidebar(); },
  set rpc(v){ rpc = v; },
  set quick(v){ threadsQuickSpawnOn = v; quickSpawnFlagKnown = true; lastSidebarSig = null; renderSidebar(); },
  persist(){ persistSidebarCache(); },
  clearCache(){ localStorage.removeItem(SIDEBAR_CACHE_KEY); },
  get cached(){ try { return JSON.parse(localStorage.getItem(SIDEBAR_CACHE_KEY)); } catch (_) { return null; } },
  get flagKnown(){ return quickSpawnFlagKnown; },
  // A page load: nothing heard from crowd yet, the sidebar drawn from the cache.
  reload(){
    threadsQuickSpawnOn = false; quickSpawnFlagKnown = false; sessionsLoaded = false;
    selectedBoard = null; document.getElementById('board').innerHTML = '';
    restoreSidebarCache(); lastSidebarSig = null; renderSidebar();
  },
  get board(){ return selectedBoard; },
  get draft(){ return quickSpawnDraft; },
  get pending(){ return quickSpawnPending; },
  shown(list){ return quickSpawnShown(list); },
  slug(task){ return quickSpawnTaskSlug(task); },
  refreshSessions(){ return refreshSessions(); },
  // /rpc dropping and opening again, as the socket's onclose and onopen report it.
  reconnect(){ setWsConnected(false); setWsConnected(true); },
  opened: [],
  agentSends: [],
  stub(){
    const t = globalThis.__t;
    selectSession = function (id) {
      t.opened.push(id);
      selectedBoard = null;
      selectedId = id;
      document.getElementById('board').innerHTML = '';
    };
    sendAgentMessage = function (o) { t.agentSends.push(o || {}); };
  },
  mountComposer(root, form, input, send){ agentComposerMount(root, form, input, send); },
};
`;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="app"></div>
     <div id="sidebar"></div>
     <header id="detail-header"></header>
     <div id="tabbar"></div>
     <div id="board"></div>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
// Browsers have it; jsdom's context doesn't.
window.TextEncoder = require('util').TextEncoder;
// Kept, not run: a test runs the boards' 20 s poll itself.
const intervals = [];
window.setInterval = (fn, ms) => { intervals.push({ fn, ms }); return 0; };
window.setTimeout = () => 0;
window.clearTimeout = () => {};
window.requestAnimationFrame = () => 0;
window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
T.stub();

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
function flush() { return new Promise((resolve) => setImmediate(resolve)); }
async function drain() { for (let i = 0; i < 20; i++) await flush(); }
function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((a, b) => { resolve = a; reject = b; });
  return { promise, resolve, reject };
}

// The fake crowd.
const calls = [];
let quickOn = false;
function row(id, extra) {
  return Object.assign({
    id, name: id, status: 'active', kind: 'work', agent_kind: 'claude-code', agent_runtime: 'sdk',
    ticket_url: null, parent_session_id: null,
  }, extra || {});
}
let currentSessions = [row('old-1', { repo: 'widgets', ticket_url: 'https://github.com/acme/widgets/issues/1' })];
const server = {
  'workspace-list': () => ({ workspaces: [{ id: 'ws-1', name: 'Corveil' }, { id: 'ws-2', name: 'Lab' }] }),
  'defaults-get': () => ({ defaults: { manager_workspace: 'Corveil' } }),
  'workspace-repos': (p) => (p.workspace === 'Corveil'
    ? { workspace: 'Corveil', path: '/dev/Corveil', repos: [
      { name: 'api', path: '/dev/Corveil/api' }, { name: 'widgets', path: '/dev/Corveil/widgets' }] }
    : { workspace: p.workspace, path: '/dev/' + p.workspace, repos: [] }),
  'list-sessions': () => ({ sessions: currentSessions, flags: { 'threads.quickSpawn': quickOn } }),
  'create-manager': () => ({ session_id: 'mgr-new', name: 'Manager 2' }),
  'list-agents': () => ({ agents: [{ kind: 'claude-code', name: 'Claude Code', default: true, available: true }] }),
  'agents-get': () => ({ agents: { effective: { manager: 'claude-code' } } }),
};
T.rpc = (method, params, opts) => {
  calls.push({ method, params: params || {}, opts });
  const handler = server[method];
  if (!handler) return Promise.resolve({});
  try {
    const out = handler(params || {}, opts);
    return out && typeof out.then === 'function' ? out : Promise.resolve(out);
  } catch (e) { return Promise.reject(e); }
};
const called = (method) => calls.filter((c) => c.method === method);
const NEVER = ['create-manager', 'work-on-issue', 'batch-work-on-issues', 'send', 'start-work', 'todo-add',
  'todo-work', 'quick-action'];
const neverCalled = () => !calls.some((c) => NEVER.includes(c.method));

const doc = window.document;
const sidebar = doc.getElementById('sidebar');
const board = doc.getElementById('board');
const plus = () => sidebar.querySelector('.nav-plus');
const ta = () => board.querySelector('.qs-prompt');
const wsSel = () => board.querySelector('.qs-workspace');
const repoSel = () => board.querySelector('.qs-repo');
const errorBox = () => board.querySelector('.qs-error');
const rowIds = () => Array.from(sidebar.querySelectorAll('.session-row'))
  .map((n) => n.dataset.sessionId).filter(Boolean);
const startingRows = () => Array.from(sidebar.querySelectorAll('.quick-spawn-row'));
function type(text) {
  ta().value = text;
  ta().dispatchEvent(new window.Event('input', { bubbles: true }));
}
function choose(select, value) {
  select.value = value;
  select.dispatchEvent(new window.Event('change', { bubbles: true }));
}
function key(target, opts) {
  const e = new window.KeyboardEvent('keydown',
    Object.assign({ key: 'Enter', bubbles: true, cancelable: true }, opts || {}));
  target.dispatchEvent(e);
  return e;
}
async function closeDialog() {
  doc.dispatchEvent(new window.KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
  await drain();
}

(async () => {
  console.log('crow#1834 flag off: "+" is the New Manager it was');
  {
    quickOn = false;
    T.quick = false;
    T.render(currentSessions);
    check('"+" is labeled New Manager session', plus().getAttribute('aria-label') === 'New Manager session');
    plus().click();
    await drain();
    check('a plain "+" takes the Manager fast path (create-manager)', called('create-manager').length === 1);
    check('and opens no draft', T.board !== 'new-session' && !board.querySelector('.quick-spawn'));
  }

  console.log('\ncrow#1834 flag on: a plain "+" opens the new-session draft');
  {
    quickOn = true;
    T.quick = true;
    calls.length = 0;
    check('"+" is labeled New session', plus().getAttribute('aria-label') === 'New session');
    plus().click();
    await drain();
    check('the draft opens in the main pane', T.board === 'new-session' && !!board.querySelector('.quick-spawn'));
    check('at #/new-session', window.location.hash === '#/new-session');
    check('no Manager is created', called('create-manager').length === 0);
    check('the workspace is defaults.managerWorkspace', wsSel().value === 'Corveil');
    check('the repos are that workspace\'s clones, from workspace-repos',
      called('workspace-repos').some((c) => c.params.workspace === 'Corveil')
      && Array.from(repoSel().options).map((o) => o.value).join() === ',api,widgets');
    check('with two repos and none used yet, the picker asks', repoSel().value === '');

    plus().dispatchEvent(new window.MouseEvent('click', { altKey: true, bubbles: true, cancelable: true }));
    await drain();
    check('⌥-click opens the New Manager dialog', !!doc.querySelector('.new-manager-card'));
    await closeDialog();
    plus().dispatchEvent(new window.MouseEvent('contextmenu', { bubbles: true, cancelable: true }));
    await drain();
    check('right-click opens the New Manager dialog', !!doc.querySelector('.new-manager-card'));
    await closeDialog();
    board.querySelector('.qs-manager').click();
    await drain();
    check('the draft\'s "Start a Manager instead" opens it too', !!doc.querySelector('.new-manager-card'));
    await closeDialog();
    check('none of them created anything', called('create-manager').length === 0 && called('spawn-child').length === 0);
    check('the draft is still open', T.board === 'new-session' && !!ta());
  }

  console.log('\nWhat the draft refuses before asking crowd');
  {
    calls.length = 0;
    type('   ');
    key(ta());
    await drain();
    check('a blank prompt starts nothing', called('spawn-child').length === 0);
    type('Fix the font on the login page');
    key(ta());
    await drain();
    check('no repo picked: it says so and starts nothing',
      called('spawn-child').length === 0 && errorBox().textContent === 'Pick a repo first.' && !errorBox().hidden);
    const shift = key(ta(), { shiftKey: true });
    await drain();
    check('Shift+Enter is a newline, not a start', !shift.defaultPrevented && called('spawn-child').length === 0);
    choose(wsSel(), 'Lab');
    await drain();
    check('a workspace with no clones says so', /No repos are cloned in Lab/.test(board.querySelector('.qs-note').textContent)
      && !board.querySelector('.qs-note').hidden);
    check('and Start can\'t be pressed for want of a repo', repoSel().disabled);
    choose(wsSel(), 'Corveil');
    await drain();
    choose(repoSel(), 'widgets');
    check('picking a repo clears the message', errorBox().hidden);
  }

  console.log('\nEnter starts the session and opens it');
  {
    calls.length = 0;
    const spawn = deferred();
    server['spawn-child'] = () => spawn.promise;
    const e = key(ta());
    await drain();
    check('Enter is the draft\'s', e.defaultPrevented);
    const sent = called('spawn-child');
    check('spawn-child is called once', sent.length === 1);
    const p = (sent[0] || {}).params || {};
    check('with no parent', !('parent_session_id' in p));
    check('the workspace, the repo and the prompt as its task, and nothing more',
      JSON.stringify(Object.keys(p).sort()) === '["repo","task","workspace"]'
      && p.workspace === 'Corveil' && p.repo === 'widgets' && p.task === 'Fix the font on the login page');
    check('nothing else is called: no Manager, no ticket, nothing typed', neverCalled());
    check('the session shows in the sidebar at once, as starting',
      startingRows().length === 1 && /Fix the font on the login page/.test(startingRows()[0].textContent)
      && /Starting…/.test(startingRows()[0].textContent) && /Starting/.test(sidebar.textContent));
    check('the draft holds the text while it starts', ta().value === 'Fix the font on the login page' && ta().readOnly);
    check('Start reads Starting…', /Starting…/.test(board.querySelector('.qs-send').textContent));
    key(ta());
    await drain();
    check('a second Enter while it starts does nothing', called('spawn-child').length === 1);

    // crowd has made the session; its runner hasn't taken the prompt yet.
    currentSessions = currentSessions.concat([row('new-1', { name: 'widgets-fix-font-login-page', repo: 'widgets' })]);
    await T.refreshSessions();
    check('the Starting row gives way to the session\'s own row',
      startingRows().length === 0 && rowIds().includes('new-1'));
    check('it doesn\'t open before its runner has the prompt', T.opened.length === 0);

    spawn.resolve({ session_id: 'new-1', name: 'widgets-fix-font-login-page', agent_started: true,
      parent_session_id: null });
    await drain();
    check('it opens once crowd answers', T.opened.join() === 'new-1');
    check('the draft is fresh for the next "+"', T.draft.text === '' && !T.draft.busy);
  }

  console.log('\n⌘/Ctrl+Enter starts it in the background and opens a fresh draft');
  {
    calls.length = 0;
    T.opened.length = 0;
    plus().click();
    await drain();
    check('the repo used last is preselected', wsSel().value === 'Corveil' && repoSel().value === 'widgets');
    type('Tidy the README');
    const spawn = deferred();
    server['spawn-child'] = () => spawn.promise;
    const e = key(ta(), { metaKey: true });
    await drain();
    check('⌘+Enter is the draft\'s', e.defaultPrevented);
    const sent = called('spawn-child');
    check('spawn-child is called once, with no parent',
      sent.length === 1 && !('parent_session_id' in sent[0].params) && sent[0].params.task === 'Tidy the README');
    check('a fresh draft at once', T.board === 'new-session' && ta().value === '' && !ta().readOnly);
    check('with the same workspace and repo', wsSel().value === 'Corveil' && repoSel().value === 'widgets');
    check('the session shows in the sidebar at once, as starting',
      startingRows().some((r) => /Tidy the README/.test(r.textContent)));
    currentSessions = currentSessions.concat([row('new-2', { name: 'widgets-tidy-readme', repo: 'widgets' })]);
    spawn.resolve({ session_id: 'new-2', name: 'widgets-tidy-readme', agent_started: true });
    await drain();
    check('it stays in the background: nothing opens', T.opened.length === 0 && T.board === 'new-session');
    check('its own row replaces the Starting row', startingRows().length === 0 && rowIds().includes('new-2'));

    type('Bump the lint rules');
    server['spawn-child'] = () => ({ session_id: 'new-3', agent_started: true });
    key(ta(), { ctrlKey: true });
    await drain();
    check('Ctrl+Enter does the same', called('spawn-child').length === 2 && ta().value === ''
      && called('spawn-child')[1].params.task === 'Bump the lint rules' && T.opened.length === 0);
    check('still nothing but spawn-child', neverCalled());
  }

  console.log('\nA refused spawn keeps the draft and its text');
  {
    calls.length = 0;
    const notCloned = 'gadgets isn\'t cloned in workspace Corveil: there is no clone at /dev/Corveil/gadgets.';
    type('Add a dark theme');
    server['spawn-child'] = () => Promise.reject(new Error(notCloned));
    key(ta());
    await drain();
    check('Enter: the text stays', ta().value === 'Add a dark theme' && !ta().readOnly);
    check('and the RPC\'s message shows', errorBox().textContent === notCloned && !errorBox().hidden);
    check('nothing opened, and no Couldn\'t start row while the draft shows it',
      T.opened.length === 0 && !sidebar.querySelector('.qs-failed') && startingRows().length === 0);

    const sdkOff = 'A child session runs Claude Code on the SDK runtime, which is off for work sessions.';
    server['spawn-child'] = () => Promise.reject(new Error(sdkOff));
    key(ta(), { metaKey: true });
    await drain();
    check('⌘+Enter: the fresh draft takes the text back with the message',
      ta().value === 'Add a dark theme' && errorBox().textContent === sdkOff && !sidebar.querySelector('.qs-failed'));

    const flagOff = 'Starting a session with no parent is behind the threads.quickSpawn trial flag.';
    const late = deferred();
    server['spawn-child'] = () => late.promise;
    key(ta(), { metaKey: true });
    await drain();
    type('Something else entirely');
    late.reject(new Error(flagOff));
    await drain();
    check('text typed since stays in the draft', ta().value === 'Something else entirely');
    const failedRow = sidebar.querySelector('.qs-failed');
    check('a Couldn\'t start row keeps the refused prompt with the message',
      !!failedRow && /Add a dark theme/.test(failedRow.textContent) && /Couldn’t start/.test(failedRow.textContent)
      && failedRow.textContent.includes(flagOff));
    type('');
    failedRow.click();
    await drain();
    check('clicking it puts the prompt back in the draft with the message',
      ta().value === 'Add a dark theme' && errorBox().textContent === flagOff && !sidebar.querySelector('.qs-failed'));

    const again = deferred();
    server['spawn-child'] = () => again.promise;
    key(ta(), { metaKey: true });
    await drain();
    type('Keep me');
    again.reject(new Error(flagOff));
    await drain();
    sidebar.querySelector('.qs-failed .qs-dismiss').click();
    await drain();
    check('× dismisses a Couldn\'t start row', !sidebar.querySelector('.qs-failed') && ta().value === 'Keep me');
  }

  console.log('\nA Starting row gives way only to its own session');
  {
    const p = { id: 'qs-x', workspace: 'Corveil', repo: 'widgets', prompt: 'Fix the font', state: 'starting',
      error: '', knownIds: new window.Set(['a']), nameBase: 'widgets-fix-font' };
    const keep = T.pending.slice();
    T.pending.length = 0;
    T.pending.push(p);
    const mineNamed = (id, extra) => row(id, Object.assign({ name: 'widgets-fix-font', repo: 'widgets' }, extra || {}));
    check('not to a session it already knew', T.shown([mineNamed('a')]).length === 1);
    check('not to one in another repo', T.shown([mineNamed('b', { repo: 'api' })]).length === 1);
    check('not to one with a ticket or a parent',
      T.shown([mineNamed('c', { ticket_url: 'https://x/1' }), mineNamed('d', { parent_session_id: 'a' })]).length === 1);
    check('not to one named for another prompt',
      T.shown([mineNamed('f', { name: 'widgets-add-dark-mode' }), mineNamed('g', { name: 'widgets-fix-font-extra' })])
        .length === 1);
    check('to a new ticketless top-level session in its repo, named for it',
      T.shown([mineNamed('e', { repo: 'Widgets' })]).length === 0);
    check('or with the suffix crowd adds when the name is taken',
      T.shown([mineNamed('h', { name: 'widgets-fix-font-3' })]).length === 0
      && T.shown([mineNamed('i', { name: 'widgets-fix-font-51' })]).length === 1);
    T.pending.length = 0;
    keep.forEach((q) => T.pending.push(q));
  }

  console.log('\nA background refusal leaves a picker changed since alone');
  {
    calls.length = 0;
    type('');
    const refused = deferred();
    server['spawn-child'] = () => refused.promise;
    type('Fifth thing');
    key(ta(), { metaKey: true });
    await drain();
    choose(repoSel(), 'api');
    await drain();
    const err = new Error('/dev/Corveil/widgets-fifth-thing is outside the workspace.');
    err.code = -32000;
    refused.reject(err);
    await drain();
    check('the repo picked since stays, and the draft stays empty',
      repoSel().value === 'api' && T.draft.repo === 'api' && ta().value === '' && errorBox().hidden);
    const failedRow = sidebar.querySelector('.qs-failed');
    check('the refused prompt waits on a Couldn\'t start row',
      !!failedRow && /Fifth thing/.test(failedRow.textContent));
    failedRow.querySelector('.qs-dismiss').click();
    choose(repoSel(), 'widgets');
    await drain();
  }

  console.log('\nA lost answer is not a refusal: nothing invites a second start');
  {
    calls.length = 0;
    T.opened.length = 0;
    const lostNote = () => /Lost touch with crowd before it answered/.test(errorBox().textContent) && !errorBox().hidden;
    const lost = () => sidebar.querySelector('.quick-spawn-row.qs-lost');
    const closed = () => new Error('rpc: connection closed');
    const timedOut = () => {
      const e = new Error('rpc timeout: spawn-child (no response in 180s)');
      e.rpcTimeout = true;
      return e;
    };

    // crowd made the session, then the socket closed before it answered.
    type('Wire up the uploader');
    const first = deferred();
    server['spawn-child'] = () => first.promise;
    key(ta());
    await drain();
    currentSessions = currentSessions.concat([row('new-4', { name: 'widgets-wire-up-uploader', repo: 'widgets' })]);
    await T.refreshSessions();
    first.reject(closed());
    await drain();
    check('the socket closing doesn\'t put the prompt back in the draft', ta().value === '' && !ta().readOnly);
    check('the draft says the outcome is unknown, not that it failed',
      lostNote() && !sidebar.querySelector('.qs-failed'));
    check('its session had arrived, so it is settled', startingRows().length === 0 && T.pending.length === 0
      && rowIds().includes('new-4'));
    key(ta());
    await drain();
    check('Enter doesn\'t send it again', called('spawn-child').length === 1);

    // The socket closes before its session shows.
    type('Add retries to the upload');
    const second = deferred();
    server['spawn-child'] = () => second.promise;
    key(ta());
    await drain();
    second.reject(closed());
    await drain();
    check('a Lost touch row keeps it under Starting', !!lost() && /Add retries to the upload/.test(lost().textContent)
      && /Lost touch/.test(lost().textContent) && !sidebar.querySelector('.qs-failed'));
    check('and the draft is empty, with the note', ta().value === '' && lostNote());
    currentSessions = currentSessions.concat([row('new-5', { name: 'widgets-add-retries-upload', repo: 'widgets' })]);
    await T.refreshSessions();
    check('its session arriving settles it', !lost() && T.pending.length === 0 && rowIds().includes('new-5'));
    check('and nothing is opened on a guess', T.opened.length === 0);

    // Putting a Lost touch prompt back asks first.
    type('Rename the bucket');
    const third = deferred();
    server['spawn-child'] = () => third.promise;
    key(ta());
    await drain();
    third.reject(closed());
    await drain();
    lost().click();
    await drain();
    let dialog = doc.querySelector('.modal-dialog-backdrop');
    check('clicking a Lost touch row warns that it may have started',
      !!dialog && /may have started anyway/.test(dialog.textContent));
    dialog.__finish(false);
    await drain();
    check('Cancel leaves the row and the draft be', !!lost() && ta().value === '');
    lost().click();
    await drain();
    dialog = doc.querySelector('.modal-dialog-backdrop');
    dialog.querySelector('.text-prompt-btn.primary').click();
    await drain();
    check('"Put it back" puts the prompt back', ta().value === 'Rename the bucket' && !lost()
      && T.pending.length === 0);
    type('');

    // A background start times out, then crowd answers late.
    let late = null;
    server['spawn-child'] = (params, opts) => { late = opts && opts.onLate; return Promise.reject(timedOut()); };
    type('Cache the avatars');
    key(ta(), { metaKey: true });
    await drain();
    check('a timed-out background start shows Lost touch, not Couldn\'t start',
      !!lost() && !sidebar.querySelector('.qs-failed') && ta().value === '' && errorBox().hidden);
    currentSessions = currentSessions.concat([row('new-6', { name: 'widgets-cache-avatars', repo: 'widgets' })]);
    late({ session_id: 'new-6', name: 'widgets-cache-avatars', agent_started: true }, null);
    await drain();
    check('a late success clears it', !lost() && T.pending.length === 0 && rowIds().includes('new-6'));
    check('in the background, nothing opens', T.opened.length === 0 && T.board === 'new-session');

    // From Enter, a late success opens it, as Enter asked.
    type('Speed up the CI');
    key(ta());
    await drain();
    check('from Enter, a timeout empties the draft, with the note', ta().value === '' && lostNote() && !!lost());
    currentSessions = currentSessions.concat([row('new-7', { name: 'widgets-speed-up-ci', repo: 'widgets' })]);
    late({ session_id: 'new-7', name: 'widgets-speed-up-ci', agent_started: true }, null);
    await drain();
    check('a late success opens it and drops the note',
      T.opened.join() === 'new-7' && T.draft.error === '' && T.pending.length === 0);

    // A late refusal is a refusal.
    T.opened.length = 0;
    plus().click();
    await drain();
    type('Drop the old API');
    key(ta(), { metaKey: true });
    await drain();
    const taken = 'Every name from widgets-drop-old-api to widgets-drop-old-api-20 is taken.';
    const refusal = new Error(taken);
    refusal.code = -32000;
    late(null, refusal);
    await drain();
    check('a late refusal puts the prompt back in the empty draft with crowd\'s message',
      ta().value === 'Drop the old API' && errorBox().textContent === taken && !lost() && T.pending.length === 0);
    type('');
    check('still nothing but spawn-child', neverCalled());
  }

  console.log('\nTwo background starts in one repo each keep their own Starting row');
  {
    calls.length = 0;
    T.opened.length = 0;
    const queue = [];
    server['spawn-child'] = () => queue.shift().promise;
    const a = deferred();
    const b = deferred();
    queue.push(a, b);
    type('First thing');
    key(ta(), { metaKey: true });
    await drain();
    type('Second thing');
    key(ta(), { metaKey: true });
    await drain();
    check('two Starting rows', startingRows().length === 2);
    currentSessions = currentSessions.concat([row('s-1', { name: 'widgets-first-thing', repo: 'widgets' })]);
    a.resolve({ session_id: 's-1', agent_started: true });
    await drain();
    check('the first answering leaves the second\'s row',
      startingRows().length === 1 && /Second thing/.test(startingRows()[0].textContent));
    currentSessions = currentSessions.concat([row('s-2', { name: 'widgets-second-thing', repo: 'widgets' })]);
    await T.refreshSessions();
    check('the second\'s own session clears it', startingRows().length === 0);
    b.resolve({ session_id: 's-2', agent_started: true });
    await drain();
    check('and its answer leaves nothing behind', startingRows().length === 0 && T.pending.length === 0);

    // Out of order: the second's session shows before the first answers.
    const c = deferred();
    const d = deferred();
    queue.push(c, d);
    type('Third thing');
    key(ta(), { metaKey: true });
    await drain();
    type('Fourth thing');
    key(ta(), { metaKey: true });
    await drain();
    currentSessions = currentSessions.concat([row('s-4', { name: 'widgets-fourth-thing', repo: 'widgets' })]);
    await T.refreshSessions();
    check('the second\'s session arrived first: the first\'s row is the one left',
      startingRows().length === 1 && /Third thing/.test(startingRows()[0].textContent));
    c.resolve({ session_id: 's-3', agent_started: true });
    await drain();
    check('the first answers with a session not listed yet: no row is left', startingRows().length === 0);
    currentSessions = currentSessions.concat([row('s-3', { name: 'widgets-third-thing', repo: 'widgets' })]);
    d.resolve({ session_id: 's-4', agent_started: true });
    await drain();
    check('both settle', startingRows().length === 0 && T.pending.length === 0 && T.opened.length === 0);
  }

  console.log('\nA lost start keeps its row when another start\'s session arrives');
  {
    calls.length = 0;
    T.opened.length = 0;
    const lost = () => sidebar.querySelector('.quick-spawn-row.qs-lost');
    // A: Enter, then the socket closes; crowd never made its session.
    type('Rotate the signing keys');
    const a = deferred();
    server['spawn-child'] = () => a.promise;
    key(ta());
    await drain();
    a.reject(new Error('rpc: connection closed'));
    await drain();
    check('A shows Lost touch', !!lost() && /Rotate the signing keys/.test(lost().textContent));
    // B: ⌘+Enter in the same repo; its session arrives before its answer.
    const b = deferred();
    server['spawn-child'] = () => b.promise;
    type('Trim the log output');
    key(ta(), { metaKey: true });
    await drain();
    currentSessions = currentSessions.concat([row('s-b', { name: 'widgets-trim-log-output', repo: 'widgets' })]);
    await T.refreshSessions();
    check('B\'s session doesn\'t settle A: A\'s row stays',
      !!lost() && /Rotate the signing keys/.test(lost().textContent));
    check('and B\'s own row gave way to it', startingRows().length === 1 && rowIds().includes('s-b'));
    b.resolve({ session_id: 's-b', name: 'widgets-trim-log-output', agent_started: true });
    await drain();
    check('B\'s answer leaves A\'s row and prompt',
      !!lost() && /Rotate the signing keys/.test(lost().textContent) && T.pending.length === 1);
    lost().click();
    await drain();
    doc.querySelector('.modal-dialog-backdrop .text-prompt-btn.primary').click();
    await drain();
    check('A\'s prompt can still be put back', ta().value === 'Rotate the signing keys' && !lost());
    type('');

    // The same, with prompts that begin alike: crowd's name for both is
    // widgets-rotate-signing-keys-production, so B's session could be A's.
    const promptA = 'Rotate the signing keys in production, and tell ops';
    const promptB = 'Rotate the signing keys in production docs page';
    const base = 'widgets-' + T.slug(promptA);
    check('the two prompts get one name', base === 'widgets-' + T.slug(promptB));
    const sendLost = async (prompt) => {
      const r = deferred();
      server['spawn-child'] = () => r.promise;
      type(prompt);
      key(ta());
      await drain();
      r.reject(new Error('rpc: connection closed'));
      await drain();
    };
    const sendBackground = async (prompt) => {
      const r = deferred();
      server['spawn-child'] = () => r.promise;
      type(prompt);
      key(ta(), { metaKey: true });
      await drain();
      return r;
    };
    await sendLost(promptA);
    const b2 = await sendBackground(promptB);
    currentSessions = currentSessions.concat([row('s-b2', { name: base, repo: 'widgets' })]);
    await T.refreshSessions();
    check('B\'s session, named as A\'s would be, doesn\'t settle A while B is open',
      !!lost() && lost().textContent.includes(promptA.slice(0, 40)) && rowIds().includes('s-b2'));
    b2.resolve({ session_id: 's-b2', name: base, agent_started: true });
    await drain();
    check('nor once B is answered: A keeps its row and its prompt',
      !!lost() && T.pending.length === 1 && T.pending[0].prompt === promptA);
    lost().click();
    await drain();
    doc.querySelector('.modal-dialog-backdrop .text-prompt-btn.primary').click();
    await drain();
    check('and A\'s prompt can be put back', ta().value === promptA && !lost());
    type('');

    // When A did make its session, it still settles, once B is answered.
    await sendLost(promptA);
    const b3 = await sendBackground(promptB);
    currentSessions = currentSessions.concat([row('s-a3', { name: base + '-2', repo: 'widgets' })]);
    await T.refreshSessions();
    check('A\'s own session, while B is open, settles nothing', !!lost() && T.pending.length === 2);
    currentSessions = currentSessions.concat([row('s-b3', { name: base + '-3', repo: 'widgets' })]);
    b3.resolve({ session_id: 's-b3', name: base + '-3', agent_started: true });
    await drain();
    check('once B is answered, A\'s session settles it', !lost() && T.pending.length === 0
      && rowIds().includes('s-a3') && rowIds().includes('s-b3') && startingRows().length === 0);
    type('');
  }

  console.log('\nThe draft names a start\'s session as crowd does (fixtures/task-slugs.json)');
  {
    const fixture = JSON.parse(fs.readFileSync(path.join(__dirname, 'fixtures', 'task-slugs.json'), 'utf8'));
    const wrong = fixture.cases.filter((c) => T.slug(c.task) !== c.slug);
    check('every fixture prompt gets crowd\'s slug (' + fixture.cases.length + ' cases)',
      fixture.cases.length >= 10 && wrong.length === 0);
    for (const c of wrong) console.log('    ' + JSON.stringify(c.task) + ': ' + T.slug(c.task) + ' != ' + c.slug);
  }

  console.log('\nBefore crowd answers, "+" never makes a Manager on a guess');
  {
    calls.length = 0;
    T.opened.length = 0;
    const realList = server['list-sessions'];
    // Saved with the flag on; then a page load, with list-sessions unanswered.
    T.persist();
    check('the sidebar cache keeps the flag', T.cached && T.cached.quickSpawn === true);
    let listed = deferred();
    server['list-sessions'] = () => listed.promise;
    T.reload();
    check('a reload brings it back on before crowd answers',
      T.flagKnown && plus().getAttribute('aria-label') === 'New session');
    plus().click();
    await drain();
    check('a plain "+" opens the draft, not a Manager',
      T.board === 'new-session' && !!board.querySelector('.quick-spawn') && called('create-manager').length === 0);

    // A first visit: no cache, and crowd hasn't answered.
    T.clearCache();
    T.reload();
    calls.length = 0;
    check('with no cache the flag is unknown', !T.flagKnown);
    plus().click();
    plus().click();
    await drain();
    check('"+" asks crowd once, and does nothing yet',
      called('list-sessions').length === 1 && called('create-manager').length === 0 && T.board !== 'new-session');
    listed.resolve({ sessions: currentSessions, flags: { 'threads.quickSpawn': true } });
    await drain();
    check('crowd says on: the draft opens, and no Manager is made',
      T.board === 'new-session' && called('create-manager').length === 0);
    check('and the answer is cached for the next load', T.cached && T.cached.quickSpawn === true);

    // A board refresh saves the cache before crowd's first answer: the
    // unknown flag isn't saved as off, so the next load still asks.
    T.clearCache();
    T.reload();
    check('an unknown flag is unknown', !T.flagKnown);
    T.persist();
    check('saving the cache then leaves the flag out', T.cached && !('quickSpawn' in T.cached));
    T.reload();
    check('so the next load doesn\'t read it as off', !T.flagKnown);

    // Crowd can't be reached: say so, make nothing.
    T.clearCache();
    T.reload();
    calls.length = 0;
    server['list-sessions'] = () => Promise.reject(new Error('rpc: socket closed before open'));
    plus().click();
    await drain();
    const dialog = doc.querySelector('.modal-dialog-backdrop');
    check('crowd unreachable: "+" says so and makes nothing',
      !!dialog && /couldn’t reach crowd/.test(dialog.textContent) && called('create-manager').length === 0
      && T.board !== 'new-session');
    if (dialog) dialog.__finish(false);
    server['list-sessions'] = realList;
    await T.refreshSessions();
    plus().click();
    await drain();
  }

  console.log('\nOne prompt refused in two repos keeps a row for each until each is back');
  {
    calls.length = 0;
    T.opened.length = 0;
    const failedRows = () => Array.from(sidebar.querySelectorAll('.qs-failed'));
    const rowFor = (repo) => failedRows().find((r) => r.textContent.includes(repo + ' · Corveil'));
    const dismissAll = () => failedRows().forEach((r) => r.querySelector('.qs-dismiss').click());
    let refusals = [];
    server['spawn-child'] = () => { const r = deferred(); refusals.push(r); return r.promise; };
    const refuseAll = () => {
      refusals.forEach((r) => {
        const e = new Error('The SDK runtime is off for work sessions.');
        e.code = -32000;
        r.reject(e);
      });
      refusals = [];
    };
    const startIn = async (repo) => {
      choose(repoSel(), repo);
      await drain();
      type('Bump the deps');
      key(ta(), { metaKey: true });
      await drain();
    };
    if (T.board !== 'new-session') { plus().click(); await drain(); }
    type('');

    // Refused while the draft holds other text: a row for each.
    await startIn('api');
    await startIn('widgets');
    type('Something else');
    refuseAll();
    await drain();
    check('both refusals get a Couldn\'t start row', failedRows().length === 2 && !!rowFor('api') && !!rowFor('widgets'));
    type('');
    rowFor('api').click();
    await drain();
    check('putting the api one back keeps the widgets row',
      ta().value === 'Bump the deps' && repoSel().value === 'api' && failedRows().length === 1 && !!rowFor('widgets'));
    plus().click();
    await drain();
    check('and "+" keeps it too', failedRows().length === 1 && !!rowFor('widgets'));
    dismissAll();
    type('');

    // Refused while the draft is empty: it takes back the one it has the
    // repo for, and the other keeps its row, through "+" as well.
    await startIn('api');
    await startIn('widgets');
    refuseAll();
    await drain();
    check('the empty draft takes back the widgets one, and api keeps its row',
      ta().value === 'Bump the deps' && repoSel().value === 'widgets' && failedRows().length === 1 && !!rowFor('api'));
    plus().click();
    await drain();
    check('"+" doesn\'t drop the api row', failedRows().length === 1 && !!rowFor('api'));
    dismissAll();
    type('');
    check('nothing but spawn-child was called', neverCalled());
  }

  console.log('\nA failed or short repo listing never changes the repo a start goes to');
  {
    const realRepos = server['workspace-repos'];
    const note = () => board.querySelector('.qs-note');
    if (T.board !== 'new-session') { plus().click(); await drain(); }
    calls.length = 0;
    // widgets is the repo used last; this prompt is for api.
    choose(repoSel(), 'api');
    await drain();
    type('Fix the api thing');
    server['workspace-repos'] = () => { throw new Error('rpc: connection closed'); };
    plus().click();
    await drain();
    check('the listing error shows', /Could not list the repos in Corveil/.test(note().textContent) && !note().hidden);
    check('the draft keeps api, and the picker shows it',
      T.draft.repo === 'api' && repoSel().value === 'api' && repoSel().disabled && ta().value === 'Fix the api thing');
    server['workspace-repos'] = realRepos;
    plus().click();
    await drain();
    check('the next listing still has api selected',
      T.draft.repo === 'api' && repoSel().value === 'api' && !repoSel().disabled && note().hidden);
    server['spawn-child'] = () => {
      const e = new Error('The SDK runtime is off for work sessions.');
      e.code = -32000;
      throw e;
    };
    key(ta());
    await drain();
    check('Enter starts it in api', called('spawn-child').length === 1 && called('spawn-child')[0].params.repo === 'api');
    // Refused, it is back in the draft; api is gone from the next listings.
    server['workspace-repos'] = (p) => (p.workspace === 'Corveil'
      ? { workspace: 'Corveil', path: '/dev/Corveil', repos: [{ name: 'widgets', path: '/dev/Corveil/widgets' }] }
      : realRepos(p));
    for (const which of ['the first', 'the second', 'the third']) {
      plus().click();
      await drain();
      check(which + ' listing without api asks for a repo rather than moving the prompt',
        repoSel().value === '' && /Choose a repo/.test(repoSel().textContent)
        && /api is no longer cloned in Corveil/.test(note().textContent) && ta().value === 'Fix the api thing');
      key(ta());
      await drain();
      check('and Enter starts nothing', called('spawn-child').length === 1 && errorBox().textContent === 'Pick a repo first.');
    }
    server['workspace-repos'] = realRepos;
    plus().click();
    await drain();
    check('once api is back, it is selected again', T.draft.repo === 'api' && repoSel().value === 'api' && note().hidden);

    // api is the repo used last now; widgets is picked. An unreadable folder
    // lists no repos, with no error.
    choose(repoSel(), 'widgets');
    server['workspace-repos'] = (p) => ({ workspace: p.workspace, path: '/dev/' + p.workspace, repos: [] });
    plus().click();
    await drain();
    check('an empty listing keeps widgets', T.draft.repo === 'widgets' && /No repos are cloned in Corveil/.test(note().textContent));
    key(ta());
    await drain();
    check('and Enter starts nothing', called('spawn-child').length === 1);
    server['workspace-repos'] = realRepos;
    plus().click();
    await drain();
    check('the full listing after it has widgets selected, not the repo used last',
      T.draft.repo === 'widgets' && repoSel().value === 'widgets' && note().hidden);
    type('');
    check('nothing but spawn-child was called', neverCalled());
  }

  console.log('\n"+" waits out a refresh that a newer one overtakes');
  {
    const realList = server['list-sessions'];
    const answers = [];
    server['list-sessions'] = () => { const r = deferred(); answers.push(r); return r.promise; };
    T.clearCache();
    T.reload();
    calls.length = 0;
    plus().click();
    await drain();
    // A poll starts a newer refresh while "+" waits on its own.
    const poll = T.refreshSessions();
    await drain();
    const answer = () => ({ sessions: currentSessions, flags: { 'threads.quickSpawn': true } });
    for (let i = 0; i < 6 && T.board !== 'new-session'; i++) {
      const open = answers.filter((r) => !r.done);
      if (!open.length) break;
      open[0].done = true;
      open[0].resolve(answer());
      await drain();
    }
    await poll;
    check('no "couldn\'t reach crowd" for an overtaken answer', !doc.querySelector('.modal-dialog-backdrop'));
    check('the draft opens, and no Manager is made', T.board === 'new-session' && called('create-manager').length === 0);
    answers.filter((r) => !r.done).forEach((r) => r.resolve(answer()));
    await drain();
    server['list-sessions'] = realList;
  }

  console.log('\nEnter after crowd answers, before the draft is cleared on screen, sends nothing');
  {
    const realList = server['list-sessions'];
    if (T.board !== 'new-session') { plus().click(); await drain(); }
    calls.length = 0;
    T.opened.length = 0;
    choose(repoSel(), 'widgets');
    await drain();
    type('Fix the font twice');
    // crowd answers at once; the list-sessions after it is slow.
    const list = deferred();
    server['list-sessions'] = () => list.promise;
    server['spawn-child'] = () => ({ session_id: 'dup-1', name: 'widgets-fix-font-twice', agent_started: true });
    key(ta());
    await drain();
    check('crowd has answered, and the box still shows the prompt',
      called('spawn-child').length === 1 && ta().value === 'Fix the font twice');
    key(ta());
    key(ta(), { ctrlKey: true });
    board.querySelector('.qs-send').click();
    await drain();
    check('a second Enter, Ctrl+Enter or Start sends nothing', called('spawn-child').length === 1);
    currentSessions = currentSessions.concat([row('dup-1', { name: 'widgets-fix-font-twice', repo: 'widgets' })]);
    list.resolve({ sessions: currentSessions, flags: { 'threads.quickSpawn': true } });
    server['list-sessions'] = realList;
    await drain();
    check('then the session opens, and the draft is fresh',
      T.opened.join() === 'dup-1' && T.draft.text === '' && !T.draft.busy);
  }

  console.log('\nA workspace gone from the list stays picked until someone picks');
  {
    const realWs = server['workspace-list'];
    const realRepos = server['workspace-repos'];
    const note = () => board.querySelector('.qs-note');
    server['workspace-repos'] = (p) => (p.workspace === 'Lab'
      ? { workspace: 'Lab', path: '/dev/Lab', repos: [{ name: 'api', path: '/dev/Lab/api' }] }
      : realRepos(p));
    if (T.board !== 'new-session') { plus().click(); await drain(); }
    choose(wsSel(), 'Lab');
    await drain();
    choose(repoSel(), 'api');
    type('Lab-only change');
    calls.length = 0;
    // Lab is removed; Corveil, the default, has an api clone too.
    server['workspace-list'] = () => ({ workspaces: [{ id: 'ws-1', name: 'Corveil' }] });
    for (const which of ['the first', 'the second']) {
      plus().click();
      await drain();
      check(which + ' "+" without Lab asks for a workspace rather than moving the prompt',
        T.draft.workspace === 'Lab' && wsSel().value === '' && /Choose a workspace/.test(wsSel().textContent)
        && /Lab is no longer a configured workspace/.test(note().textContent) && repoSel().disabled
        && ta().value === 'Lab-only change');
      key(ta());
      await drain();
      check('and Enter starts nothing', called('spawn-child').length === 0
        && errorBox().textContent === 'Pick a workspace first.');
    }
    check('nothing asks crowd for a gone workspace\'s repos',
      !called('workspace-repos').some((c) => c.params.workspace === 'Lab'));
    server['workspace-list'] = realWs;
    plus().click();
    await drain();
    check('once Lab is back, it and its api are selected again',
      wsSel().value === 'Lab' && repoSel().value === 'api' && note().hidden);
    server['workspace-repos'] = realRepos;
    choose(wsSel(), 'Corveil');
    await drain();
    choose(repoSel(), 'widgets');
    type('');
  }

  console.log('\nA late answer clears the draft only when it holds that very start');
  {
    const lost = () => sidebar.querySelector('.quick-spawn-row.qs-lost');
    const timedOut = () => {
      const e = new Error('rpc timeout: spawn-child (no response in 180s)');
      e.rpcTimeout = true;
      return e;
    };
    let late = null;
    server['spawn-child'] = (params, opts) => { late = opts && opts.onLate; return Promise.reject(timedOut()); };
    if (T.board !== 'new-session') { plus().click(); await drain(); }
    calls.length = 0;
    T.opened.length = 0;

    // Still pending when it answers late.
    choose(repoSel(), 'widgets');
    await drain();
    type('Ship the logs');
    key(ta());
    await drain();
    check('the widgets start timed out: Lost touch, and the draft empty', !!lost() && ta().value === '');
    choose(repoSel(), 'api');
    await drain();
    type('Ship the logs');
    late({ session_id: 'late-1', name: 'widgets-' + T.slug('Ship the logs'), agent_started: true }, null);
    await drain();
    check('the widgets answer leaves the same prompt typed for api',
      ta().value === 'Ship the logs' && repoSel().value === 'api' && !lost() && T.opened.length === 0);

    // Its session arrived first, then it answers late.
    type('');
    choose(repoSel(), 'widgets');
    await drain();
    type('Trim the logs');
    key(ta());
    await drain();
    currentSessions = currentSessions.concat([row('late-2', { name: 'widgets-' + T.slug('Trim the logs'), repo: 'widgets' })]);
    await T.refreshSessions();
    check('its session arriving settles it', !lost() && T.pending.length === 0);
    choose(repoSel(), 'api');
    await drain();
    type('Trim the logs');
    late({ session_id: 'late-2', name: 'widgets-' + T.slug('Trim the logs'), agent_started: true }, null);
    await drain();
    check('the widgets answer leaves the api prompt, and says nothing of starting after all',
      ta().value === 'Trim the logs' && repoSel().value === 'api' && !/started after all/.test(errorBox().textContent));
    type('');
    choose(repoSel(), 'widgets');
    check('nothing but spawn-child was called', neverCalled());
  }

  console.log('\nA connection closed for another message\'s size is a lost answer, not a refusal');
  {
    const lost = () => sidebar.querySelector('.quick-spawn-row.qs-lost');
    const failedRow = () => sidebar.querySelector('.quick-spawn-row.qs-failed');
    // What rpc.js rejects every call still out with after a 1009 close.
    const tooLarge = () => {
      const e = new Error('rpc: spawn-child was too large for the daemon, which closed the connection (1009)');
      e.rpcTooLarge = true;
      e.rpcMethod = 'spawn-child';
      return e;
    };
    if (T.board !== 'new-session') { plus().click(); await drain(); }
    choose(repoSel(), 'widgets');
    await drain();
    calls.length = 0;
    const r = deferred();
    server['spawn-child'] = () => r.promise;
    type('Bump the cache size');
    key(ta(), { metaKey: true });
    await drain();
    r.reject(tooLarge());
    await drain();
    check('a small start caught by it shows Lost touch, not Couldn\'t start', !!lost() && !failedRow());
    currentSessions = currentSessions.concat([row('big-1', { name: 'widgets-' + T.slug('Bump the cache size'), repo: 'widgets' })]);
    await T.refreshSessions();
    check('and its session arriving settles it', !lost() && T.pending.length === 0 && rowIds().includes('big-1'));

    // A prompt too big to fit was the message itself: crowd never read it.
    const huge = 'Paste: ' + 'x'.repeat(1 << 20);
    server['spawn-child'] = () => Promise.reject(tooLarge());
    type(huge);
    key(ta());
    await drain();
    check('a start whose own prompt is over the limit is refused, with the message, and keeps its text',
      ta().value === huge && /was too large/.test(errorBox().textContent) && !lost() && T.pending.length === 0);
    type('');
    check('nothing but spawn-child was called', neverCalled());
  }

  console.log('\nAn agent that didn\'t start is said, even when its answer comes after the row settled');
  {
    const lost = () => sidebar.querySelector('.quick-spawn-row.qs-lost');
    const modal = () => doc.querySelector('.modal-dialog-backdrop');
    const closeModal = async () => { if (modal()) modal().__finish(); await drain(); };
    const warning = 'The agent runner did not come up. Retry with crow start-agent --session <id>.';
    if (T.board !== 'new-session') { plus().click(); await drain(); }
    choose(repoSel(), 'widgets');
    await drain();
    calls.length = 0;

    // On time.
    server['spawn-child'] = () => ({ session_id: 'na-1', name: 'widgets-' + T.slug('Pin the node version'),
      agent_started: false, warning });
    type('Pin the node version');
    key(ta(), { metaKey: true });
    await drain();
    check('an answer on time shows the warning',
      !!modal() && /agent didn’t start/.test(modal().textContent) && modal().textContent.includes(warning));
    await closeModal();

    // The call times out; crowd has listed the session, so the row settles on
    // it; then crowd answers that its agent didn't start.
    let late = null;
    server['spawn-child'] = (params, opts) => {
      late = opts && opts.onLate;
      const e = new Error('rpc timeout: spawn-child (no response in 180s)');
      e.rpcTimeout = true;
      return Promise.reject(e);
    };
    const name = 'widgets-' + T.slug('Pin the python version');
    type('Pin the python version');
    key(ta(), { metaKey: true });
    await drain();
    currentSessions = currentSessions.concat([row('na-2', { name, repo: 'widgets' })]);
    await T.refreshSessions();
    check('the row settles on the session', !lost() && T.pending.length === 0 && !modal());
    late({ session_id: 'na-2', name, agent_started: false, warning }, null);
    await drain();
    check('the late answer still shows the warning',
      !!modal() && /agent didn’t start/.test(modal().textContent) && modal().textContent.includes(warning));
    await closeModal();
    check('nothing but spawn-child was called', neverCalled());
  }

  console.log('\nA draft whose load failed tries again once crowd is back');
  {
    const note = () => board.querySelector('.qs-note');
    const retryBtn = () => Array.from(note().querySelectorAll('button')).find((b) => b.textContent === 'Try again');
    const sendBtn = () => board.querySelector('.qs-send');
    const polls = intervals.filter((i) => i.ms === 20000);
    const poll = async () => { for (const i of polls) i.fn(); await drain(); };
    // /rpc drops and opens again; its deferred refresh runs at once here.
    const reconnect = async () => {
      window.setTimeout = (fn) => { fn(); return 0; };
      try { T.reconnect(); } finally { window.setTimeout = () => 0; }
      await drain();
    };
    const realWs = server['workspace-list'];
    const realRepos = server['workspace-repos'];
    const down = () => { throw new Error('rpc: socket closed before open'); };
    // The draft opened (or #/new-session reloaded) while crowd restarts: it
    // has loaded nothing yet.
    const openWhileDown = async () => {
      Object.assign(T.draft, { workspaces: null, workspace: null, repo: null, repos: {}, loadError: '', text: '' });
      server['workspace-list'] = down;
      plus().click();
      await drain();
    };
    const recovered = () => !note().textContent && note().hidden && wsSel().value === 'Corveil'
      && !wsSel().disabled && !repoSel().disabled && /widgets/.test(repoSel().textContent) && !sendBtn().disabled;
    check('there is a 20 s boards poll to run', polls.length > 0);

    await openWhileDown();
    check('a failed load says so, offers Try again, and the draft is disabled',
      /Could not load workspaces: rpc: socket closed before open/.test(note().textContent) && !!retryBtn()
      && wsSel().disabled && /Loading…/.test(wsSel().textContent) && sendBtn().disabled);
    calls.length = 0;
    await poll();
    check('a poll while crowd is down tries again and still says so',
      called('workspace-list').length === 1 && /Could not load workspaces/.test(note().textContent));
    server['workspace-list'] = realWs;
    await reconnect();
    check('when /rpc is back, the draft loads and can start', recovered());

    await openWhileDown();
    server['workspace-list'] = realWs;
    await poll();
    check('crowd back with no drop seen: the next poll loads it', recovered());

    await openWhileDown();
    server['workspace-list'] = realWs;
    retryBtn().click();
    await drain();
    check('Try again loads it at once', recovered());

    // The workspaces load, but the workspace's repos don't.
    server['workspace-repos'] = down;
    plus().click();
    await drain();
    check('a failed repo listing says so and offers Try again',
      /Could not list the repos in Corveil/.test(note().textContent) && !!retryBtn() && repoSel().disabled);
    server['workspace-repos'] = realRepos;
    await reconnect();
    check('when /rpc is back, the repos load', recovered());

    console.log('\nAn empty draft picks up a workspace or a clone added since');
    const lookBtn = () => Array.from(note().querySelectorAll('button')).find((b) => b.textContent === 'Look again');
    const noClones = (p) => ({ workspace: p.workspace, path: '/dev/' + p.workspace, repos: [] });
    // No workspace yet: the note's Settings link is where one gets added.
    Object.assign(T.draft, { workspaces: null, workspace: null, repo: null, repos: {}, loadError: '', text: '' });
    server['workspace-list'] = () => ({ workspaces: [] });
    plus().click();
    await drain();
    check('no workspaces: the note says so, and that one added shows up; Start is off',
      /No workspaces are configured/.test(note().textContent)
      && /shows up here once it is added/.test(note().textContent) && sendBtn().disabled);
    calls.length = 0;
    await poll();
    check('a poll while there are still none looks again',
      called('workspace-list').length === 1 && /No workspaces are configured/.test(note().textContent));
    server['workspace-list'] = realWs;
    await poll();
    check('once one is added, the next poll offers it', recovered());

    // Corveil has no clone yet.
    server['workspace-repos'] = noClones;
    plus().click();
    await drain();
    check('no clones: the note says so, and that one cloned shows up, with Look again',
      /No repos are cloned in Corveil/.test(note().textContent)
      && /shows up here once it is cloned/.test(note().textContent) && !!lookBtn() && repoSel().disabled);
    server['workspace-repos'] = realRepos;
    await reconnect();
    check('once one is cloned, a reconnect offers it', recovered());
    server['workspace-repos'] = noClones;
    plus().click();
    await drain();
    server['workspace-repos'] = realRepos;
    lookBtn().click();
    await drain();
    check('Look again offers it at once', recovered());

    calls.length = 0;
    await poll();
    await reconnect();
    check('a draft that loaded is not loaded again by a poll or a reconnect',
      !called('workspace-list').length && !called('workspace-repos').length);
    check('nothing but reads was called', neverCalled() && !called('spawn-child').length);
  }

  console.log('\nIn a session\'s composer, ⌘/Ctrl+Enter still queues');
  {
    calls.length = 0;
    const root = doc.createElement('div');
    const form = doc.createElement('form');
    const input = doc.createElement('textarea');
    const send = doc.createElement('button');
    form.append(input, send);
    root.append(form);
    doc.body.append(root);
    T.mountComposer(root, form, input, send);
    input.value = 'and then the tests';
    key(input, { metaKey: true });
    key(input, { ctrlKey: true });
    await drain();
    check('⌘+Enter and Ctrl+Enter queue the message',
      T.agentSends.length === 2 && T.agentSends.every((o) => o.queue === true));
    check('and start no session', called('spawn-child').length === 0);
  }

  console.log('\nFlag off again: "+" is the New Manager');
  {
    quickOn = false;
    await T.refreshSessions();
    calls.length = 0;
    plus().click();
    await drain();
    check('the flag rides list-sessions: "+" takes the Manager fast path', called('create-manager').length === 1);
    check('and no spawn-child', called('spawn-child').length === 0);
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall ok');
  process.exit(failed ? 1 : 0);
})();
