const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');
const { withNeeds, withNeedsAll } = require('./needs-fixture');

// Sidebar grouping/dedup regression tests (CROW-877). Runs the REAL app.js in a
// jsdom VM and drives `groupSessions` directly — the pure section-assignment
// helper behind renderSidebar. Same loader shape as row.test.js / board.test.js.
const epilogue = `
;globalThis.__t = {
  groupSessions(list, now){ return groupSessions(list, now); },
  // crow#1813: drive the real renderSidebar for the "No sessions" and
  // multi-select checks.
  render(list, { selecting = false } = {}){
    sessions = list; sessionsLoaded = true; selectionMode = selecting;
    selectedSessionIDs.clear(); lastSidebarSig = null; renderSidebar();
  },
  get selectedSessionIDs(){ return selectedSessionIDs; },
  // crow#1819: what runs, first under Working.
  track(list, now){ trackWorkingHolds(list, now); },
  isRunning(s, now){ return isRunning(s, now); },
  setNow(ms){ Date.now = () => ms; },
  // Re-render with the sessions as they are, as a poll would.
  repaint(list){ sessions = list; renderSidebar(); },
  setRpc(fn){ rpc = fn; },
  refreshSessions(){ return refreshSessions(); },
  // crow#1987: the four headings.
  get folded(){ return [...sectionsFolded]; },
  setFolded(title, v){ setSectionFolded(title, v); },
  loadFoldedSections(){ return [...loadFoldedSections()]; },
  SECTIONS_FOLDED_KEY,
  inboxCount(){ return inboxCount(); },
  managersOnTop(list){ return managersOnTop(list).map((f) => f.map((s) => s.id)); },
  stateWord(s){ return sessionStateView(s).word; },
  reviewLineText(s){ return reviewLineText(s); },
  setLive(v){ liveById = v; },
  onFailingJobs(v){ inboxOnFailingJobs(v); },
  onMergeAlerts(v){ inboxOnMergeAlerts(v); },
  // crow#1984: sessions nested under the session that started them.
  select(id){ selectedId = id; },
  groupPill(rows){ return groupPill(rows); },
  sessionRow(s){ return sessionRow(s); },
  activityIndicator(s){ return activityIndicator(s); },
  menuLabels(s){ return sessionMenuItems(s).filter((it) => !it.sep).map((it) => it.label); },
  get nestedCollapsedIDs(){ return [...nestedCollapsed]; },
  NESTED_COLLAPSED_KEY,
  // crow#2032: a session this page deleted.
  withoutSession(list, id){ return withoutSession(list, id); },
  // crow#1828: a snoozed session.
  snoozeBadgeView(s, now){ return snoozeBadgeView(s, now); },
  snoozeTimeLabel(until, now){ return snoozeTimeLabel(until, now); },
  set selected(id){ selectedId = id; },
  markOpenSessionSeen(){ markOpenSessionSeen(); },
};
`;
const appjs = loadClientSource() + epilogue;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="sidebar"></div><div id="board"></div><div id="header"></div>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.setInterval = () => 0;
// Recorded, never fired on their own: the repaint when a
// terminal row's hold ends (crow#1819) is fired by hand.
const timeouts = [];
window.setTimeout = (fn, ms) => { timeouts.push({ fn, ms }); return timeouts.length; };
window.clearTimeout = () => {};
window.requestAnimationFrame = () => 0;
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(appjs, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run (app.js threw before it)'); process.exit(2); }
// Rows as crowd sends them: with what each needs you for.
for (const name of ['groupSessions', 'render', 'track', 'repaint', 'groupPill', 'managersOnTop']) {
  const real = T[name];
  T[name] = (list, ...rest) => real(withNeedsAll(list), ...rest);
}
for (const name of ['sessionRow', 'activityIndicator', 'menuLabels', 'isRunning', 'stateWord']) {
  const real = T[name];
  T[name] = (s, ...rest) => real(withNeeds(s), ...rest);
}

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };

// Map the grouped output to { title -> [ids] } for concise assertions.
function groupsOf(list) {
  const out = {};
  for (const g of T.groupSessions(list)) out[g.title] = g.rows.map((s) => s.id);
  return out;
}
// Flat count of every rendered row across all sections.
function rowCount(list) {
  return T.groupSessions(list).reduce((n, g) => n + g.rows.length, 0);
}
// Every id in a section (survivors + PR-collapsed rows), as the switcher orders them.
function allIdsFor(list, title) {
  const g = T.groupSessions(list).find((x) => x.title === title);
  return g ? g.allIds : [];
}

const PR = (n) => `https://github.com/corveil/crow/pull/${n}`;
const prLink = (n) => [{ label: `PR #${n}`, url: PR(n), type: 'pr' }];

console.log('CROW-877 sidebar grouping:');

// 1. A review session that is also inReview has one row.
{
  const s = { id: 'r1', kind: 'review', status: 'inReview', links: prLink(1) };
  check('a review in review is one row, in Working', groupsOf([s]).Working.join() === 'r1' && rowCount([s]) === 1);
}

// 2. A live work session is NEVER hidden by an open review clone for the same
//    PR: only finished rows collapse (CROW-877 review, Red 1).
{
  const work = { id: 'w2', kind: 'work', status: 'active', links: prLink(2) };
  const rev = { id: 'v2', kind: 'review', status: 'active', links: prLink(2) };
  check('a live work session is never hidden by its open review', groupsOf([work, rev]).Working.join() === 'w2,v2');
}

// 2b. Nor does the finished clone of its PR hide one that is set aside.
{
  const work = { id: 'w2b', kind: 'work', status: 'active', snoozed_until: '9999-12-31T23:59:59.000Z', links: prLink(12) };
  const rev = { id: 'v2b', kind: 'review', status: 'completed', links: prLink(12) };
  const g = groupsOf([work, rev]);
  check('a snoozed work row and the completed review of its PR both render', g.Later.join() === 'w2b' && g.Done.join() === 'v2b');
}

// 3. Once the review closes, the work row represents the PR.
{
  const work = { id: 'w3', kind: 'work', status: 'completed', links: prLink(3) };
  const rev = { id: 'v3', kind: 'review', status: 'completed', links: prLink(3) };
  const g = groupsOf([work, rev]);
  check('closed review yields to the work row in Done',
    (g.Done || []).includes('w3') && !(g.Done || []).includes('v3'));
  check('merged PR renders one Done row', rowCount([work, rev]) === 1);
}

// 4. Pile-up of identical completed review clones collapses to one row.
{
  const clones = [1, 2, 3].map((i) => ({ id: `c${i}`, kind: 'review', status: 'completed', links: prLink(4) }));
  check('N completed review clones for one PR collapse to a single row', rowCount(clones) === 1);
}

// 5. Duplicate session ids render once.
{
  const dup = [
    { id: 'd5', kind: 'work', status: 'active' },
    { id: 'd5', kind: 'work', status: 'active' },
  ];
  check('duplicate ids dedup to one row', rowCount(dup) === 1);
}

// 6. Distinct PRs are never collapsed together.
{
  const a = { id: 'a6', kind: 'review', status: 'active', links: prLink(6) };
  const b = { id: 'b6', kind: 'review', status: 'active', links: prLink(7) };
  check('different PRs stay as separate rows', rowCount([a, b]) === 2);
}

// 7. Sessions without a PR link are never collapsed and keep their section.
{
  const a = { id: 'n7', kind: 'work', status: 'active' };
  const b = { id: 'm7', kind: 'work', status: 'active' };
  const g = groupsOf([a, b]);
  check('PR-less work rows both render', g.Working.length === 2);
}

// 8. Managers drop out of the grouped output (rendered separately by renderSidebar).
{
  const mgr = { id: 'mg8', kind: 'manager', status: 'inReview' };
  check('manager sessions are excluded from all groups', rowCount([mgr]) === 0);
}

// 9. Two LIVE sessions for one PR in the same section are never collapsed — a
//    manual "Start Review" racing the auto-review clone lands two open reviews
//    side by side, and hiding either would strand a running agent (CROW-877
//    review, Yellow 1). Collapse is gated to terminal rows only.
{
  const r1 = { id: 'live1', kind: 'review', status: 'active', links: prLink(9) };
  const r2 = { id: 'live2', kind: 'review', status: 'inReview', links: prLink(9) };
  check('a live session is never collapsed away', rowCount([r1, r2]) === 2);
}

// 10. Two independent WORK/JOB sessions sharing a PR are never collapsed — only
//     a review-clone pair folds. Two completed work sessions on one PR (a
//     follow-up session, or a manual `add-link`) would otherwise silently lose
//     one, worktree and branch stranded on disk (CROW-877 review, Yellow 2).
{
  const w1 = { id: 'ww1', kind: 'work', status: 'completed', links: prLink(10) };
  const w2 = { id: 'ww2', kind: 'work', status: 'archived', links: prLink(10) };
  const g = groupsOf([w1, w2]);
  check('two work rows for one PR both render (not a clone pair)',
    (g.Done || []).includes('ww1') && (g.Done || []).includes('ww2'));
  check('work+work sharing a PR is never collapsed', rowCount([w1, w2]) === 2);
}

// 11. A collapsed review clone renders no row, but stays in the section's
//     `allIds`, and is a row again once the survivor is deleted, so it can
//     still be deleted from the sidebar (CROW-877 review, Yellow 3).
{
  const work = { id: 'w11', kind: 'work', status: 'completed', links: prLink(11) };
  const clone = { id: 'c11', kind: 'review', status: 'completed', links: prLink(11) };
  check('merged PR renders only the work row', rowCount([work, clone]) === 1);
  const ids = allIdsFor([work, clone], 'Done');
  check('allIds still has the collapsed review clone',
    ids.includes('w11') && ids.includes('c11'));
  check('deleting the work row brings the clone back as a row', groupsOf([clone]).Done.join() === 'c11');
}

// 12. A failed review is finished and still needs you: it never folds away.
{
  const work = { id: 'w12', kind: 'work', status: 'completed', links: prLink(13) };
  const rev = { id: 'v12', kind: 'review', status: 'completed', review_failure: 'no verdict', links: prLink(13) };
  const g = groupsOf([work, rev]);
  check('a review that failed is under Needs you, not folded into Done', g['Needs you'].join() === 'v12' && g.Done.join() === 'w12');
}

console.log('\ncrow#1987 four headings, and a place for every session:');
const INDEFINITE = '9999-12-31T23:59:59.000Z';
{
  const statuses = ['active', 'paused', 'inReview', 'completed', 'archived'];
  let misplaced = 0;
  for (const kind of ['work', 'job', 'review']) for (const status of statuses) for (const snoozed_until of [null, INDEFINITE]) {
    for (const attention of [null, 'question']) {
      const s = { id: 'x', kind, status, snoozed_until, attention };
      const groups = T.groupSessions([s]);
      const over = status === 'completed' || status === 'archived';
      const want = over ? 'Done' : snoozed_until ? 'Later' : attention ? 'Needs you' : 'Working';
      if (groups.length !== 1 || groups[0].title !== want || groups[0].rows.length !== 1) misplaced++;
    }
  }
  check('every kind and status lands under exactly one of the four', misplaced === 0);
  const titles = T.groupSessions([
    { id: 'd', kind: 'work', status: 'completed' }, { id: 'l', kind: 'work', status: 'active', snoozed_until: INDEFINITE },
    { id: 'w', kind: 'job', status: 'active' }, { id: 'n', kind: 'review', status: 'inReview', attention: 'question' },
  ]).map((g) => g.title).join();
  check('in this order: Needs you, Working, Later, Done', titles === 'Needs you,Working,Later,Done');
  const needs = (kind) => ({ id: kind, name: kind, kind: kind === 'review_failed' ? 'review' : 'work',
    status: kind === 'review_failed' ? 'completed' : 'inReview', needs_you: [{ kind, message: 'm', since: null }] });
  const kinds = ['question', 'approval', 'plan', 'attention', 'run_failed', 'agent_exited', 'review_failed', 'merge_ask',
    'merge_blocked', 'rebase_stuck', 'review_stopped', 'second_pr'];
  check('whatever crowd says it needs you for puts it under Needs you',
    groupsOf(kinds.map(needs))['Needs you'].length === kinds.length);
  check('a notice that the agent is at its prompt does not', groupsOf([{ id: 'g', kind: 'work', status: 'active', attention: 'idle_prompt' }]).Working.join() === 'g');
  T.render([]);
  check('an empty list still says "No sessions"', !!window.document.querySelector('#sidebar .empty'));
  const word = (over) => T.stateWord(Object.assign({ id: 'x', kind: 'work', status: 'active' }, over));
  check('the header and the switcher say the state in a word', [word({ attention: 'question' }), word({ activity: 'working' }), word({}),
    word({ snoozed_until: INDEFINITE }), word({ status: 'archived' })].join() === 'Needs you,Working,Idle,Later,Done');
}

// ---------------------------------------------------------------------------
// crow#1819: what runs comes first under Working, in inbox order.
// ---------------------------------------------------------------------------
const T0 = Date.parse('2026-12-20T15:00:00Z');
const at = (sec) => new Date(T0 + sec * 1000).toISOString();
const term = (id, over) => Object.assign({ id, name: id, kind: 'work', status: 'active', agent_kind: 'claude-code',
  agent_runtime: 'terminal', activity: 'idle', agent_state: 'idle', inbox_at: at(0) }, over);
const sdk = (id, over) => term(id, Object.assign({ agent_runtime: 'sdk', pending_request: null }, over));
const WORKING_TERM = { activity: 'working', agent_state: 'working' };
const WORKING_SDK = { activity: 'working', agent_state: 'working', working_since: at(0) };
const titlesOf = (list, now) => T.groupSessions(list, now).map((g) => g.title).join(',');
const groupsAt = (list, now) => {
  const out = {};
  for (const g of T.groupSessions(list, now)) out[g.title] = g.rows.map((s) => s.id);
  return out;
};

(async () => {
  const running = (list, now) => withNeedsAll(list).filter((s) => T.isRunning(s, now)).map((s) => s.id);

  console.log('\ncrow#1819 what runs comes first under Working, then the idle ones');
  {
    const list = [
      term('idle', { inbox_at: at(90) }),
      term('busy', Object.assign({ inbox_at: at(1) }, WORKING_TERM)),
      sdk('sdkBusy', Object.assign({ inbox_at: at(2) }, WORKING_SDK)),
      sdk('sdkIdle', { inbox_at: at(80) }),
      { id: 'job', name: 'job', kind: 'job', status: 'active', activity: 'working', agent_state: 'working', inbox_at: at(3) },
      term('inrev', { status: 'inReview', inbox_at: at(85) }),
    ];
    const g = groupsAt(list, T0);
    check('one heading, whatever their kind and status', titlesOf(list, T0) === 'Working');
    check('running rows first, newest first in each part', g.Working.join(' ') === 'job sdkBusy busy idle inrev sdkIdle');
    check('Working\'s allIds are its rows', T.groupSessions(list, T0)[0].allIds.length === list.length);
    const extra = { id: 'mgr', name: 'm', kind: 'manager', status: 'active', activity: 'working' };
    check('a Manager that needs nothing is in no section', !T.groupSessions([extra], T0).length);
  }

  console.log('\ncrow#1819 a session that needs you is never Working');
  {
    const list = [
      term('perm', Object.assign({ attention: 'permission_prompt' }, WORKING_TERM)),
      term('ask', Object.assign({ attention: 'question' }, WORKING_TERM)),
      sdk('approve', Object.assign({ pending_request: { id: 'r1', kind: 'command', tool_name: 'Bash' } }, WORKING_SDK)),
      sdk('plan', Object.assign({ pending_request: { id: 'r2', kind: 'plan', tool_name: 'ExitPlanMode' } }, WORKING_SDK)),
      sdk('question', Object.assign({ pending_request: { id: 'r3', kind: 'user_input', tool_name: 'AskUserQuestion' } }, WORKING_SDK)),
      term('exited', Object.assign({ agent_state: 'exited' }, { activity: 'working' })),
    ];
    const g = groupsAt(list, T0);
    check('all of them are under Needs you', !('Working' in g) && g['Needs you'].length === list.length);
    const limited = [term('limited', Object.assign({ usage_limit: { since: at(0) } }, WORKING_TERM))];
    check('a usage limit ends by itself: under Working, and not running', groupsAt(limited, T0).Working.join() === 'limited'
      && !running(limited, T0).length);
  }

  console.log('\nan SDK turn that ended with background work running');
  {
    const task = (id, kind, parent) => ({ task_id: id, kind, parent_task_id: parent || null });
    const bg = (tasks, over) => sdk('bg', Object.assign(
      { activity: 'working', agent_state: 'idle', background_tasks: tasks }, over));
    const where = (s) => ('Needs you' in groupsAt([s], T0) ? 'Needs you' : running([s], T0).length ? 'Running' : 'Idle');
    check('only a command (a dev server, say): not running', where(bg([task('b1', 'shell')])) === 'Idle');
    check('…a Monitor too', where(bg([task('m1', 'monitor')])) === 'Idle');
    check('subagents still running: running',
      where(bg([task('a1', 'subagent'), task('a2', 'subagent')])) === 'Running');
    check('…beside commands too', where(bg([task('b1', 'shell'), task('a1', 'subagent')])) === 'Running');
    check('a workflow counts as subagents do', where(bg([task('w1', 'workflow')])) === 'Running');
    check('from In Review as well', where(bg([task('a1', 'subagent')], { status: 'inReview' })) === 'Running');
    check('the last task ended and crowd holds `working` for the turn that reads it: still running',
      where(bg([])) === 'Running');
    check('a request puts it under Needs you', where(bg([task('a1', 'subagent')],
      { activity: 'waiting', agent_state: 'waiting_permission', pending_request: { id: 'r', kind: 'command' } })) === 'Needs you');
    check('a usage limit stops it', where(bg([task('a1', 'subagent')], { usage_limit: { since: at(0) } })) === 'Idle');
    check('a failed run puts it under Needs you', where(bg([task('a1', 'subagent')],
      { activity: 'waiting', last_error_class: 'provider_error' })) === 'Needs you');
  }

  console.log('\ncrow#1979 the Working pill and the order under Working use one test');
  {
    const task = (id, kind) => ({ task_id: id, kind, parent_task_id: null });
    const activities = ['working', 'idle', 'waiting', 'done'];
    const states = ['working', 'idle', 'waiting_permission', 'usage_limited', 'exited'];
    const extras = [{}, { usage_limit: { since: at(0) } }, { attention: 'question' }, { unseen_completion: true },
      { last_error_class: 'provider_error' }, { background_tasks: [task('b', 'shell')] },
      { background_tasks: [task('m', 'monitor')] }, { background_tasks: [task('a', 'subagent'), task('b', 'shell')] },
      { pending_request: { id: 'r', kind: 'command', tool_name: 'Bash' } }];
    const drawn = (s) => { const p = T.sessionRow(s).querySelector('.sdk-pill'); return p ? p.dataset.state : null; };
    const wrong = [];
    let working = 0;
    for (const make of [term, sdk]) {
      for (const activity of activities) for (const agent_state of states) for (const extra of extras) {
        const s = make('x', Object.assign({ activity, agent_state }, extra));
        const inSection = running([s], T0).length > 0;
        if (inSection) working++;
        // The row's pill, and the label the session switcher's card draws.
        const says = [drawn(s) === 'working', T.activityIndicator(s).label === 'Working'];
        if (says.some((v) => v !== inSection)) wrong.push([s.agent_runtime, activity, agent_state, Object.keys(extra)[0]].join('/'));
      }
    }
    check('every state of an active session: its row and its switcher card say Working exactly when it runs', !wrong.length);
    if (wrong.length) console.log('    ' + wrong.join('\n    '));
    check('…and some are', working > 0);
    const server = T.sessionRow(sdk('dev', { activity: 'working', agent_state: 'idle', background_tasks: [task('b', 'shell')] }));
    check('a dev server left running: no Working pill, and the badge says it runs',
      !server.querySelector('.sdk-pill') && server.querySelector('.background-badge').textContent === '1 running');
    const managerDot = (over) => {
      T.render([sdk('mgr', Object.assign({ kind: 'manager', is_primary_manager: true, activity: 'working' }, over))]);
      return window.document.querySelector('#sidebar .pill-dot').classList.contains('pulse');
    };
    check('the primary Manager\'s dot pulses during a turn', managerDot({ agent_state: 'working' }));
    check('…and rests, on the next poll, with only a dev server left',
      !managerDot({ agent_state: 'idle', background_tasks: [task('b', 'shell')] }));
    // Held, a row keeps its pill. The pill reads the real clock.
    const now = Date.now();
    T.track([term('held', WORKING_TERM)], now);
    const after = term('held', { activity: 'done' });
    T.track([after], now);
    check('a terminal row held in Working for the 2 s grace still says Working',
      running([after], now).length === 1 && drawn(after) === 'working');
    check('…and isn\'t tinted as finished yet', T.sessionRow(after).style.background !== 'var(--bg-done)');
    T.track([], now + 9000);
    check('…and then not', drawn(after) === null && T.sessionRow(after).style.background === 'var(--bg-done)');
  }

  console.log('\nthe last subagent ends while a command or Monitor runs on');
  {
    const task = (id, kind) => ({ task_id: id, kind, parent_task_id: null });
    const row = (tasks, over) => [sdk('s', Object.assign(
      { activity: 'working', agent_state: 'idle', background_tasks: tasks }, over))];
    const step = (list, now) => { T.track(list, now); return 'Needs you' in groupsAt(list, now) ? 'Needs you' : running(list, now).length ? 'Working' : 'Idle'; };
    for (const kind of ['shell', 'monitor']) {
      const other = task('x', kind);
      let t = T0 + 100000;
      T.track([], t);
      check(kind + ' beside a subagent: Working', step(row([other, task('a', 'subagent')]), t) === 'Working');
      timeouts.length = 0;
      check('…the subagent ends: still Working, waiting for the turn that reads it', step(row([other]), t += 1000) === 'Working');
      check('…with a repaint for the end of the wait', timeouts.some((x) => x.ms > 4900 && x.ms <= 5100));
      check('…at 4.9 s too', step(row([other]), t + 4900) === 'Working');
      check('…that turn runs: Working', step(row([other], { agent_state: 'working' }), t += 4950) === 'Working');
      check('…it ends with only the ' + kind + ' left: idle at once', step(row([other]), t += 1000) === 'Idle');
      check('…and stays so', step(row([other]), t += 1000) === 'Idle');
      // No turn comes.
      step(row([other, task('b', 'subagent')]), t += 1000);
      step(row([other]), t += 1000);
      check('…no turn in 5 s: idle', step(row([other]), t + 5001) === 'Idle');
      // The wait never hides something for you.
      for (const [what, over, where] of [
        ['a question', { activity: 'waiting', agent_state: 'waiting_permission', pending_request: { id: 'q', kind: 'user_input' } }, 'Needs you'],
        ['a failed run', { activity: 'waiting', last_error_class: 'provider_error' }, 'Needs you'],
        ['a usage limit', { usage_limit: { since: at(0) } }, 'Idle'],
      ]) {
        step(row([other, task('c', 'subagent')]), t += 10000);
        step(row([other]), t += 1000);
        check('…' + what + ' ends the wait', step(row([other], over), t += 100) === where);
      }
    }
    // Two holds of different lengths: the first to end schedules the next.
    const both = (tasks, busy) => row(tasks).concat([term('t', busy ? WORKING_TERM : {})]);
    const t = T0 + 200000;
    T.track(both([task('x', 'shell'), task('a', 'subagent')], true), t);
    timeouts.length = 0;
    T.track(both([task('x', 'shell')], false), t);
    check('the repaint is for the shorter hold', timeouts[timeouts.length - 1].ms === 2050);
    T.track(both([task('x', 'shell')], false), t + 2050);
    check('…which then schedules the longer one\'s', timeouts[timeouts.length - 1].ms === 3000);
    T.track([], t + 9000);
  }

  console.log('\ncrow#1819 inbox order: newest inbox_at first');
  {
    const list = [
      term('a', { inbox_at: at(10) }),
      term('none1', { inbox_at: undefined }),
      term('c', { inbox_at: at(30) }),
      term('b', { inbox_at: at(20) }),
      term('none2', { inbox_at: 'not a date' }),
      term('ir1', { status: 'inReview', inbox_at: at(5) }),
      term('ir2', { status: 'inReview', inbox_at: at(50) }),
      { id: 'rv1', kind: 'review', status: 'active', inbox_at: at(1) },
      { id: 'rv2', kind: 'review', status: 'active', inbox_at: at(2) },
      term('done1', { status: 'completed', inbox_at: at(1) }),
      term('done2', { status: 'completed', inbox_at: at(99) }),
    ];
    const g = groupsAt(list, T0);
    check('Working sorts newest first, whatever the kind; rows with no inbox_at follow in store order',
      g.Working.join(' ') === 'ir2 c b a ir1 rv2 rv1 none1 none2');
    check('Done keeps store order', g.Done.join(' ') === 'done1 done2');
    check('Needs you sorts newest first too', groupsAt([term('q1', { attention: 'question', inbox_at: at(1) }),
      term('q2', { attention: 'question', inbox_at: at(2) })], T0)['Needs you'].join(' ') === 'q2 q1');
  }

  console.log('\ncrow#1819 a session that stops working tops the idle ones');
  {
    // An SDK session: crowd holds `working` for 2 s itself, so the row
    // comes back on the first payload that isn't working.
    const before = [sdk('a', { inbox_at: at(10) }), sdk('b', { inbox_at: at(20) }),
      sdk('c', Object.assign({ inbox_at: at(30) }, WORKING_SDK))];
    let g = groupsAt(before, T0);
    check('while it works it is first', g.Working.join(' ') === 'c b a');
    const after = [before[0], before[1],
      sdk('c', { activity: 'done', agent_state: 'idle', inbox_at: at(40), unseen_completion: true })];
    T.track(before, T0);
    T.track(after, T0 + 1000);
    g = groupsAt(after, T0 + 1000);
    check('when its run ends it is idle at once, and at the top of the idle ones',
      g.Working.join(' ') === 'c b a' && !running(after, T0 + 1000).length);
    const failed = [before[0], before[1], sdk('c', { activity: 'waiting', agent_state: 'idle',
      last_error_class: 'provider_error', inbox_at: at(41) })];
    check('a failed run moves to Needs you', groupsAt(failed, T0)['Needs you'].join() === 'c');
    const asks = [before[0], before[1], sdk('c', { activity: 'waiting', agent_state: 'waiting_permission',
      attention: 'question', pending_request: { id: 'q', kind: 'user_input' }, inbox_at: at(42) })];
    check('so does a question', groupsAt(asks, T0)['Needs you'].join() === 'c');
  }

  console.log('\ncrow#1819 a terminal row is held as running for 2 s');
  {
    const working = [term('old', { inbox_at: at(5) }), term('t', Object.assign({ inbox_at: at(10) }, WORKING_TERM))];
    const doneRows = [working[0], term('t', { activity: 'done', inbox_at: at(20) })];
    T.track(working, T0);
    T.track(doneRows, T0 + 100);
    check('just after its turn ends it is still running', running(doneRows, T0 + 100).includes('t'));
    check('…at 1.9 s too', running(doneRows, T0 + 2099).includes('t'));
    check('…and after 2 s it is idle, at the top',
      groupsAt(doneRows, T0 + 2101).Working.join(' ') === 't old' && !running(doneRows, T0 + 2101).length);
    T.track(doneRows, T0 + 300);
    check('seeing it idle again does not restart the hold',
      !running(doneRows, T0 + 2101).length);

    // A chained turn: it works again inside the grace, and stays put.
    T.track(working, T0 + 3000);
    T.track(doneRows, T0 + 3100);
    T.track(working, T0 + 3500);
    check('a turn that starts again within the grace keeps it running',
      running(working, T0 + 6000).includes('t'));

    // Needing you is never held.
    const asking = [working[0], term('t', { activity: 'waiting', attention: 'permission_prompt', inbox_at: at(30) })];
    T.track(working, T0 + 7000);
    T.track(asking, T0 + 7100);
    check('a turn that ends in a permission prompt needs you at once',
      groupsAt(asking, T0 + 7100)['Needs you'].join() === 't');
    const exited = [working[0], term('t', { activity: 'working', agent_state: 'exited', inbox_at: at(31) })];
    T.track(working, T0 + 8000);
    T.track(exited, T0 + 8100);
    check('an agent that exited too', groupsAt(exited, T0 + 8100)['Needs you'].join() === 't');

    // An SDK row gets no hold from the browser: crowd's is the only one.
    const sdkWorking = [sdk('s', WORKING_SDK)];
    const sdkDone = [sdk('s', { activity: 'done', agent_state: 'idle' })];
    T.track(sdkWorking, T0 + 9000);
    T.track(sdkDone, T0 + 9100);
    check('an SDK row is not held a second time', !running(sdkDone, T0 + 9100).length);
  }

  console.log('\ncrow#1819 the real sidebar: the hold ends with a repaint');
  {
    const sidebar = window.document.getElementById('sidebar');
    const namesUnder = (title) => {
      const out = [];
      let on = false;
      for (const n of sidebar.children) {
        if (n.classList.contains('divider')) { on = n.querySelector('.divider-label')
          ? n.querySelector('.divider-label').textContent === title : n.textContent === title; continue; }
        if (on && n.classList.contains('session-row')) out.push(n.querySelector('.name').textContent);
      }
      return out;
    };
    const working = [term('old', { inbox_at: at(5) }), term('t', Object.assign({ inbox_at: at(10) }, WORKING_TERM))];
    const doneRows = [working[0], term('t', { activity: 'done', inbox_at: at(20) })];
    T.setNow(T0 + 20000);
    T.render(working);
    check('the running row is first', namesUnder('Working').join(' ') === 't old');
    const pillOf = () => { const p = sidebar.querySelector('.session-row .sdk-pill'); return p ? p.dataset.state : null; };
    timeouts.length = 0;
    T.setNow(T0 + 20100);
    T.repaint(doneRows);
    check('its turn ended: it still says Working for the grace', pillOf() === 'working');
    const repaint = timeouts.find((x) => x.ms >= 2000);
    check('…and a repaint is scheduled for when the hold ends', !!repaint && repaint.ms <= 2100);
    T.setNow(T0 + 22200);
    if (repaint) repaint.fn();
    check('when it fires the row is idle, with no new poll', namesUnder('Working').join(' ') === 't old' && pillOf() === null);
  }

  console.log('\ncrow#1987 each heading folds, Later at first, and this browser remembers it');
  const headOf = (title) => [...window.document.querySelectorAll('#sidebar .divider')]
    .find((n) => n.querySelector('.divider-label').textContent === title);
  const toggleOf = (title) => headOf(title).querySelector('.shelf-toggle');
  const click = (title) => toggleOf(title).onclick({ stopPropagation() {} });
  const isOpen = (title) => toggleOf(title).getAttribute('aria-expanded') === 'true';
  const count = (title) => toggleOf(title).querySelector('.shelf-count').textContent;
  {
    const sidebar = window.document.getElementById('sidebar');
    const names = () => [...sidebar.querySelectorAll('.session-row .name')].map((n) => n.textContent).join(' ');
    const label = (title) => { const p = headOf(title).querySelector('.sdk-pill-label'); return p ? p.textContent : null; };
    const list = [term('n1', { attention: 'question' }), term('a1'), term('w1', WORKING_TERM), term('z', { snoozed_until: at(9000) }),
      term('d1', { status: 'completed' }), term('d2', { status: 'completed' })];
    T.setNow(T0 + 35000);
    T.render(list);
    check('Later starts folded, the rest open', ['Needs you', 'Working', 'Done'].every(isOpen) && !isOpen('Later')
      && names() === 'n1 w1 a1 d1 d2');
    check('each has its count', [count('Needs you'), count('Working'), count('Later'), count('Done')].join() === '1,2,1,2');
    click('Done');
    click('Working');
    click('Later');
    check('a click folds or unfolds one alone', names() === 'n1 z' && count('Done') === '2');
    check('this browser remembers the folded ones',
      JSON.parse(window.localStorage.getItem(T.SECTIONS_FOLDED_KEY)).sort().join() === 'Done,Working');
    T.render(list);
    check('the next render keeps them so', names() === 'n1 z');
    check('a folded Working shows no pill for what runs', label('Working') === null);
    T.repaint([term('a1', { usage_limit: { since: at(0) } })]);
    check('…but says a session hit its usage limit', label('Working') === 'Usage limit');
    T.repaint([term('a1')]);
    check('a folded section alone is not "No sessions"', !sidebar.querySelector('.empty') && names() === '');
    T.repaint(list);
    click('Needs you');
    check('a folded Needs you says the most urgent thing', label('Needs you') === 'Needs you');
    T.repaint([term('x', { status: 'inReview', agent_state: 'exited', attention: 'question' })]);
    check('…an exited agent, and not its stale question', label('Needs you') === 'Agent exited');
    T.repaint([sdk('x', { activity: 'waiting', last_error_class: 'provider_error' })]);
    check('…a failed run', label('Needs you') === 'Failed');
    T.repaint([{ id: 'x', name: 'x', kind: 'review', status: 'completed', review_failure: 'The review ended without a verdict' }]);
    check('…a failed review', label('Needs you') === 'Review failed');
    T.repaint([term('x', { status: 'completed', attention: 'question' })]);
    check('Done says nothing of a request a session left behind', label('Done') === null);
    T.repaint([term('x', { attention: 'question' })]);
    click('Needs you');
    T.render(list);
    click('Done');
    click('Working');
    click('Later');
    check('a second click puts each back', names() === 'n1 w1 a1 d1 d2' && T.folded.join() === 'Later');

    const store = window.localStorage;
    const migrated = (old) => {
      store.removeItem(T.SECTIONS_FOLDED_KEY);
      for (const [k, v] of Object.entries(old)) store.setItem('crow.sidebar.' + k, v);
      const first = T.loadFoldedSections().join();
      return [first, T.loadFoldedSections().join(), store.getItem('crow.sidebar.sectionsCollapsed')];
    };
    check('a folded Completed becomes a folded Done, once', migrated({ sectionsCollapsed: '["Completed","Active"]' }).join('|') === 'Done,Later|Done,Later|');
    check('an unfolded Snoozed becomes an open Later', migrated({ snoozedExpanded: '1' })[0] === '');
    check('a folded Working is not carried over: it would hide idle sessions', migrated({ workingCollapsed: '1' })[0] === 'Later');
  }

  console.log('\ncrow#1987 the Needs you heading and the Inbox count the same things');
  {
    const sidebar = window.document.getElementById('sidebar');
    const list = [term('p'), term('q', { parent_session_id: 'p', attention: 'question' }),
      term('two', { attention: 'permission_prompt', pr_offers: [{ url: PR(1), number: 1, repo: 'a/b' }] }),
      term('z', { attention: 'question', snoozed_until: at(9000) })];
    T.onFailingJobs([{ job_id: 'j', name: 'Nightly', failures: 2 }]);
    T.onMergeAlerts([{ repo: 'acme/api', alerts: [{ metric: 'm', text: 't' }] }]);
    T.render(list);
    check('sessions that need you once each, plus a failing job and a merge alert: not a parent brought along, nor a snoozed one',
      count('Needs you') === '4' && T.inboxCount() === 4 && sidebar.querySelector('.inbox-badge').textContent === '4');
    check('what is no session is a row that opens the Inbox', [...sidebar.querySelectorAll('.needs-item')].map((n) => n.textContent).join() === 'Job failedNightly,Pipelineacme/api');
    T.render([]);
    check('they keep the heading with no session at all', count('Needs you') === '2' && !sidebar.querySelector('.empty'));
    T.onFailingJobs([]);
    T.onMergeAlerts([]);
    T.render([term('a')]);
    check('nothing waits: no heading, no badge, and the Inbox pill stays', !headOf('Needs you') && !sidebar.querySelector('.inbox-badge')
      && !!sidebar.querySelector('.inbox-pill'));
  }

  console.log('\ncrow#1987 jobs and reviews are an icon, and In Review is a line about the PR');
  {
    const kindOf = (kind) => { const n = T.sessionRow(term('x', { kind })).querySelector('.kind-icon'); return n ? n.title : null; };
    check('a job and a review have an icon, work has none', [kindOf('job'), kindOf('review'), kindOf('work')].join() === 'Scheduled job,Review,');
    const says = (pr, over) => { T.setLive({ x: { pr } }); return T.reviewLineText(term('x', Object.assign({ status: 'inReview', links: prLink(7) }, over))); };
    check('an In Review row says how its PR stands', [says(null), says({ has_pr: true, is_open: true, review: 'approved' }),
      says({ has_pr: true, is_open: true, review: 'changesRequested' }), says({ has_pr: true, is_merged: true })].join('|')
      === 'PR #7 in review|PR #7 approved|PR #7 in review: changes requested|PR #7 merged');
    check('…or just that it is in review, with no PR; and no other status says it', says(null, { links: [] }) === 'In review' && says(null, { status: 'active' }) === null);
    T.setLive({});
    check('the line is on the row', T.sessionRow(term('x', { status: 'inReview', links: prLink(7) })).querySelector('.row-review-line').textContent === 'PR #7 in review');
    const badge = (kind) => { const n = T.sessionRow(term('x', { needs_you: [{ kind, message: 'why' }] })).querySelector('.need-badge'); return n && n.textContent + ':' + n.title; };
    check('a blocked merge, a stuck rebase and a second PR say so in words', ['merge_blocked', 'rebase_stuck', 'second_pr'].map(badge).join()
      === 'Merge blocked:why,Rebase stuck:why,Second PR:why');
  }

  console.log('\ncrow#1819 an idle poll still does not rebuild (crow#1799)');
  {
    const sidebar = window.document.getElementById('sidebar');
    const ctxOf = (idle) => ({ tokens: 1000, last_request_at: at(0), idle_seconds: idle });
    T.setNow(T0 + 50000);
    T.render([term('a', { context: ctxOf(10) }), term('w', Object.assign({ context: ctxOf(10) }, WORKING_TERM))]);
    const rowNode = sidebar.querySelector('.session-row');
    T.repaint([term('a', { context: ctxOf(20) }), term('w', Object.assign({ context: ctxOf(20) }, WORKING_TERM))]);
    check('the same rows are kept when only idle_seconds moved', sidebar.querySelector('.session-row') === rowNode);
  }

  // -------------------------------------------------------------------------
  // crow#1984: sessions nested under the session that started them.
  // -------------------------------------------------------------------------
  const sidebarEl = window.document.getElementById('sidebar');
  // The sidebar as text: D:<section>, N:<n>[ <pill>][ folded] for the line
  // under a parent, R:<row> (R>: nested under the parent above it).
  const outline = () => Array.from(sidebarEl.children).map((n) => {
    if (n.classList.contains('nested-heading')) {
      const pill = n.querySelector('.sdk-pill-label');
      return 'N:' + parseInt(n.querySelector('.nested-count').textContent, 10)
        + (pill ? ' ' + pill.textContent : '') + (n.classList.contains('collapsed') ? ' folded' : '');
    }
    if (n.classList.contains('divider')) {
      const label = n.querySelector('.divider-label');
      return 'D:' + (label ? label.textContent : n.textContent);
    }
    if (n.classList.contains('session-row') && !n.classList.contains('skeleton-row')) {
      return (n.classList.contains('nested') ? 'R>' : 'R:') + n.querySelector('.name').textContent;
    }
    return null;
  }).filter(Boolean).join(' | ');
  const line = (parentId) => Array.from(sidebarEl.querySelectorAll('.nested-heading')).find((n) => n.dataset.parentId === parentId);
  const fold = (parentId) => line(parentId).querySelector('.nested-toggle').onclick({ stopPropagation() {} });
  const under = (parent, extra) => Object.assign({ parent_session_id: parent }, extra);
  const PRIMARY = { id: '00000000-0000-0000-0000-000000000000', name: 'Manager', kind: 'manager', status: 'active' };
  const manager = (id) => ({ id, name: id, kind: 'manager', status: 'active' });

  window.localStorage.removeItem(T.NESTED_COLLAPSED_KEY);
  T.setNow(T0 + 60000);
  T.select(null);
  const family = () => [
    term('loose'),
    term('c1', under('p', { status: 'inReview' })),
    term('p'),
    term('c2', under('p')),
    term('last'),
  ];

  console.log('\ncrow#1984 a session nests under its parent, once');
  {
    T.render(family());
    check('children draw under their parent, in its section, whatever their own status',
      outline() === 'D:Working | R:loose | R:p | N:2 | R>c1 | R>c2 | R:last');
    check('no child draws a second time in its own section', sidebarEl.querySelectorAll('.session-row').length === 5
      && outline().split('D:').length === 2);
    check('the line says how many', line('p').querySelector('.nested-count').textContent === '2 child sessions');
    check('an open line shows no pill', !line('p').querySelector('.sdk-pill'));
    T.render([term('p'), term('c', under('p')), term('gc', under('c')), term('ggc', under('gc'))]);
    check('a child\'s own children sit in the same family, one level deep', outline() === 'D:Working | R:p | N:3 | R>c | R>gc | R>ggc');
    T.render([term('c', under('gone')), term('d')]);
    check('a session whose parent is gone is its own row', outline() === 'D:Working | R:c | R:d');
    T.render([term('a', under('b')), term('b', under('a')), term('self', under('self'))]);
    check('parents in a loop hide nothing', outline() === 'D:Working | R:a | R:b | R:self');
    T.render([term('kid', under('a')), term('a', under('b')), term('b', under('a'))]);
    check('…nor does a session below one', outline() === 'D:Working | R:kid | R:a | R:b');
  }

  console.log('\ncrow#1984 Managers: an extra one tops its family, the primary is no one\'s parent here');
  {
    T.render([PRIMARY, term('w', under(PRIMARY.id)), manager('m1'), manager('m2'), term('c', under('m1')), term('gc', under('c')),
      term('done', under('m1', { status: 'completed' }))]);
    check('an extra Manager\'s sessions draw under its row at the top; the primary\'s stay in their sections',
      outline() === 'R:m1 | N:2 | R>c | R>gc | R:m2 | D:Working | R:w | D:Done | R:done');
    T.render([manager('m1'), Object.assign(manager('m2'), under('m1', { inbox_at: at(30) })), term('c', under('m2'))]);
    check('a Manager an extra one started nests under it, with what it started itself (crow#2032)', outline() === 'R:m1 | N:2 | R>m2 | R>c');
    T.render([PRIMARY, manager('m1'), term('c', under('m1'))]);
    check('sessions only under a Manager: no "No sessions"', !sidebarEl.querySelector('.empty'));
  }

  console.log('\ncrow#2032 a Manager a session started nests under it, and so does its work');
  {
    // The ticket's tree: A started B, B (finished) started Manager C, C started D.
    const tree = (over = {}) => [
      PRIMARY,
      term('A', over.A), term('B', under('A', { status: 'completed' })),
      Object.assign(manager('C'), { inbox_at: at(30) }, under('B', over.C)), term('D', under('C', over.D)),
    ];
    // As crowd lists it once B is deleted.
    const withoutB = (over = {}) => tree(over).filter((s) => s.id !== 'B')
      .map((s) => (s.id === 'C' ? Object.assign(s, { family_parent_id: 'A' }) : s));
    const open = 'R:A | N:2 | R>C | R>D';
    T.render(tree());
    check('A has both while B is finished', outline() === 'D:Working | ' + open + ' | D:Done | R:B');
    check('…and says 2 child sessions', line('A').querySelector('.nested-count').textContent === '2 child sessions');
    T.repaint(withoutB());
    check('…and both once B is deleted', outline() === 'D:Working | ' + open);
    T.repaint(T.withoutSession(tree(), 'B'));
    check('…at once, when this page deleted it', outline() === 'D:Working | ' + open);
    T.render(tree({ C: { attention: 'question' } }));
    check('a nested Manager that needs you takes the family to Needs you', outline() === 'D:Needs you | ' + open + ' | D:Done | R:B');
    T.render(tree({ D: { attention: 'question' } }));
    check('…and so does a session it started', outline() === 'D:Needs you | R:A | N:2 | R>D | R>C | D:Done | R:B');

    T.render([manager('m1'), manager('m2')].concat(tree()));
    const grips = [...sidebarEl.querySelectorAll('.session-row[data-extra-manager]')].map((n) => n.dataset.sessionId);
    check('only the Managers at the top can be dragged', grips.join() === 'm1,m2');
    T.render([PRIMARY, manager('mine'), Object.assign(manager('primarys'), under(PRIMARY.id)), Object.assign(manager('orphan'), under('gone')), term('w')]);
    check('one you opened, one the primary started and one with nothing left above it stay at the top',
      outline() === 'R:mine | R:primarys | R:orphan | D:Working | R:w');
    T.render([PRIMARY, Object.assign(manager('m'), { parent_session_id: 'gone', family_parent_id: PRIMARY.id })]);
    check('…and so does one whose family leads up to the primary', outline() === 'R:m');

    T.setFolded('Later', false);
    T.render(tree({ C: { snoozed_until: at(9000) } }));
    check('a snoozed Manager is under Later, and its open session stays with A',
      outline() === 'D:Working | R:A | N:1 | R>D | D:Later | R:C | D:Done | R:B');
    T.render(tree({ A: { snoozed_until: at(9000) } }));
    check('A snoozed: the Manager is its own row again', outline() === 'R:C | N:1 | R>D | D:Later | R:A | D:Done | R:B');
    T.setFolded('Later', true);
    T.render(tree({ A: { status: 'completed' } }));
    check('A finished: so too', outline() === 'R:C | N:1 | R>D | D:Done | R:A | N:1 | R>B');
    T.render(T.withoutSession(T.withoutSession(tree(), 'A'), 'B'));
    check('A deleted: so too', outline() === 'R:C | N:1 | R>D');

    // A nested Manager's turn moves its family, so it is held as any row is.
    const busy = Object.assign(manager('C'), under('A', { activity: 'working' }));
    const idle = Object.assign(manager('C'), under('A', { activity: 'idle' }));
    T.track([term('A'), busy], T0);
    T.track([term('A'), idle], T0 + 1000);
    check('a nested Manager whose turn just ended holds its place for the grace', T.isRunning(idle, T0 + 1500) && !T.isRunning(idle, T0 + 4000));
    T.track([], T0 + 60000);
  }

  console.log('\ncrow#2032 every listed session gets one row, whoever started it and whatever was deleted');
  {
    let seed = 2032;
    const rnd = (n) => { seed = (seed * 1103515245 + 12345) % 2147483648; return Math.floor(seed / 65536) % n; };
    T.setFolded('Later', false);
    let bad = null;
    let nestedRows = 0;
    for (let round = 0; round < 120 && !bad; round++) {
      const n = 1 + rnd(12);
      // Any session may name any other as its parent, itself, the primary or a
      // deleted one, so chains, loops and gaps all come up.
      const pick = () => { const k = rnd(n + 4); return k < n ? 's' + k : k === n ? PRIMARY.id : k === n + 1 ? 'gone' : null; };
      let list = [PRIMARY];
      for (let i = 0; i < n; i++) {
        const s = rnd(3) ? term('s' + i) : manager('s' + i);
        s.parent_session_id = pick();
        if (!rnd(4)) s.family_parent_id = pick();
        const place = rnd(6);
        if (place === 0) s.status = 'completed';
        else if (place === 1) s.snoozed_until = at(9000 + i);
        else if (place === 2) s.attention = 'question';
        list.push(s);
      }
      // Then delete sessions one by one, as the page does.
      while (list.length > 1 && !bad) {
        T.render(list);
        const drawn = [...sidebarEl.querySelectorAll('.session-row')].map((row) => row.querySelector('.name').textContent).sort();
        nestedRows += sidebarEl.querySelectorAll('.session-row.nested').length;
        const want = list.filter((s) => s !== PRIMARY).map((s) => s.id).sort();
        if (drawn.join() !== want.join()) bad = JSON.stringify({ round, drawn, want });
        list = T.withoutSession(list, list[1 + rnd(list.length - 1)].id);
      }
    }
    T.setFolded('Later', true);
    if (bad) console.log('    ' + bad);
    check('in 120 random forests, and after each deletion from them', !bad && nestedRows > 120);
  }

  console.log('\ncrow#1984 open and finished sessions nest apart, so neither hides the other');
  {
    T.render([term('p', { status: 'completed' }), term('open', under('p')), term('done', under('p', { status: 'completed' }))]);
    check('an open child of a finished parent stays under Working; a finished one is under its parent',
      outline() === 'D:Working | R:open | D:Done | R:p | N:1 | R>done');
    T.render([term('p'), term('mid', under('p', { status: 'completed' })), term('gc', under('mid'))]);
    check('an open grandchild nests under the open grandparent', outline() === 'D:Working | R:p | N:1 | R>gc | D:Done | R:mid');
  }

  console.log('\ncrow#1984 folding a PR\'s duplicate rows keeps every family whole');
  {
    const done = (id, extra) => term(id, Object.assign({ status: 'completed' }, extra));
    const clone = (id, n, extra) => done(id, Object.assign({ kind: 'review', links: prLink(n) }, extra));
    T.render([done('A'), done('k1', under('A')), done('W', { links: prLink(70) }), clone('R', 70, under('A')), done('k2', under('A'))]);
    check('a work row that replaces another family\'s review clone stays out of that family',
      outline() === 'D:Done | R:A | N:2 | R>k1 | R>k2 | R:W');
    T.render([clone('R', 70), done('X'), done('W', { links: prLink(70) }), done('k1', under('W')), done('k2', under('W'))]);
    check('a work row that takes an earlier clone\'s place brings its children', outline() === 'D:Done | R:W | N:2 | R>k1 | R>k2 | R:X');
    T.render([done('A'), clone('R', 70, under('A')), done('B'), done('W', under('B', { links: prLink(70) })), done('k', under('B'))]);
    check('…and one that is nested itself stays under its own parent', outline() === 'D:Done | R:A | R:B | N:2 | R>W | R>k');
    T.render([done('A'), done('W', { links: prLink(70) }), clone('R', 70, under('A')), done('c', under('R'))]);
    check('a child of a folded clone nests under the next session up', outline() === 'D:Done | R:A | N:1 | R>c | R:W');
    T.render([done('W', { links: prLink(70) }), clone('R', 70), done('c', under('R')), done('gc', under('c'))]);
    check('…and with none it tops its own family', outline() === 'D:Done | R:W | R:c | N:1 | R>gc');
    T.render([clone('R', 70), clone('R', 70)]);
    check('a clone listed twice still draws once', outline() === 'D:Done | R:R');
    check('allIds has the folded clone, once', allIdsFor([done('A'), done('W', { links: prLink(70) }),
      clone('R', 70, under('A'))], 'Done').join() === 'A,W,R');
  }

  console.log('\ncrow#1984 the line folds; this browser remembers it');
  {
    T.render(family());
    fold('p');
    check('folding hides the children and keeps the count', outline() === 'D:Working | R:loose | R:p | N:2 folded | R:last');
    check('it is remembered by parent', T.nestedCollapsedIDs.join() === 'p'
      && JSON.parse(window.localStorage.getItem(T.NESTED_COLLAPSED_KEY)).join() === 'p');
    T.render(family());
    check('the next render keeps it folded', outline().includes('N:2 folded'));
    T.select('c2');
    T.render(family());
    check('the open session stays visible under it', outline() === 'D:Working | R:loose | R:p | N:2 folded | R>c2 | R:last');
    T.select(null);
    T.render(family());
    fold('p');
    check('a second click unfolds it', outline().includes('N:2 | R>c1 | R>c2')
      && window.localStorage.getItem(T.NESTED_COLLAPSED_KEY) === null);
    fold('p');
    T.setRpc(async (method) => (method === 'list-sessions' ? { sessions: [term('last')], flags: {} } : {}));
    await T.refreshSessions();
    check('the fold of a parent that is gone is forgotten', T.nestedCollapsedIDs.length === 0);
  }

  console.log('\ncrow#1984 a folded line shows its most urgent session\'s pill, in sdkStatusPill\'s order');
  {
    const pillOf = (rows) => { const p = T.groupPill(rows); return p ? p.label : null; };
    const working = sdk('w', WORKING_SDK);
    const question = sdk('q', { activity: 'waiting', pending_request: { id: 'r', kind: 'user_input', tool_name: 'AskUserQuestion' } });
    const approval = sdk('ap', { activity: 'waiting', pending_request: { id: 'r', kind: 'command', tool_name: 'Bash' } });
    const exited = sdk('ex', { agent_state: 'exited' });
    const failed = sdk('f', { activity: 'waiting', last_error_class: 'provider_error' });
    const unread = sdk('u', { activity: 'done', unseen_completion: true });
    const child = (id, status, pill) => ({ id, name: id, status, pill, pr: null });
    const waiting = sdk('p', { activity: 'done', unseen_completion: true, children: [child('c1', 'active', 'question')] });
    check('an approval beats a question, Working and the rest', pillOf([unread, working, question, approval]) === 'Needs you');
    check('a question beats Working', pillOf([working, question]) === 'Needs you');
    check('Working beats an exited agent', pillOf([exited, working]) === 'Working');
    check('an exited agent beats a failed run', pillOf([failed, exited]) === 'Agent exited');
    check('a failed run beats an unread one', pillOf([unread, failed]) === 'Failed');
    check('idle members: no pill', pillOf([sdk('i1'), term('i2')]) === null);
    check('a terminal row asking a question reads Needs you',
      pillOf([term('t', { activity: 'working' }), term('tq', { activity: 'waiting', attention: 'question' })]) === 'Needs you');
    check('a terminal permission prompt reads Needs you',
      pillOf([term('tp', { attention: 'permission_prompt' })]) === 'Needs you');
    check('completed members never draw a pill', pillOf([sdk('c', { status: 'completed', unseen_completion: true })]) === null);
    check('a parent\'s Waiting on N stands in for its unread completion (crow#1830)', pillOf([waiting]) === 'Waiting on 1');
    check('…and outranks another member\'s', pillOf([unread, waiting]) === 'Waiting on 1');
    check('…but not a question or a working agent', pillOf([waiting, question]) === 'Needs you' && pillOf([waiting, working]) === 'Working');
    check('an In review or Paused parent waiting on its children says so too',
      pillOf([Object.assign({}, waiting, { status: 'inReview' })]) === 'Waiting on 1'
      && pillOf([Object.assign({}, waiting, { status: 'paused' })]) === 'Waiting on 1');
    check('a completed parent draws nothing', pillOf([Object.assign({}, waiting, { status: 'completed' })]) === null);

    T.render([term('p'), sdk('w', under('p', WORKING_SDK)),
      sdk('q', under('p', { activity: 'waiting', pending_request: { id: 'r', kind: 'user_input' } }))]);
    fold('p');
    check('the folded line shows the count and the most urgent pill', outline() === 'D:Needs you | R:p | N:2 Needs you folded');
    fold('p');
  }

  console.log('\ncrow#1830 a parent waiting on its children counts as running');
  {
    const kids = [{ id: 'k', name: 'k', status: 'active', pill: 'working', pr: null }];
    const waiting = sdk('wp', { activity: 'done', unseen_completion: true, children: kids });
    const done = sdk('dp', { activity: 'done', unseen_completion: true,
      children: [{ id: 'k2', name: 'k2', status: 'completed', pill: null, pr: null }] });
    const asking = sdk('ap', { activity: 'waiting', children: kids,
      pending_request: { id: 'r', kind: 'command', tool_name: 'Bash' } });
    const inReview = sdk('rp', { status: 'inReview', activity: 'done', unseen_completion: true, children: kids });
    const all = [done, asking, term('tp', { children: kids }), waiting, inReview];
    check('an SDK parent does, in review too; not one whose children finished, nor a terminal one', running(all, T0).join() === 'wp,rp');
    const g = groupsAt(all, T0);
    check('…and one that needs you is under Needs you', g['Needs you'].join() === 'ap' && g.Working.join() === 'wp,rp,dp,tp');
  }

  console.log('\ncrow#1984 a family moves as one');
  {
    const parent = sdk('p', { inbox_at: at(1) });
    const busy = sdk('w', under('p', Object.assign({ inbox_at: at(2) }, WORKING_SDK)));
    const asks = sdk('q', under('p', { inbox_at: at(1), activity: 'waiting', pending_request: { id: 'r', kind: 'command', tool_name: 'Bash' } }));
    const other = sdk('o', { inbox_at: at(3) });
    check('a working child takes its idle parent to the front', groupsAt([other, parent, busy], T0).Working.join(' ') === 'p w o');
    const g = groupsAt([other, parent, busy, asks], T0);
    check('a child that needs you takes the family to Needs you, and is first in it', g['Needs you'].join(' ') === 'p q w' && g.Working.join() === 'o');
    check('an idle family sorts by its newest session', groupsAt([parent, sdk('i', under('p', { inbox_at: at(4) })), other], T0).Working.join(' ') === 'p i o');
    const failed = { id: 'rv', name: 'rv', kind: 'review', status: 'completed', review_failure: 'x', parent_session_id: 'p' };
    check('a failed review nests under its open parent and takes it along', groupsAt([parent, failed], T0)['Needs you'].join(' ') === 'p rv');
  }

  console.log('\ncrow#1987 a Manager that needs you, or whose session does, is under Needs you');
  {
    T.render([PRIMARY, manager('m1'), manager('m2'), term('c', under('m2', { attention: 'question' }))]);
    check('an extra one leaves the top with its family', outline() === 'R:m1 | D:Needs you | R:m2 | N:1 | R>c');
    T.render([Object.assign({}, PRIMARY, { attention: 'question' }), manager('m1')]);
    check('the primary gets a row there, and keeps its pill', outline() === 'R:m1 | D:Needs you | R:Manager'
      && !!sidebarEl.querySelector('.nav-pill[data-session-id="' + PRIMARY.id + '"]'));
  }

  console.log('\ncrow#1987 a child shows once: no chip on its parent for one that has a row below it');
  {
    const child = (id) => ({ id, name: id, status: 'active', pill: null, pr: null });
    T.render([term('p', { children: [child('below'), child('elsewhere')] }), term('below', under('p')),
      term('elsewhere', under('p', { snoozed_until: at(9000) }))]);
    check('only the snoozed one keeps its chip', [...sidebarEl.querySelectorAll('.child-chip')].map((n) => n.dataset.childId).join() === 'elsewhere');
  }

  console.log('\ncrow#1984 nesting is in the signature: a new parent repaints, idle polls don\'t');
  {
    const list = () => [term('p'), term('c', under('p')), term('x')];
    T.render(list());
    const rowOf = (name) => Array.from(sidebarEl.querySelectorAll('.session-row'))
      .find((n) => n.querySelector('.name').textContent === name);
    const head = line('p'), row = rowOf('x');
    T.repaint(list());
    check('an idle poll keeps the line and the rows', line('p') === head && rowOf('x') === row);
    T.repaint([term('p'), term('c', under('p')), term('x', under('p'))]);
    check('a session that gets a parent moves under it, keeping its node', outline() === 'D:Working | R:p | N:2 | R>c | R>x'
      && rowOf('x') === row && line('p') === head);
    T.repaint([term('c', under('p')), term('x', under('p'))]);
    check('deleting the parent puts its children back as rows', outline() === 'D:Working | R:c | R:x' && rowOf('x') === row);
  }

  console.log('\ncrow#1984 multi-select, and what is left of groups and Settle');
  {
    T.render(family(), { selecting: true });
    const headings = [...sidebarEl.querySelectorAll('.divider, .nested-heading')];
    check('in selection mode a heading has its fold toggle and no select-all', headings.length === 2
      && headings.every((h) => h.querySelectorAll('button').length === 1));
    const child = [...sidebarEl.querySelectorAll('.session-row')].find((n) => n.querySelector('.name').textContent === 'c1');
    child.onclick();
    check('a click on a row still ticks it alone', [...T.selectedSessionIDs].join() === 'c1');
    check('allIds has the nested sessions', T.groupSessions(family())[0].allIds.length === 5);

    const labels = T.menuLabels(term('a', under('p')));
    check('the row menu has no Settle, group or Catch up item', !labels.some((l) => /settle|group|catch/i.test(l)));
    // An older crowd still sends these: they change nothing.
    T.setRpc(async (method) => (method === 'list-sessions' ? {
      sessions: [term('a', { group_id: 'g' }), term('s', { settled_at: new Date(T0).toISOString() })],
      flags: { 'threads.groups': true, 'threads.settle': true, 'skills.catchUp': true },
      groups: [{ id: 'g', name: 'G', origin: 'manual' }],
    } : {}));
    await T.refreshSessions();
    T.render([term('a', { group_id: 'g' }), term('s', { settled_at: new Date(T0).toISOString() })]);
    check('sessions that were in a group, or settled, are plain rows', outline() === 'D:Working | R:a | R:s');
  }

  // -------------------------------------------------------------------------
  // crow#1828: snoozed sessions, under Later.
  // -------------------------------------------------------------------------
  const sidebar = window.document.getElementById('sidebar');
  const rowsUnder = (title) => {
    const out = [];
    let on = false;
    for (const n of sidebar.children) {
      if (n.classList.contains('divider')) {
        const label = n.querySelector('.divider-label');
        on = (label ? label.textContent : n.textContent) === title;
        continue;
      }
      if (on && n.classList.contains('session-row')) out.push(n);
    }
    return out;
  };
  const namesOf = (rows) => rows.map((r) => r.querySelector('.name').textContent).join(' ');

  console.log('\ncrow#1828 a snoozed session moves to Later, soonest wake first');
  {
    const list = [
      term('a'),
      term('later', { snoozed_until: at(7200) }),
      term('forever', { snoozed_until: INDEFINITE }),
      term('soon', { snoozed_until: at(600) }),
      { id: 'rv', name: 'rv', kind: 'review', status: 'active', snoozed_until: at(1200) },
      term('w', Object.assign({ snoozed_until: at(1300) }, WORKING_TERM)),
      { id: 'mgr2', name: 'Manager 2', kind: 'manager', status: 'active', snoozed_until: at(60) },
      { id: '00000000-0000-0000-0000-000000000000', name: 'Manager', kind: 'manager', status: 'active', snoozed_until: at(60) },
    ];
    const g = groupsAt(list, T0);
    check('all but the primary Manager, a working one and an extra Manager included, no end time last',
      g.Working.join() === 'a' && g.Later.join(' ') === 'mgr2 soon rv w later forever');
    T.setFolded('Later', false);
    T.setNow(T0);
    T.render(list);
    const badges = rowsUnder('Later').map((r) => r.querySelector('.snooze-badge'));
    check('each row says when it comes back', badges[1].textContent.startsWith('Until ') && badges[5].textContent === 'Snoozed');
    check('…and its tooltip what brings it back early', /^Snoozed until .*\nIt comes back early when it needs you or when you message it\.$/.test(badges[1].title));
    const idle = T.snoozeBadgeView({ id: 'x', snoozed_until: INDEFINITE, snoozed_for_idle: true });
    check('one set aside after a week idle says so, and how to turn that off', idle.text === 'Idle for a week' && /Settings/.test(idle.title));
    T.setFolded('Later', true);
  }

  console.log('\ncrow#1828 the wake time reads in this browser\'s day');
  {
    const now = new Date(2026, 11, 21, 15, 0);
    const label = (d) => T.snoozeTimeLabel(d.toISOString(), now);
    const time = (d) => d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
    const evening = new Date(2026, 11, 21, 18, 0);
    const tomorrow = new Date(2026, 11, 22, 9, 0);
    const friday = new Date(2026, 11, 25, 9, 0);
    const later = new Date(2027, 0, 4, 9, 0);
    check('today: the time', label(evening) === time(evening));
    check('tomorrow', label(tomorrow) === 'Tomorrow ' + time(tomorrow));
    check('within the week: the weekday', label(friday).startsWith(friday.toLocaleDateString([], { weekday: 'short' })));
    check('next year: with the year', label(later).includes('2027'));
    check('indefinitely', T.snoozeTimeLabel(INDEFINITE, now) === 'Indefinitely');
    const view = T.snoozeBadgeView({ id: 'x', snoozed_until: tomorrow.toISOString(), snooze_wake_on: ['review', 'closed'] }, now);
    check('picked PR events are in the tooltip', /when its PR gets a change request or a merge or close, or when you message it\.$/.test(view.title));
  }

  console.log('\ncrow#1828 a woken session shows Woke until it is opened');
  {
    T.setNow(T0);
    T.render([term('w', { snooze_woke: true, last_snooze_wake_reason: 'failed_run', last_snooze_wake_at: at(0) })]);
    const pill = sidebar.querySelector('.snooze-woke-badge');
    check('a Woke pill on its row, back in its own section', !!pill && pill.textContent === 'Woke'
      && namesOf(rowsUnder('Working')) === 'w');
    check('…naming why it woke', pill && pill.dataset.reason === 'failed_run' && /a run failed/.test(pill.title));
    T.render([term('w', { snooze_woke: false, last_snooze_wake_reason: 'failed_run' })]);
    check('gone once crowd says it was seen', !sidebar.querySelector('.snooze-woke-badge'));

    const calls = [];
    T.setRpc(async (method, params) => { calls.push([method, params && params.session_id]); return {}; });
    T.repaint([term('w', { snooze_woke: true })]);
    T.selected = 'w';
    T.markOpenSessionSeen();
    await new Promise((r) => setImmediate(r));
    check('a terminal session open when it woke is marked visited',
      calls.some(([m, id]) => m === 'mark-session-visited' && id === 'w'));
    T.selected = null;
  }

  console.log('\ncrow#1987 snoozed sessions nest among themselves');
  {
    T.setFolded('Later', false);
    T.select(null);
    const list = [
      term('p'),
      term('c', under('p')),
      term('z1', under('p', { snoozed_until: at(3600) })),
      term('z2', { snoozed_until: at(600) }),
      term('open', under('z2')),
      term('z3', under('z2', { snoozed_until: at(5000) })),
      Object.assign(manager('zm'), { snoozed_until: at(1200) }),
      term('mc', under('zm')),
    ];
    T.setNow(T0);
    T.render(list);
    check('an awake child of a snoozed parent stays under Working, and a snoozed one of an open parent goes to Later',
      outline() === 'D:Working | R:p | N:1 | R>c | R:open | R:mc | D:Later | R:z2 | N:1 | R>z3 | R:zm | R:z1');
    T.setFolded('Later', true);
    T.render(list);
    check('folded, Later draws no rows', outline() === 'D:Working | R:p | N:1 | R>c | R:open | R:mc | D:Later');
    T.render(list.map((s) => Object.assign({}, s, { snoozed_until: null })));
    check('awake, they all nest again', outline() === 'R:zm | N:1 | R>mc | D:Working | R:p | N:2 | R>c | R>z1 | R:z2 | N:2 | R>open | R>z3');
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
