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
//     SKILL.md, then links the new Manager to the session's id; no rpc names
//     the idle session, so nothing is sent into it;
//   - every press is a fresh check: a second one starts another Manager, and
//     the menu offers the latest live one as Open earlier catch-up, found by
//     the session's id, never its name (two sessions can share a name);
//   - a row the sidebar shows as settled or snoozed draws no button.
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
  set settleFlag(v){ threadsSettleOn = v; },
  set snoozeFlag(v){ threadsSnoozeOn = v; },
  linkURL(s){ return catchUpLinkURL(s); },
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
    const linked = (id, name, extra) => Object.assign({
      id, name, kind: 'manager', status: 'active',
      links: [{ label: 'Catch up: ' + s.name, url: 'crow://session/' + ID, type: 'custom' }],
    }, extra || {});
    stubRpc({
      'create-manager': (p) => {
        listed = { sessions: [s, linked(NEW_ID, p.name)], flags: { 'skills.catchUp': true } };
        return { session_id: NEW_ID, name: p.name, seeded: true };
      },
    });
    listed = { sessions: [s], flags: { 'skills.catchUp': true } };
    T.render([s]);
    check('no earlier catch-up: the menu has only Catch up…',
      labels(s).includes('Catch up…') && !labels(s).includes('Open earlier catch-up'));
    sidebar.querySelector('.row-catch-up').click();
    await drain();
    const card = window.document.querySelector('.new-manager-card');
    check('the New Manager dialog opens', !!card);
    check('titled for the session',
      card && card.querySelector('.text-prompt-title').textContent === 'Catch up on crow-1829-catch-up');
    check('its hint says nothing is sent into the session',
      card && /Nothing is sent into crow-1829-catch-up/.test(card.textContent));
    check('and mentions no earlier catch-up', card && !/earlier catch-up/.test(card.textContent));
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
    const link = calls.find((c) => c.method === 'add-link');
    check('the new Manager is linked to the session by its id',
      link && link.params.session_id === NEW_ID && link.params.url === 'crow://session/' + ID
        && link.params.type === 'custom');
    check('the link goes after the create',
      calls.findIndex((c) => c.method === 'add-link') > calls.findIndex((c) => c.method === 'create-manager'));
    check('no rpc is sent to the idle session',
      !calls.some((c) => c.params && c.params.session_id === ID));
    check('no send, todo-talk or runtime switch at all',
      !calls.some((c) => ['send', 'todo-talk', 'set-runtime'].includes(c.method)));
    check('the new Manager is opened', selected === NEW_ID);

    // The earlier one is in the menu; Catch up… is still a fresh check.
    const NEXT_ID = '66666666-7777-8888-9999-000000000000';
    T.sessions = [s, linked(NEW_ID, 'catch up crow-1829-catch-up')];
    check('the menu now offers Open earlier catch-up', labels(s).includes('Open earlier catch-up'));
    check('and still Catch up…', labels(s).includes('Catch up…'));
    selected = null;
    T.menuItems(s).find((i) => i.label === 'Open earlier catch-up').action();
    check('Open earlier catch-up opens that Manager', selected === NEW_ID);
    stubRpc({
      'create-manager': (p) => ({ session_id: NEXT_ID, name: p.name, seeded: true }),
      'list-sessions': () => ({ sessions: T.sessions, flags: { 'skills.catchUp': true } }),
    });
    T.catchUp(s);
    await drain();
    const again = window.document.querySelector('.new-manager-card');
    check('a second press opens the dialog again (a fresh check)', !!again);
    check('its hint names the earlier catch-up still open',
      again && /An earlier catch-up, “catch up crow-1829-catch-up”, is still open/.test(again.textContent));
    Array.from(again.querySelectorAll('button')).find((b) => b.textContent === 'Start catch-up').click();
    await drain();
    const second = calls.find((c) => c.method === 'create-manager');
    check('it starts a new Manager', !!second);
    check('named apart from the earlier one', second && second.params.name === 'catch up crow-1829-catch-up (2)');

    // The latest live one wins; a finished one doesn't count.
    T.sessions = [s, linked(NEW_ID, 'catch up crow-1829-catch-up'), linked(NEXT_ID, 'catch up crow-1829-catch-up (2)')];
    selected = null;
    T.menuItems(s).find((i) => i.label === 'Open earlier catch-up').action();
    check('Open earlier catch-up opens the latest one', selected === NEXT_ID);
    T.sessions = [s, linked(NEW_ID, 'catch up crow-1829-catch-up', { status: 'completed' })];
    check('a completed catch-up Manager is not offered', !labels(s).includes('Open earlier catch-up'));
  }

  console.log('\ncrow#1829 two sessions with the same name');
  {
    T.flag = true;
    const A = 'AAAAAAAA-0000-0000-0000-000000000001';
    const B = 'BBBBBBBB-0000-0000-0000-000000000002';
    const a = work(A, { name: 'fix-login', worktree_path: '/Users/me/Dev/One/app-1-fix-login' });
    const b = work(B, { name: 'fix-login', worktree_path: '/Users/me/Dev/Two/app-2-fix-login' });
    const aManager = {
      id: 'CCCCCCCC-0000-0000-0000-000000000003', name: 'catch up fix-login', kind: 'manager', status: 'active',
      links: [{ label: 'Catch up: fix-login', url: 'crow://session/' + A, type: 'custom' }],
    };
    T.sessions = [a, b, aManager];
    check('the first session sees its catch-up', labels(a).includes('Open earlier catch-up'));
    check('the second, with the same name, does not', !labels(b).includes('Open earlier catch-up'));
    // A Manager that only shares the name, with no link, is no catch-up of either.
    T.sessions = [a, b, Object.assign({}, aManager, { links: [] })];
    check('a Manager matched by name alone is not a catch-up', !labels(a).includes('Open earlier catch-up'));
    stubRpc({ 'create-manager': (p) => ({ session_id: 'DDDDDDDD-0000-0000-0000-000000000004', name: p.name }) });
    T.sessions = [a, b, aManager];
    T.catchUp(b);
    await drain();
    const card = window.document.querySelector('.new-manager-card');
    check('pressing it on the second opens the dialog, not the first one\'s Manager', !!card);
    check('without naming the first one\'s catch-up as its own', card && !/earlier catch-up/.test(card.textContent));
    Array.from(card.querySelectorAll('button')).find((b2) => b2.textContent === 'Start catch-up').click();
    await drain();
    const link = calls.find((c) => c.method === 'add-link');
    check('the new Manager is linked to the second session\'s id', link && link.params.url === 'crow://session/' + B);
  }

  console.log('\ncrow#1829 settled and snoozed rows');
  {
    T.flag = true;
    const now = Date.now();
    const SETTLED = new Date(now - DAY).toISOString();
    const UNTIL = new Date(now + DAY).toISOString();
    T.settleFlag = true;
    T.snoozeFlag = true;
    check('a settled row draws no button', !T.rowOffered(work('a', { settled_at: SETTLED }), now));
    check('a snoozed row draws no button', !T.rowOffered(work('a', { snoozed_until: UNTIL }), now));
    check('its menu still has Catch up…', labels(work('a', { settled_at: SETTLED })).includes('Catch up…'));
    T.settleFlag = false;
    T.snoozeFlag = false;
    check('with threads.settle off, a leftover settled_at doesn\'t hide it',
      T.rowOffered(work('a', { settled_at: SETTLED }), now));
    check('with threads.snooze off, a leftover snoozed_until doesn\'t hide it',
      T.rowOffered(work('a', { snoozed_until: UNTIL }), now));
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
