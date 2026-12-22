const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// crow#1829: Catch up on an idle work session (session-catch-up.js), behind
// the skills.catchUp trial flag. Runs the real client scripts under jsdom
// against a stubbed rpc:
//   - with the flag off there is no Catch up item and no row button, however
//     idle the session;
//   - with it on, an open work session's menu has Catch up…, and an active or
//     paused work row idle 3 days or more (by context.last_request_at) draws a
//     Catch up button; Managers, reviews, jobs, finished sessions, in-review
//     rows, fresh rows and rows with no recorded model call get none;
//   - list-sessions' flags turn it on and off, and the rows follow;
//   - pressing it opens the New Manager dialog with the session's own
//     workspace preselected, and Start calls create-manager with the name and
//     a brief that runs `/crow-catch-up --session <id>` and points at the
//     SKILL.md; no rpc names the idle session, so nothing is sent into it;
//   - with a live catch-up Manager for the session, it goes there instead.
const epilogue = `
;globalThis.__t = {
  menuItems(s){ return sessionMenuItems(s); },
  render(list){ sessions = list; sessionsLoaded = true; selectionMode = false; lastSidebarSig = null; renderSidebar(); },
  rerender(list){ sessions = list; renderSidebar(); },
  rowOffered(s, now){ return catchUpRowOffered(s, now); },
  brief(s){ return catchUpBrief(s); },
  workspaceHint(s){ return catchUpWorkspaceHint(s); },
  managerName(s){ return catchUpManagerName(s); },
  catchUp(s){ return catchUpSession(s); },
  refreshSessions(){ return refreshSessions(); },
  set flag(v){ skillsCatchUpOn = v; },
  get flag(){ return skillsCatchUpOn; },
  get sessions(){ return sessions; },
  set sessions(v){ sessions = v; },
  set rpc(v){ rpc = v; },
  set selection(v){ selectionMode = v; },
  set selectSession(v){ selectSession = v; },
  CATCH_UP_SKILL_PATH,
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
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.requestAnimationFrame = () => 0;
window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }

// jsdom has no xterm, so the real selectSession can't mount a terminal here:
// record which session it was asked to open.
let selected = null;
T.selectSession = (id) => { selected = id; };

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
function flush() { return new Promise((resolve) => setImmediate(resolve)); }
async function drain() { for (let i = 0; i < 12; i++) await flush(); }

const DAY = 86400 * 1000;
const ago = (days) => new Date(Date.now() - days * DAY).toISOString().replace(/\.\d+Z$/, 'Z');
const ID = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
function work(id, extra) {
  return Object.assign({
    id, name: id, status: 'active', kind: 'work', agent_kind: 'claude-code', agent_runtime: 'terminal',
    worktree_path: '/Users/me/Dev/RadiusMethod/crow-1829-catch-up', links: [],
    context: { last_request_at: ago(5), idle_seconds: 5 * 86400 },
  }, extra || {});
}
const labels = (s) => T.menuItems(s).filter((i) => !i.sep).map((i) => i.label);
const hasCatchUpItem = (s) => labels(s).some((l) => /catch.up/i.test(l));
const sidebar = window.document.getElementById('sidebar');
const buttonRows = () => Array.from(sidebar.querySelectorAll('.row-catch-up'))
  .map((b) => b.closest('.session-row').dataset.sessionId);

// A stubbed rpc that records every call, answers the dialog's reads, and
// answers list-sessions from `listed`.
let calls = [];
let listed = { sessions: [], flags: {} };
function stubRpc(extra) {
  calls = [];
  T.rpc = async (method, params) => {
    calls.push({ method, params: params || {} });
    if (extra && extra[method]) return extra[method](params || {});
    switch (method) {
      case 'list-sessions': return listed;
      case 'list-agents': return { agents: [{ kind: 'claude-code', name: 'Claude Code', default: true }] };
      case 'workspace-list': return { workspaces: [{ id: 'w1', name: 'Other' }, { id: 'w2', name: 'radiusmethod' }] };
      case 'agents-get': return { agents: { effective: { manager: 'claude-code' } } };
      case 'defaults-get': return { defaults: { manager_workspace: 'Other' } };
      default: return {};
    }
  };
}

(async () => {
  console.log('crow#1829 flag off: nothing changes');
  {
    T.flag = false;
    const list = [work('a', { context: { last_request_at: ago(30) } }), work('b')];
    check('no Catch up item in a work session menu', !hasCatchUpItem(list[0]));
    T.render(list);
    check('no Catch up button on an idle row', buttonRows().length === 0);
  }

  console.log('\ncrow#1829 flag on: the menu item');
  {
    T.flag = true;
    check('an active work session has Catch up…', labels(work('a')).includes('Catch up…'));
    check('a paused one does', hasCatchUpItem(work('a', { status: 'paused' })));
    check('an in-review one does', hasCatchUpItem(work('a', { status: 'inReview' })));
    check('a fresh one does too (the menu is not gated on idle time)',
      hasCatchUpItem(work('a', { context: { last_request_at: ago(0) } })));
    check('a completed one does not', !hasCatchUpItem(work('a', { status: 'completed' })));
    check('an archived one does not', !hasCatchUpItem(work('a', { status: 'archived' })));
    check('a review session does not', !hasCatchUpItem(work('a', { kind: 'review' })));
    check('a job does not', !hasCatchUpItem(work('a', { kind: 'job' })));
    check('a Manager does not', !hasCatchUpItem(work('a', { kind: 'manager' })));
  }

  console.log('\ncrow#1829 flag on: the row button');
  {
    T.flag = true;
    const now = Date.now();
    check('idle 5 days: offered', T.rowOffered(work('a'), now));
    check('idle 3 days and a minute: offered',
      T.rowOffered(work('a', { context: { last_request_at: ago(3 + 1 / 1440) } }), now));
    check('idle 2 days: not offered',
      !T.rowOffered(work('a', { context: { last_request_at: ago(2) } }), now));
    check('no last_request_at: idle_seconds is the fallback',
      T.rowOffered(work('a', { context: { idle_seconds: 4 * 86400 } }), now));
    check('no context: not offered', !T.rowOffered(work('a', { context: null }), now));
    check('paused and idle: offered', T.rowOffered(work('a', { status: 'paused' }), now));
    check('in review and idle: not offered (as --stale lists it)',
      !T.rowOffered(work('a', { status: 'inReview' }), now));
    check('a Manager idle for days: not offered', !T.rowOffered(work('a', { kind: 'manager' }), now));

    const list = [
      work('old'),
      work('fresh', { context: { last_request_at: ago(1) } }),
      work('mgr', { kind: 'manager' }),
      work('rev', { kind: 'review' }),
      work('done', { status: 'completed' }),
    ];
    T.render(list);
    check('only the idle active work row draws the button', buttonRows().join() === 'old');
    const btn = sidebar.querySelector('.row-catch-up');
    check('the button reads Catch up', btn && btn.textContent === 'Catch up');
    check('it says why it is there', btn && /3 days/.test(btn.title));
    T.selection = true;
    T.rerender(list);
    check('no button in selection mode', buttonRows().length === 0);
    T.selection = false;
  }

  console.log('\ncrow#1829 list-sessions flags drive it');
  {
    stubRpc();
    const list = [work('old')];
    listed = { sessions: list, flags: { 'skills.catchUp': false } };
    T.flag = true;
    T.render(list);
    await T.refreshSessions();
    await drain();
    check('flag off in the payload: off here', T.flag === false);
    check('and the row loses its button', buttonRows().length === 0);
    listed = { sessions: [work('old')], flags: { 'skills.catchUp': true } };
    await T.refreshSessions();
    await drain();
    check('flag on in the payload: on here', T.flag === true);
    check('and the row draws its button again', buttonRows().join() === 'old');
  }

  console.log('\ncrow#1829 the brief and the Manager');
  {
    const s = work(ID, { name: 'crow-1829-catch-up' });
    const brief = T.brief(s);
    check('the brief runs the skill on the session',
      brief.split('\n').includes('/crow-catch-up --session ' + ID));
    check('it names the installed SKILL.md for other harnesses', brief.includes(T.CATCH_UP_SKILL_PATH));
    check('it says to send nothing into the session', /send nothing into it/.test(brief));
    check('the Manager is named after the session', T.managerName(s) === 'catch up crow-1829-catch-up');
    check('the workspace is the worktree\'s parent folder', T.workspaceHint(s) === 'RadiusMethod');
    check('no worktree: no workspace hint', T.workspaceHint(work('x', { worktree_path: null })) === null);
  }

  console.log('\ncrow#1829 pressing Catch up');
  {
    T.flag = true;
    const s = work(ID, { name: 'crow-1829-catch-up' });
    const NEW_ID = '11111111-2222-3333-4444-555555555555';
    const manager = { id: NEW_ID, name: 'catch up crow-1829-catch-up', kind: 'manager', status: 'active' };
    stubRpc({
      'create-manager': () => {
        listed = { sessions: [s, manager], flags: { 'skills.catchUp': true } };
        return { session_id: NEW_ID, name: manager.name, seeded: true };
      },
    });
    listed = { sessions: [s], flags: { 'skills.catchUp': true } };
    T.render([s]);
    sidebar.querySelector('.row-catch-up').click();
    await drain();
    const card = window.document.querySelector('.new-manager-card');
    check('the New Manager dialog opens', !!card);
    check('titled for the session',
      card && card.querySelector('.text-prompt-title').textContent === 'Catch up on crow-1829-catch-up');
    check('its hint says nothing is sent into the session',
      card && /Nothing is sent into crow-1829-catch-up/.test(card.textContent));
    const ws = card && card.querySelectorAll('select')[1];
    check('the session\'s workspace is preselected over the default (case-insensitive)',
      ws && ws.value === 'radiusmethod');
    check('nothing is created before Start', !calls.some((c) => c.method === 'create-manager'));
    const start = Array.from(card.querySelectorAll('button')).find((b) => b.textContent === 'Start catch-up');
    start.click();
    await drain();
    const create = calls.find((c) => c.method === 'create-manager');
    check('Start creates the Manager', !!create);
    check('named after the session', create && create.params.name === 'catch up crow-1829-catch-up');
    check('in the session\'s workspace', create && create.params.workspace === 'radiusmethod');
    check('seeded with the catch-up brief',
      create && create.params.prompt.includes('/crow-catch-up --session ' + ID));
    check('no rpc is sent to the idle session',
      !calls.some((c) => c.method !== 'create-manager' && c.params && c.params.session_id === ID));
    check('no send, todo-talk or runtime switch at all',
      !calls.some((c) => ['send', 'todo-talk', 'set-runtime'].includes(c.method)));
    check('the new Manager is opened', selected === NEW_ID);

    // A second press goes to the live Manager.
    calls = [];
    check('the menu now says Go to catch-up', labels(s).includes('Go to catch-up'));
    T.catchUp(s);
    await drain();
    check('a second press opens no dialog', !window.document.querySelector('.new-manager-card'));
    check('and creates nothing', !calls.some((c) => c.method === 'create-manager'));
    check('it goes to the live catch-up Manager', selected === NEW_ID);

    // A finished catch-up Manager doesn't count.
    T.sessions = [s, Object.assign({}, manager, { status: 'completed' })];
    check('a completed catch-up Manager: Catch up… again', labels(s).includes('Catch up…'));
  }

  console.log('\ncrow#1829 an unknown workspace falls back to the default');
  {
    T.flag = true;
    stubRpc();
    T.sessions = [];
    const s = work('w', { worktree_path: '/Users/me/Dev/Elsewhere/repo-1' });
    T.catchUp(s);
    await drain();
    const card = window.document.querySelector('.new-manager-card');
    const ws = card && card.querySelectorAll('select')[1];
    check('the default workspace is preselected', ws && ws.value === 'Other');
    const cancel = card && Array.from(card.querySelectorAll('button')).find((b) => b.textContent === 'Cancel');
    if (cancel) cancel.click();
    await drain();
    check('Cancel creates nothing', !calls.some((c) => c.method === 'create-manager'));
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall ok');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.log('FATAL', e && e.stack || e); process.exit(1); });
