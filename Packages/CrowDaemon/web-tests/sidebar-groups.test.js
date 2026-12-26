const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// Sidebar grouping/dedup regression tests (CROW-877). Runs the REAL app.js in a
// jsdom VM and drives `groupSessions` directly — the pure section-assignment
// helper behind renderSidebar. Same loader shape as row.test.js / board.test.js.
const epilogue = `
;globalThis.__t = {
  groupSessions(list, now){ return groupSessions(list, now); },
  // crow#1813: drive the real renderSidebar for the "No sessions" and
  // select-all checks.
  render(list, { selecting = false } = {}){
    sessions = list; sessionsLoaded = true; selectionMode = selecting;
    selectedSessionIDs.clear(); lastSidebarSig = null; renderSidebar();
  },
  get selectedSessionIDs(){ return selectedSessionIDs; },
  // crow#1819: the Working shelf behind the threads.inbox trial flag.
  set inbox(v){ threadsInboxOn = v; },
  get inbox(){ return threadsInboxOn; },
  track(list, now){ trackWorkingShelf(list, now); },
  setNow(ms){ Date.now = () => ms; },
  // Re-render with the sessions as they are, as a poll would.
  repaint(list){ sessions = list; renderSidebar(); },
  setRpc(fn){ rpc = fn; },
  refreshSessions(){ return refreshSessions(); },
  get workingCollapsed(){ return workingCollapsed; },
  WORKING_COLLAPSED_KEY,
  SECTIONS_COLLAPSED_KEY,
  // crow#1984: sessions nested under the session that started them.
  select(id){ selectedId = id; },
  groupPill(rows){ return groupPill(rows); },
  sessionRow(s){ return sessionRow(s); },
  activityIndicator(s){ return activityIndicator(s); },
  menuLabels(s){ return sessionMenuItems(s).filter((it) => !it.sep).map((it) => it.label); },
  get nestedCollapsedIDs(){ return [...nestedCollapsed]; },
  NESTED_COLLAPSED_KEY,
  // crow#1828: the Snoozed section behind the threads.snooze trial flag.
  set snooze(v){ threadsSnoozeOn = v; },
  get snooze(){ return threadsSnoozeOn; },
  get snoozedExpanded(){ return snoozedExpanded; },
  setSnoozedExpanded(v){ setSnoozedExpanded(v); },
  SNOOZED_EXPANDED_KEY,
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
// Recorded, never fired on their own: the Working shelf's repaint when a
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
// The select-all id set for a section (survivors + PR-collapsed rows).
function allIdsFor(list, title) {
  const g = T.groupSessions(list).find((x) => x.title === title);
  return g ? g.allIds : [];
}

const PR = (n) => `https://github.com/corveil/crow/pull/${n}`;
const prLink = (n) => [{ label: `PR #${n}`, url: PR(n), type: 'pr' }];

console.log('CROW-877 sidebar grouping:');

// 1. First-match: a review session that is also inReview lands only in Reviews.
{
  const s = { id: 'r1', kind: 'review', status: 'inReview', links: prLink(1) };
  const g = groupsOf([s]);
  check('review+inReview appears only in Reviews (first-match)',
    (g['Reviews'] || []).includes('r1') && !(g['In Review'] || []).includes('r1'));
  check('review+inReview renders exactly one row total', rowCount([s]) === 1);
}

// 2. A live work session is NEVER hidden by an open review clone for the same
//    PR. Collapse runs within a section, not across, so an active work row in
//    "Active" and its open review clone in "Reviews" both survive (CROW-877
//    review, Red 1 — a pre-assignment collapse dropped the developer's live row).
{
  const work = { id: 'w2', kind: 'work', status: 'active', links: prLink(2) };
  const rev = { id: 'v2', kind: 'review', status: 'active', links: prLink(2) };
  const g = groupsOf([work, rev]);
  check('active work row stays in Active', (g['Active'] || []).includes('w2'));
  check('open review clone stays in Reviews', (g['Reviews'] || []).includes('v2'));
  check('a live work session is never hidden by its open review', rowCount([work, rev]) === 2);
}

// 2b. Collapse never crosses sections. A paused work row and the completed
//     review clone for the same PR land in different sections (Paused and
//     Completed), so neither hides the other (CROW-877 review, Red 2). Before
//     crow#1813 the paused row matched no group and rendered nowhere.
{
  const work = { id: 'w2b', kind: 'work', status: 'paused', links: prLink(12) };
  const rev = { id: 'v2b', kind: 'review', status: 'completed', links: prLink(12) };
  const g = groupsOf([work, rev]);
  check('paused work row renders in Paused', (g['Paused'] || []).includes('w2b'));
  check('completed review clone still renders in Completed',
    (g['Completed'] || []).includes('v2b'));
  check('paused work row and completed review both render', rowCount([work, rev]) === 2);
}

// 3. Once the review closes, the work row represents the PR.
{
  const work = { id: 'w3', kind: 'work', status: 'completed', links: prLink(3) };
  const rev = { id: 'v3', kind: 'review', status: 'completed', links: prLink(3) };
  const g = groupsOf([work, rev]);
  check('closed review yields to the work row in Completed',
    (g['Completed'] || []).includes('w3') && !(g['Completed'] || []).includes('v3'));
  check('merged PR renders one Completed row', rowCount([work, rev]) === 1);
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
  check('PR-less work rows both render in Active',
    (g['Active'] || []).length === 2);
}

// 8. Managers drop out of the grouped output (rendered separately by renderSidebar).
{
  const mgr = { id: 'mg8', kind: 'manager', status: 'inReview' };
  check('manager sessions are excluded from all groups', rowCount([mgr]) === 0);
}

// 9. Two LIVE sessions for one PR in the same section are never collapsed — a
//    manual "Start Review" racing the auto-review clone lands two open reviews
//    in "Reviews", and hiding either would strand a running agent (CROW-877
//    review, Yellow 1). Collapse is gated to terminal rows only.
{
  const r1 = { id: 'live1', kind: 'review', status: 'active', links: prLink(9) };
  const r2 = { id: 'live2', kind: 'review', status: 'inReview', links: prLink(9) };
  const g = groupsOf([r1, r2]);
  check('two open reviews for one PR both stay in Reviews',
    (g['Reviews'] || []).includes('live1') && (g['Reviews'] || []).includes('live2'));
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
    (g['Completed'] || []).includes('ww1') && (g['Completed'] || []).includes('ww2'));
  check('work+work sharing a PR is never collapsed', rowCount([w1, w2]) === 2);
}

// 11. A collapsed review clone stays reachable for bulk-delete: the section's
//     select-all id set (`allIds`) includes the folded-away clone even though it
//     renders no row (CROW-877 review, Yellow 3).
{
  const work = { id: 'w11', kind: 'work', status: 'completed', links: prLink(11) };
  const clone = { id: 'c11', kind: 'review', status: 'completed', links: prLink(11) };
  check('merged PR renders only the work row', rowCount([work, clone]) === 1);
  const ids = allIdsFor([work, clone], 'Completed');
  check('select-all still reaches the collapsed review clone',
    ids.includes('w11') && ids.includes('c11'));
}

console.log('\ncrow#1813 paused sessions:');

// 12. Every status of a work session or job lands in exactly one section, so
//     none disappears from the sidebar.
{
  const statuses = ['active', 'paused', 'inReview', 'completed', 'archived'];
  for (const kind of ['work', 'job']) {
    for (const status of statuses) {
      const s = { id: `${kind}-${status}`, kind, status };
      const hits = T.groupSessions([s]).filter((g) => g.rows.some((r) => r.id === s.id));
      check(`${kind} / ${status} renders in exactly one section`, hits.length === 1);
    }
  }
}

// 13. A paused work session and a paused job each render once, in Paused.
{
  const work = { id: 'pw13', kind: 'work', status: 'paused' };
  const job = { id: 'pj13', kind: 'job', status: 'paused' };
  const g = groupsOf([work, job]);
  check('paused work session renders in Paused', (g['Paused'] || []).includes('pw13'));
  check('paused job renders in Paused', (g['Paused'] || []).includes('pj13'));
  check('paused job is not under Jobs', !(g['Jobs'] || []).includes('pj13'));
  check('paused work is not under Active', !(g['Active'] || []).includes('pw13'));
  check('each paused row renders once', rowCount([work, job]) === 2);
}

// 14. A paused review stays under Reviews, not Paused.
{
  const rev = { id: 'pr14', kind: 'review', status: 'paused', links: prLink(14) };
  const g = groupsOf([rev]);
  check('paused review renders under Reviews', (g['Reviews'] || []).includes('pr14'));
  check('paused review is not in Paused', !(g['Paused'] || []).includes('pr14'));
  check('paused review renders once', rowCount([rev]) === 1);
}

// 15. A paused Manager still drops out of the groups (renderSidebar's own
//     Manager pass draws it).
{
  const mgr = { id: 'pm15', kind: 'manager', status: 'paused' };
  check('paused Manager is in no group', rowCount([mgr]) === 0);
}

// 16. Paused sits between In Review and Completed.
{
  const list = [
    { id: 'c16', kind: 'work', status: 'completed' },
    { id: 'p16', kind: 'work', status: 'paused' },
    { id: 'i16', kind: 'work', status: 'inReview' },
    { id: 'a16', kind: 'work', status: 'active' },
  ];
  const titles = T.groupSessions(list).map((g) => g.title).join(',');
  check('section order is Active, In Review, Paused, Completed',
    titles === 'Active,In Review,Paused,Completed');
}

// 17. Select-all reaches paused rows: the Paused section's allIds lists them.
{
  const list = [
    { id: 'pw17', kind: 'work', status: 'paused' },
    { id: 'pj17', kind: 'job', status: 'paused' },
  ];
  const ids = allIdsFor(list, 'Paused');
  check('Paused allIds lists the paused work session and job',
    ids.length === 2 && ids.includes('pw17') && ids.includes('pj17'));
}

// 18. The real sidebar: an all-paused list shows its rows, not "No sessions",
//     and the Paused section's "All" button selects them.
{
  const sidebar = window.document.getElementById('sidebar');
  const list = [
    { id: 'pw18', name: 'paused-work', kind: 'work', status: 'paused' },
    { id: 'pj18', name: 'paused-job', kind: 'job', status: 'paused' },
  ];
  T.render(list);
  const dividers = [...sidebar.querySelectorAll('.divider-label')].map((n) => n.textContent);
  check('all-paused sidebar shows a Paused section', dividers.includes('Paused'));
  check('all-paused sidebar does not say "No sessions"', !sidebar.querySelector('.empty'));
  const names = [...sidebar.querySelectorAll('.session-row .name')].map((n) => n.textContent);
  check('both paused rows render in the sidebar',
    names.includes('paused-work') && names.includes('paused-job'));

  T.render(list, { selecting: true });
  const head = [...sidebar.querySelectorAll('.divider-sel')]
    .find((n) => n.querySelector('.divider-label').textContent === 'Paused');
  check('selection mode gives Paused a select-all header', !!head);
  if (head) head.querySelector('.divider-selall').onclick({ stopPropagation() {} });
  check('Paused select-all selects both paused rows',
    T.selectedSessionIDs.has('pw18') && T.selectedSessionIDs.has('pj18'));

  T.render([]);
  check('an empty list still says "No sessions"', !!sidebar.querySelector('.empty'));
}

// ---------------------------------------------------------------------------
// crow#1819: the Working shelf and inbox order, behind `threads.inbox`.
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
  console.log('\ncrow#1819 flag off: the sidebar is unchanged');
  {
    T.inbox = false;
    const list = [
      term('old', { inbox_at: at(1) }),
      term('busy', Object.assign({ inbox_at: at(9) }, WORKING_TERM)),
      sdk('sdkBusy', Object.assign({ inbox_at: at(5) }, WORKING_SDK)),
      term('new', { inbox_at: at(7) }),
    ];
    const g = groupsAt(list);
    check('no Working section', !('Working' in g));
    check('working rows stay in Active, in store order',
      (g.Active || []).join(' ') === 'old busy sdkBusy new');
    T.track([term('t', WORKING_TERM)], T0);
    T.track([term('t')], T0 + 100);
    check('…and nothing is held while it is off', !('Working' in groupsAt([term('t')], T0 + 200)));
  }

  console.log('\ncrow#1819 a running session moves to Working');
  {
    T.inbox = true;
    const list = [
      term('idle'),
      term('busy', WORKING_TERM),
      sdk('sdkBusy', WORKING_SDK),
      sdk('sdkIdle'),
      { id: 'rev', name: 'rev', kind: 'review', status: 'active', activity: 'working', agent_state: 'working' },
      term('inrev', Object.assign({ status: 'inReview' }, WORKING_TERM)),
      { id: 'job', name: 'job', kind: 'job', status: 'active', activity: 'working', agent_state: 'working' },
    ];
    const g = groupsAt(list, T0);
    check('a working terminal row is in Working, not Active',
      (g.Working || []).includes('busy') && !(g.Active || []).includes('busy'));
    check('a working SDK row is in Working', (g.Working || []).includes('sdkBusy'));
    check('a working review leaves Reviews', (g.Working || []).includes('rev') && !('Reviews' in g));
    check('a working session in review leaves In Review', (g.Working || []).includes('inrev') && !('In Review' in g));
    check('idle rows stay in Active', (g.Active || []).join(' ') === 'idle sdkIdle');
    check('a working job keeps its Jobs section', (g.Jobs || []).includes('job') && !(g.Working || []).includes('job'));
    check('Working sits right below Active', titlesOf(list, T0) === 'Jobs,Active,Working');
    const all = T.groupSessions(list, T0).find((x) => x.title === 'Working');
    check('Working\'s select-all ids are its rows', all.allIds.length === 4);
    const extra = { id: 'mgr', name: 'm', kind: 'manager', status: 'active', activity: 'working' };
    check('a Manager is still in no section', !T.groupSessions([extra], T0).length);
    check('a paused session stays in Paused',
      (groupsAt([term('p', Object.assign({ status: 'paused' }, WORKING_TERM))], T0).Paused || []).includes('p'));
  }

  console.log('\ncrow#1819 a session that needs you is never Working');
  {
    T.inbox = true;
    const list = [
      term('perm', Object.assign({ attention: 'permission_prompt' }, WORKING_TERM)),
      term('ask', Object.assign({ attention: 'question' }, WORKING_TERM)),
      sdk('approve', Object.assign({ pending_request: { id: 'r1', kind: 'command', tool_name: 'Bash' } }, WORKING_SDK)),
      sdk('plan', Object.assign({ pending_request: { id: 'r2', kind: 'plan', tool_name: 'ExitPlanMode' } }, WORKING_SDK)),
      sdk('question', Object.assign({ pending_request: { id: 'r3', kind: 'user_input', tool_name: 'AskUserQuestion' } }, WORKING_SDK)),
      term('exited', Object.assign({ agent_state: 'exited' }, { activity: 'working' })),
      term('limited', Object.assign({ usage_limit: { since: at(0) } }, WORKING_TERM)),
    ];
    const g = groupsAt(list, T0);
    check('no row with a request, an exited agent or a usage limit is in Working', !('Working' in g));
    check('all of them stay in Active', (g.Active || []).length === list.length);
  }

  console.log('\nan SDK turn that ended with background work running');
  {
    T.inbox = true;
    const task = (id, kind, parent) => ({ task_id: id, kind, parent_task_id: parent || null });
    const bg = (tasks, over) => sdk('bg', Object.assign(
      { activity: 'working', agent_state: 'idle', background_tasks: tasks }, over));
    const where = (s) => Object.keys(groupsAt([s], T0)).join(',');
    check('only a command (a dev server, say): back in Active', where(bg([task('b1', 'shell')])) === 'Active');
    check('…a Monitor too', where(bg([task('m1', 'monitor')])) === 'Active');
    check('subagents still running: in Working',
      where(bg([task('a1', 'subagent'), task('a2', 'subagent')])) === 'Working');
    check('…beside commands too', where(bg([task('b1', 'shell'), task('a1', 'subagent')])) === 'Working');
    check('a workflow counts as subagents do', where(bg([task('w1', 'workflow')])) === 'Working');
    check('from In Review as well', where(bg([task('a1', 'subagent')], { status: 'inReview' })) === 'Working');
    check('the last task ended and crowd holds `working` for the turn that reads it: still in Working',
      where(bg([])) === 'Working');
    check('a request still brings it back', where(bg([task('a1', 'subagent')],
      { activity: 'waiting', agent_state: 'waiting_permission', pending_request: { id: 'r', kind: 'command' } })) === 'Active');
    check('a usage limit too', where(bg([task('a1', 'subagent')], { usage_limit: { since: at(0) } })) === 'Active');
    check('a failed run too', where(bg([task('a1', 'subagent')],
      { activity: 'waiting', last_error_class: 'provider_error' })) === 'Active');
  }

  console.log('\ncrow#1979 the Working pill and the Working section use one test');
  {
    T.inbox = true;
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
        const inSection = 'Working' in groupsAt([s], T0);
        if (inSection) working++;
        // The row's pill, and the label the session switcher's card draws.
        const says = [drawn(s) === 'working', T.activityIndicator(s).label === 'Working'];
        if (says.some((v) => v !== inSection)) wrong.push([s.agent_runtime, activity, agent_state, Object.keys(extra)[0]].join('/'));
      }
    }
    check('every state of an active session: its row and its switcher card say Working exactly when it is in Working', !wrong.length);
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
    // Held on the shelf, a row keeps its pill. The pill reads the real clock.
    const now = Date.now();
    T.track([term('held', WORKING_TERM)], now);
    const after = term('held', { activity: 'done' });
    T.track([after], now);
    check('a terminal row held in Working for the 2 s grace still says Working',
      'Working' in groupsAt([after], now) && drawn(after) === 'working');
    check('…and isn\'t tinted as done yet', T.sessionRow(after).style.background !== 'var(--bg-done)');
    T.track([], now + 9000);
    check('…and then not', drawn(after) === null && T.sessionRow(after).style.background === 'var(--bg-done)');
  }

  console.log('\nthe last subagent ends while a command or Monitor runs on');
  {
    T.inbox = true;
    const task = (id, kind) => ({ task_id: id, kind, parent_task_id: null });
    const row = (tasks, over) => [sdk('s', Object.assign(
      { activity: 'working', agent_state: 'idle', background_tasks: tasks }, over))];
    const step = (list, now) => { T.track(list, now); return Object.keys(groupsAt(list, now)).join(','); };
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
      check('…it ends with only the ' + kind + ' left: Active at once', step(row([other]), t += 1000) === 'Active');
      check('…and stays there', step(row([other]), t += 1000) === 'Active');
      // No turn comes.
      step(row([other, task('b', 'subagent')]), t += 1000);
      step(row([other]), t += 1000);
      check('…no turn in 5 s: back in Active', step(row([other]), t + 5001) === 'Active');
      // The wait never hides something for you.
      for (const [what, over] of [
        ['a question', { activity: 'waiting', agent_state: 'waiting_permission', pending_request: { id: 'q', kind: 'user_input' } }],
        ['a failed run', { activity: 'waiting', last_error_class: 'provider_error' }],
        ['a usage limit', { usage_limit: { since: at(0) } }],
      ]) {
        step(row([other, task('c', 'subagent')]), t += 10000);
        step(row([other]), t += 1000);
        check('…' + what + ' ends the wait', step(row([other], over), t += 100) === 'Active');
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
    T.inbox = true;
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
    check('Active sorts newest first; rows with no inbox_at follow in store order',
      (g.Active || []).join(' ') === 'c b a none1 none2');
    check('In Review sorts too', (g['In Review'] || []).join(' ') === 'ir2 ir1');
    check('Reviews sorts too', (g.Reviews || []).join(' ') === 'rv2 rv1');
    check('Completed keeps store order', (g.Completed || []).join(' ') === 'done1 done2');
  }

  console.log('\ncrow#1819 a session that stops working returns to the top');
  {
    T.inbox = true;
    // An SDK session: crowd holds `working` for 2 s itself, so the row
    // comes back on the first payload that isn't working.
    const before = [sdk('a', { inbox_at: at(10) }), sdk('b', { inbox_at: at(20) }),
      sdk('c', Object.assign({ inbox_at: at(30) }, WORKING_SDK))];
    let g = groupsAt(before, T0);
    check('while it works: Active is the rest, newest first', (g.Active || []).join(' ') === 'b a'
      && (g.Working || []).join(' ') === 'c');
    const after = [before[0], before[1],
      sdk('c', { activity: 'done', agent_state: 'idle', inbox_at: at(40), unseen_completion: true })];
    T.track(before, T0);
    T.track(after, T0 + 1000);
    g = groupsAt(after, T0 + 1000);
    check('when its run ends it is back in Active, at the top, at once',
      (g.Active || []).join(' ') === 'c b a' && !('Working' in g));
    const failed = [before[0], before[1], sdk('c', { activity: 'waiting', agent_state: 'idle',
      last_error_class: 'provider_error', inbox_at: at(41) })];
    check('a failed run comes back to the top', (groupsAt(failed, T0).Active || [])[0] === 'c');
    const asks = [before[0], before[1], sdk('c', { activity: 'waiting', agent_state: 'waiting_permission',
      attention: 'question', pending_request: { id: 'q', kind: 'user_input' }, inbox_at: at(42) })];
    check('a question brings it to the top', (groupsAt(asks, T0).Active || [])[0] === 'c');
  }

  console.log('\ncrow#1819 a terminal row is held on Working for 2 s');
  {
    T.inbox = true;
    const working = [term('old', { inbox_at: at(5) }), term('t', Object.assign({ inbox_at: at(10) }, WORKING_TERM))];
    const doneRows = [working[0], term('t', { activity: 'done', inbox_at: at(20) })];
    T.track(working, T0);
    T.track(doneRows, T0 + 100);
    check('just after its turn ends it is still in Working', (groupsAt(doneRows, T0 + 100).Working || []).includes('t'));
    check('…at 1.9 s too', (groupsAt(doneRows, T0 + 2099).Working || []).includes('t'));
    check('…and after 2 s it is back in Active, at the top',
      (groupsAt(doneRows, T0 + 2101).Active || []).join(' ') === 't old');
    T.track(doneRows, T0 + 300);
    check('seeing it idle again does not restart the hold',
      (groupsAt(doneRows, T0 + 2101).Active || [])[0] === 't');

    // A chained turn: it works again inside the grace, and stays put.
    T.track(working, T0 + 3000);
    T.track(doneRows, T0 + 3100);
    T.track(working, T0 + 3500);
    check('a turn that starts again within the grace keeps it in Working',
      (groupsAt(working, T0 + 6000).Working || []).includes('t'));

    // Needing you is never held.
    const asking = [working[0], term('t', { activity: 'waiting', attention: 'permission_prompt', inbox_at: at(30) })];
    T.track(working, T0 + 7000);
    T.track(asking, T0 + 7100);
    check('a turn that ends in a permission prompt comes back at once',
      (groupsAt(asking, T0 + 7100).Active || [])[0] === 't' && !('Working' in groupsAt(asking, T0 + 7100)));
    const exited = [working[0], term('t', { activity: 'working', agent_state: 'exited', inbox_at: at(31) })];
    T.track(working, T0 + 8000);
    T.track(exited, T0 + 8100);
    check('an agent that exited comes back at once', (groupsAt(exited, T0 + 8100).Active || [])[0] === 't');

    // An SDK row gets no hold from the browser: crowd's is the only one.
    const sdkWorking = [sdk('s', WORKING_SDK)];
    const sdkDone = [sdk('s', { activity: 'done', agent_state: 'idle' })];
    T.track(sdkWorking, T0 + 9000);
    T.track(sdkDone, T0 + 9100);
    check('an SDK row is not held a second time', (groupsAt(sdkDone, T0 + 9100).Active || []).includes('s'));
  }

  console.log('\ncrow#1819 the real sidebar: the hold ends with a repaint');
  {
    T.inbox = true;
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
    check('the row renders under Working', namesUnder('Working').join(' ') === 't');
    timeouts.length = 0;
    T.setNow(T0 + 20100);
    T.repaint(doneRows);
    check('its turn ended: still under Working for the grace', namesUnder('Working').join(' ') === 't');
    const repaint = timeouts.find((x) => x.ms >= 2000);
    check('…and a repaint is scheduled for when the hold ends', !!repaint && repaint.ms <= 2100);
    T.setNow(T0 + 22200);
    if (repaint) repaint.fn();
    check('when it fires the row is back at the top of Active, with no new poll',
      namesUnder('Active').join(' ') === 't old' && !namesUnder('Working').length);
  }

  console.log('\ncrow#1819 Working folds, and remembers it');
  {
    T.inbox = true;
    window.localStorage.removeItem(T.WORKING_COLLAPSED_KEY);
    const sidebar = window.document.getElementById('sidebar');
    const list = [term('idle'), term('w1', WORKING_TERM), term('w2', WORKING_TERM)];
    T.setNow(T0 + 30000);
    T.render(list);
    let head = sidebar.querySelector('.divider-shelf');
    const toggle = head && head.querySelector('.shelf-toggle');
    check('Working has a toggle heading with its count',
      !!toggle && toggle.querySelector('.divider-label').textContent === 'Working'
      && toggle.querySelector('.shelf-count').textContent === '2' && toggle.getAttribute('aria-expanded') === 'true');
    check('…and its rows', sidebar.querySelectorAll('.session-row').length === 3);
    toggle.onclick({ stopPropagation() {} });
    head = sidebar.querySelector('.divider-shelf');
    check('a click folds it to the heading', sidebar.querySelectorAll('.session-row').length === 1
      && head.querySelector('.shelf-toggle').getAttribute('aria-expanded') === 'false'
      && head.querySelector('.shelf-count').textContent === '2');
    check('…and this browser remembers it', window.localStorage.getItem(T.WORKING_COLLAPSED_KEY) === '1');
    T.render(list);
    check('the next render keeps it folded', sidebar.querySelectorAll('.session-row').length === 1);
    T.render([term('w1', WORKING_TERM)]);
    check('a folded shelf with every session on it is not "No sessions"',
      !sidebar.querySelector('.empty') && !!sidebar.querySelector('.divider-shelf'));
    T.render(list, { selecting: true });
    const sel = sidebar.querySelector('.divider-shelf .divider-selall');
    check('selection mode gives Working a select-all', !!sel);
    if (sel) sel.onclick({ stopPropagation() {} });
    check('…that selects the working rows, folded or not',
      T.selectedSessionIDs.has('w1') && T.selectedSessionIDs.has('w2') && !T.selectedSessionIDs.has('idle'));
    T.render(list);
    sidebar.querySelector('.divider-shelf .shelf-toggle').onclick({ stopPropagation() {} });
    check('a second click unfolds it', sidebar.querySelectorAll('.session-row').length === 3
      && window.localStorage.getItem(T.WORKING_COLLAPSED_KEY) === null);
  }

  console.log('\nevery status section folds, flag or no flag, and remembers it');
  {
    T.inbox = false;
    window.localStorage.removeItem(T.SECTIONS_COLLAPSED_KEY);
    const sidebar = window.document.getElementById('sidebar');
    const headOf = (title) => [...sidebar.querySelectorAll('.divider')]
      .find((n) => n.querySelector('.divider-label').textContent === title);
    const toggleOf = (title) => headOf(title).querySelector('.shelf-toggle');
    const click = (title) => toggleOf(title).onclick({ stopPropagation() {} });
    const names = () => [...sidebar.querySelectorAll('.session-row .name')].map((n) => n.textContent).join(' ');
    const list = [term('a1'), term('a2'), term('rev', { status: 'inReview' }), term('p', { status: 'paused' }),
      { id: 'job', name: 'job', kind: 'job', status: 'active' },
      { id: 'rv', name: 'rv', kind: 'review', status: 'active' },
      term('d1', { status: 'completed' }), term('d2', { status: 'completed' })];
    T.setNow(T0 + 35000);
    T.render(list);
    const titles = ['Jobs', 'Active', 'Reviews', 'In Review', 'Paused', 'Completed'];
    check('each starts open, with a toggle', titles.every((t) => toggleOf(t).getAttribute('aria-expanded') === 'true'));
    check('…and its count', toggleOf('Active').querySelector('.shelf-count').textContent === '2');
    click('Completed');
    check('a click folds Completed alone', names() === 'job a1 a2 rv rev p'
      && toggleOf('Completed').getAttribute('aria-expanded') === 'false'
      && toggleOf('Completed').querySelector('.shelf-count').textContent === '2');
    click('Active');
    check('Active folds too', names() === 'job rv rev p');
    check('this browser remembers both',
      JSON.parse(window.localStorage.getItem(T.SECTIONS_COLLAPSED_KEY)).join(',') === 'Completed,Active');
    check('a quiet folded section shows no pill', !headOf('Active').querySelector('.sdk-pill'));
    T.repaint([term('a1'), term('a2', { attention: 'question' })].concat(list.slice(2)));
    const pill = headOf('Active').querySelector('.sdk-pill-label');
    check('a folded section says when a session in it needs you', !!pill && pill.textContent === 'Awaiting input'
      && names() === 'job rv rev p');
    T.repaint([term('a1', WORKING_TERM), sdk('a2', { activity: 'waiting', last_error_class: 'provider_error' })]
      .concat(list.slice(2)));
    check('a failed session shows ahead of a working one',
      headOf('Active').querySelector('.sdk-pill-label').textContent === 'Failed');
    // Sections other than Active, with a request on a row in them.
    click('In Review');
    click('Paused');
    const label = (title) => { const p = headOf(title).querySelector('.sdk-pill-label'); return p ? p.textContent : null; };
    for (const inbox of [false, true]) {
      T.inbox = inbox;
      const on = inbox ? ' (threads.inbox on)' : '';
      for (const [title, status] of [['In Review', 'inReview'], ['Paused', 'paused']]) {
        T.repaint([term('x', { status, attention: 'permission_prompt' })]);
        check(title + ' says a terminal session waits on an approval' + on,
          label(title) === (inbox ? 'Needs you' : 'Pending approval'));
        T.repaint([sdk('x', { status, activity: 'waiting', agent_state: 'waiting_permission', attention: 'question',
          pending_request: { id: 'q', kind: 'user_input' } })]);
        check(title + ' says an SDK session asked a question' + on,
          label(title) === (inbox ? 'Needs you' : 'Awaiting input'));
        for (const [runtime, make] of [['terminal', term], ['SDK', sdk]]) {
          const says = (over) => { T.repaint([make('x', Object.assign({ status }, over))]); return label(title); };
          check(title + ' says a ' + runtime + ' agent exited' + on, says({ agent_state: 'exited' }) === 'Agent exited');
          check('…and not its stale question' + on,
            says({ agent_state: 'exited', attention: 'question' }) === 'Agent exited');
          check('…and a usage limit' + on, says({ usage_limit: { since: at(0) } }) === 'Usage limit');
          // With the flag on a working In Review row is in Working instead.
          if (inbox && title === 'In Review') continue;
          check('…but not Working, which its open row doesn\'t say' + on,
            says({ activity: 'working', agent_state: 'working' }) === null);
        }
        T.repaint([sdk('x', { status, activity: 'waiting', last_error_class: 'provider_error' })]);
        check(title + ' says a run failed' + on, label(title) === 'Failed');
        T.repaint([sdk('x', { status, activity: 'done', unseen_completion: true })]);
        check('…but not an unseen completion' + on, label(title) === null);
      }
      T.repaint([term('x', { status: 'inReview' })]);
      check('a quiet In Review shows no pill' + on, label('In Review') === null);
      // Completed is still folded.
      T.repaint([term('x', { status: 'completed', attention: 'question' }),
        sdk('y', { status: 'completed', pending_request: { id: 'q', kind: 'user_input' } })]);
      check('Completed says nothing of a request a session left behind' + on, label('Completed') === null);
      T.repaint([{ id: 'x', name: 'x', kind: 'review', status: 'completed', review_failure: 'The review ended without a verdict' }]);
      check('…but says a review failed' + on, label('Completed') === 'Review failed');
    }
    T.inbox = false;
    T.repaint(list);
    click('In Review');
    click('Paused');
    T.render([term('a1')]);
    check('a folded section alone is not "No sessions"', !sidebar.querySelector('.empty') && names() === '');
    T.render(list, { selecting: true });
    headOf('Completed').querySelector('.divider-selall').onclick({ stopPropagation() {} });
    check('select-all reaches a folded section', [...T.selectedSessionIDs].join(' ') === 'd1 d2');
    T.render(list);
    click('Completed');
    click('Active');
    check('a second click unfolds them', names() === 'job a1 a2 rv rev p d1 d2'
      && window.localStorage.getItem(T.SECTIONS_COLLAPSED_KEY) === null);
  }

  console.log('\ncrow#1819 the flag comes from list-sessions');
  {
    T.inbox = false;
    const sidebar = window.document.getElementById('sidebar');
    const list = [term('idle'), term('w', WORKING_TERM)];
    let flags = { 'threads.inbox': true };
    T.setRpc(async (method) => (method === 'list-sessions' ? { sessions: list, flags } : {}));
    T.setNow(T0 + 40000);
    await T.refreshSessions();
    check('flags["threads.inbox"] true turns the shelf on', T.inbox === true && !!sidebar.querySelector('.divider-shelf'));
    flags = { 'threads.inbox': false };
    await T.refreshSessions();
    check('false turns it off at the next poll', T.inbox === false && !sidebar.querySelector('.divider-shelf'));
    flags = undefined;
    await T.refreshSessions();
    check('an older crowd with no flags reads as off', T.inbox === false);
  }

  console.log('\ncrow#1819 an idle poll still does not rebuild (crow#1799)');
  {
    T.inbox = true;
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

  T.inbox = false;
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
      outline() === 'D:Active | R:loose | R:p | N:2 | R>c1 | R>c2 | R:last');
    check('no child draws a second time in its own section', sidebarEl.querySelectorAll('.session-row').length === 5
      && !outline().includes('D:In Review'));
    check('the line says how many', line('p').querySelector('.nested-count').textContent === '2 child sessions');
    check('an open line shows no pill', !line('p').querySelector('.sdk-pill'));
    T.render([term('p'), term('c', under('p')), term('gc', under('c')), term('ggc', under('gc'))]);
    check('a child\'s own children sit in the same family, one level deep', outline() === 'D:Active | R:p | N:3 | R>c | R>gc | R>ggc');
    T.render([term('c', under('gone')), term('d')]);
    check('a session whose parent is gone is its own row', outline() === 'D:Active | R:c | R:d');
    T.render([term('a', under('b')), term('b', under('a')), term('self', under('self'))]);
    check('parents in a loop hide nothing', outline() === 'D:Active | R:a | R:b | R:self');
    T.render([term('kid', under('a')), term('a', under('b')), term('b', under('a'))]);
    check('…nor does a session below one', outline() === 'D:Active | R:kid | R:a | R:b');
  }

  console.log('\ncrow#1984 Managers: an extra one tops its family, the primary is no one\'s parent here');
  {
    T.render([PRIMARY, term('w', under(PRIMARY.id)), manager('m1'), manager('m2'), term('c', under('m1')), term('gc', under('c')),
      term('done', under('m1', { status: 'completed' }))]);
    check('an extra Manager\'s sessions draw under its row at the top; the primary\'s stay in their sections',
      outline() === 'R:m1 | N:2 | R>c | R>gc | R:m2 | D:Active | R:w | D:Completed | R:done');
    T.render([manager('m1'), Object.assign(manager('m2'), under('m1')), term('c', under('m2'))]);
    check('a Manager another one started keeps its own place, with its own family', outline() === 'R:m1 | R:m2 | N:1 | R>c');
    T.render([PRIMARY, manager('m1'), term('c', under('m1'))]);
    check('sessions only under a Manager: no "No sessions"', !sidebarEl.querySelector('.empty'));
  }

  console.log('\ncrow#1984 open and finished sessions nest apart, so neither hides the other');
  {
    T.render([term('p', { status: 'completed' }), term('open', under('p')), term('done', under('p', { status: 'completed' }))]);
    check('an open child of a finished parent stays in Active; a finished one is under its parent',
      outline() === 'D:Active | R:open | D:Completed | R:p | N:1 | R>done');
    T.render([term('p'), term('mid', under('p', { status: 'completed' })), term('gc', under('mid'))]);
    check('an open grandchild nests under the open grandparent', outline() === 'D:Active | R:p | N:1 | R>gc | D:Completed | R:mid');
  }

  console.log('\ncrow#1984 folding a PR\'s duplicate rows keeps every family whole');
  {
    const done = (id, extra) => term(id, Object.assign({ status: 'completed' }, extra));
    const clone = (id, n, extra) => done(id, Object.assign({ kind: 'review', links: prLink(n) }, extra));
    T.render([done('A'), done('k1', under('A')), done('W', { links: prLink(70) }), clone('R', 70, under('A')), done('k2', under('A'))]);
    check('a work row that replaces another family\'s review clone stays out of that family',
      outline() === 'D:Completed | R:A | N:2 | R>k1 | R>k2 | R:W');
    T.render([clone('R', 70), done('X'), done('W', { links: prLink(70) }), done('k1', under('W')), done('k2', under('W'))]);
    check('a work row that takes an earlier clone\'s place brings its children', outline() === 'D:Completed | R:W | N:2 | R>k1 | R>k2 | R:X');
    T.render([done('A'), clone('R', 70, under('A')), done('B'), done('W', under('B', { links: prLink(70) })), done('k', under('B'))]);
    check('…and one that is nested itself stays under its own parent', outline() === 'D:Completed | R:A | R:B | N:2 | R>W | R>k');
    T.render([done('A'), done('W', { links: prLink(70) }), clone('R', 70, under('A')), done('c', under('R'))]);
    check('a child of a folded clone nests under the next session up', outline() === 'D:Completed | R:A | N:1 | R>c | R:W');
    T.render([done('W', { links: prLink(70) }), clone('R', 70), done('c', under('R')), done('gc', under('c'))]);
    check('…and with none it tops its own family', outline() === 'D:Completed | R:W | R:c | N:1 | R>gc');
    T.render([clone('R', 70), clone('R', 70)]);
    check('a clone listed twice still draws once', outline() === 'D:Completed | R:R');
    check('select-all reaches the folded clone, once', allIdsFor([done('A'), done('W', { links: prLink(70) }),
      clone('R', 70, under('A'))], 'Completed').join() === 'A,W,R');
  }

  console.log('\ncrow#1984 the line folds; this browser remembers it');
  {
    T.render(family());
    fold('p');
    check('folding hides the children and keeps the count', outline() === 'D:Active | R:loose | R:p | N:2 folded | R:last');
    check('it is remembered by parent', T.nestedCollapsedIDs.join() === 'p'
      && JSON.parse(window.localStorage.getItem(T.NESTED_COLLAPSED_KEY)).join() === 'p');
    T.render(family());
    check('the next render keeps it folded', outline().includes('N:2 folded'));
    T.select('c2');
    T.render(family());
    check('the open session stays visible under it', outline() === 'D:Active | R:loose | R:p | N:2 folded | R>c2 | R:last');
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
    check('an approval beats a question, Working and the rest', pillOf([unread, working, question, approval]) === 'Pending approval');
    check('a question beats Working', pillOf([working, question]) === 'Awaiting input');
    check('Working beats an exited agent', pillOf([exited, working]) === 'Working');
    check('an exited agent beats a failed run', pillOf([failed, exited]) === 'Agent exited');
    check('a failed run beats an unread one', pillOf([unread, failed]) === 'Failed');
    check('idle members: no pill', pillOf([sdk('i1'), term('i2')]) === null);
    check('a terminal row asking a question reads Awaiting input',
      pillOf([term('t', { activity: 'working' }), term('tq', { activity: 'waiting', attention: 'question' })]) === 'Awaiting input');
    check('a terminal permission prompt reads Pending approval',
      pillOf([term('tp', { attention: 'permission_prompt' })]) === 'Pending approval');
    check('completed members never draw a pill', pillOf([sdk('c', { status: 'completed', unseen_completion: true })]) === null);
    check('a parent\'s Waiting on N stands in for its unread completion (crow#1830)', pillOf([waiting]) === 'Waiting on 1');
    check('…and outranks another member\'s', pillOf([unread, waiting]) === 'Waiting on 1');
    check('…but not a question or a working agent', pillOf([waiting, question]) === 'Awaiting input' && pillOf([waiting, working]) === 'Working');
    check('an In review or Paused parent waiting on its children says so too',
      pillOf([Object.assign({}, waiting, { status: 'inReview' })]) === 'Waiting on 1'
      && pillOf([Object.assign({}, waiting, { status: 'paused' })]) === 'Waiting on 1');
    check('a completed parent draws nothing', pillOf([Object.assign({}, waiting, { status: 'completed' })]) === null);
    T.inbox = true;
    check('with threads.inbox on the labels are the inbox\'s', pillOf([question]) === 'Needs you');
    T.inbox = false;

    T.render([term('p'), sdk('w', under('p', WORKING_SDK)),
      sdk('q', under('p', { activity: 'waiting', pending_request: { id: 'r', kind: 'user_input' } }))]);
    fold('p');
    check('the folded line shows the count and the most urgent pill', outline() === 'D:Active | R:p | N:2 Awaiting input folded');
    fold('p');
  }

  console.log('\ncrow#1830 with threads.inbox on, a parent waiting on its children sits in Working');
  {
    T.inbox = true;
    const kids = [{ id: 'k', name: 'k', status: 'active', pill: 'working', pr: null }];
    const waiting = sdk('wp', { activity: 'done', unseen_completion: true, children: kids });
    const done = sdk('dp', { activity: 'done', unseen_completion: true,
      children: [{ id: 'k2', name: 'k2', status: 'completed', pill: null, pr: null }] });
    const asking = sdk('ap', { activity: 'waiting', children: kids,
      pending_request: { id: 'r', kind: 'command', tool_name: 'Bash' } });
    const terminalParent = term('tp', { children: kids });
    const g = groupsAt([waiting, done, asking, terminalParent], T0);
    check('a waiting parent is in Working', (g.Working || []).includes('wp') && !(g.Active || []).includes('wp'));
    check('one whose children all finished is back in Active', (g.Active || []).includes('dp'));
    check('one that needs you is in Active', (g.Active || []).includes('ap'));
    check('a terminal parent keeps its place', (g.Active || []).includes('tp'));
    const inReview = sdk('rp', { status: 'inReview', activity: 'done', unseen_completion: true, children: kids });
    const paused = sdk('pp', { status: 'paused', activity: 'done', unseen_completion: true, children: kids });
    const g2 = groupsAt([inReview, paused], T0);
    check('an In review parent waiting on its children is in Working too',
      (g2.Working || []).includes('rp') && !(g2['In Review'] || []).includes('rp'));
    check('a Paused one stays in Paused, which the shelf doesn\'t draw from', (g2.Paused || []).includes('pp'));
    T.inbox = false;
    check('flag off: no Working section', !('Working' in groupsAt([waiting], T0)));
  }

  console.log('\ncrow#1984 with threads.inbox on, a family moves to Working and back as one');
  {
    T.inbox = true;
    const at = (sec) => new Date(T0 + sec * 1000).toISOString();
    const parent = sdk('p', { inbox_at: at(1) });
    const busy = sdk('w', under('p', Object.assign({ inbox_at: at(2) }, WORKING_SDK)));
    const asks = sdk('q', under('p', { inbox_at: at(3), activity: 'waiting', pending_request: { id: 'r', kind: 'command', tool_name: 'Bash' } }));
    const other = sdk('o', { inbox_at: at(2) });
    let g = groupsAt([other, parent, busy], T0);
    check('a working child takes its idle parent along', (g.Working || []).join(' ') === 'p w' && (g.Active || []).join(' ') === 'o');
    g = groupsAt([other, parent, busy, asks], T0);
    check('a child that needs you brings the family back to Active, at its own time', !('Working' in g)
      && (g.Active || []).join(' ') === 'p q w o');
    g = groupsAt([other, parent, sdk('i', under('p', { inbox_at: at(0) }))], T0);
    check('an idle family sorts by its newest session', (g.Active || []).join(' ') === 'o p i');
    T.inbox = false;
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
    check('a session that gets a parent moves under it, keeping its node', outline() === 'D:Active | R:p | N:2 | R>c | R>x'
      && rowOf('x') === row && line('p') === head);
    T.repaint([term('c', under('p')), term('x', under('p'))]);
    check('deleting the parent puts its children back as rows', outline() === 'D:Active | R:c | R:x' && rowOf('x') === row);
  }

  console.log('\ncrow#1984 multi-select, and what is left of groups and Settle');
  {
    T.render(family(), { selecting: true });
    const selAll = line('p').querySelector('.divider-selall');
    check('in selection mode the line has a select-all', !!selAll);
    if (selAll) selAll.onclick({ stopPropagation() {} });
    check('…that ticks the children only', [...T.selectedSessionIDs].sort().join() === 'c1,c2');
    check('the section\'s select-all reaches nested sessions', T.groupSessions(family())[0].allIds.length === 5);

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
    check('sessions that were in a group, or settled, are plain rows', outline() === 'D:Active | R:a | R:s');
  }

  // -------------------------------------------------------------------------
  // crow#1828: the Snoozed section, behind `threads.snooze`.
  // -------------------------------------------------------------------------
  const INDEFINITE = '9999-12-31T23:59:59.000Z';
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

  console.log('\ncrow#1828 flag off: a snoozed session stays where it was');
  {
    T.inbox = false;
    T.snooze = false;
    const list = [term('a'), term('z', { snoozed_until: at(3600), snoozed_at: at(0) })];
    const g = groupsAt(list, T0);
    check('no Snoozed section', !('Snoozed' in g));
    check('the snoozed row is in Active as before', (g.Active || []).join(' ') === 'a z');
    T.setNow(T0);
    T.render(list);
    check('no Snoozed heading in the sidebar', !sidebar.querySelector('.divider-snoozed'));
    check('no snooze badge', !sidebar.querySelector('.snooze-badge'));
    T.render([term('w', { snooze_woke: true, last_snooze_wake_reason: 'timer' })]);
    check('no Woke pill', !sidebar.querySelector('.snooze-woke-badge'));
  }

  console.log('\ncrow#1828 a snoozed session moves to Snoozed, soonest wake first');
  {
    T.snooze = true;
    const list = [
      term('a'),
      term('later', { snoozed_until: at(7200) }),
      term('forever', { snoozed_until: INDEFINITE }),
      term('soon', { snoozed_until: at(600) }),
      term('p', { status: 'paused', snoozed_until: at(900) }),
      { id: 'rv', name: 'rv', kind: 'review', status: 'active', snoozed_until: at(1200) },
      term('done', { status: 'completed' }),
    ];
    const g = groupsAt(list, T0);
    check('snoozed rows leave Active, Paused and Reviews',
      (g.Active || []).join(' ') === 'a' && !('Paused' in g) && !('Reviews' in g));
    check('Snoozed sorts soonest wake first, indefinitely last',
      (g.Snoozed || []).join(' ') === 'soon p rv later forever');
    check('Snoozed sits just above Completed', titlesOf(list, T0) === 'Active,Snoozed,Completed');

    T.inbox = true;
    check('with threads.inbox on too, a snoozed working row is Snoozed, not Working',
      (groupsAt([term('w', Object.assign({ snoozed_until: at(60) }, WORKING_TERM))], T0).Snoozed || []).join() === 'w');
    T.inbox = false;

    const extra = { id: 'mgr2', name: 'Manager 2', kind: 'manager', status: 'active', snoozed_until: at(60) };
    check('a snoozed extra Manager is under Snoozed', (groupsAt([extra], T0).Snoozed || []).join() === 'mgr2');
    const primary = { id: '00000000-0000-0000-0000-000000000000', name: 'Manager', kind: 'manager',
      status: 'active', snoozed_until: at(60) };
    check('the primary Manager is never in Snoozed', !('Snoozed' in groupsAt([primary], T0)));
  }

  console.log('\ncrow#1828 where Snoozed sits');
  {
    T.snooze = true;
    const list = [term('a'), term('z', { snoozed_until: at(1200) }), term('done', { status: 'completed' })];
    check('above Completed, below the rest', titlesOf(list, T0) === 'Active,Snoozed,Completed');
    T.snooze = false;
  }

  console.log('\ncrow#1828 Snoozed is folded by default, with a count, and remembers an unfold');
  {
    T.snooze = true;
    window.localStorage.removeItem(T.SNOOZED_EXPANDED_KEY);
    T.setSnoozedExpanded(false);
    const list = [term('a'), term('z1', { snoozed_until: at(3600) }), term('z2', { snoozed_until: INDEFINITE }),
      { id: 'mgr2', name: 'Manager 2', kind: 'manager', status: 'active', snoozed_until: at(60) }];
    T.setNow(T0);
    T.render(list);
    let head = sidebar.querySelector('.divider-snoozed');
    const toggle = head && head.querySelector('.shelf-toggle');
    check('a Snoozed heading with its count', !!toggle
      && toggle.querySelector('.divider-label').textContent === 'Snoozed'
      && toggle.querySelector('.shelf-count').textContent === '3');
    check('folded by default: no snoozed rows', toggle && toggle.getAttribute('aria-expanded') === 'false'
      && rowsUnder('Snoozed').length === 0 && namesOf([...sidebar.querySelectorAll('.session-row')]) === 'a');
    check('the snoozed extra Manager is not drawn with the Managers',
      ![...sidebar.querySelectorAll('.session-row .name')].some((n) => n.textContent === 'Manager 2'));
    toggle.onclick({ stopPropagation() {} });
    head = sidebar.querySelector('.divider-snoozed');
    check('a click unfolds it', head.querySelector('.shelf-toggle').getAttribute('aria-expanded') === 'true'
      && namesOf(rowsUnder('Snoozed')) === 'Manager 2 z1 z2');
    check('…and this browser remembers it', window.localStorage.getItem(T.SNOOZED_EXPANDED_KEY) === '1');
    const badges = rowsUnder('Snoozed').map((r) => (r.querySelector('.snooze-badge') || {}).textContent);
    check('each row says when it wakes', badges[1] && badges[1].startsWith('Until ') && badges[2] === 'Snoozed');
    const z1 = rowsUnder('Snoozed')[1].querySelector('.snooze-badge');
    check('…and its tooltip says what else wakes it',
      /Snoozed until/.test(z1.title) && /an approval, a question, a failed run or your message/.test(z1.title));
    T.render(list, { selecting: true });
    const sel = sidebar.querySelector('.divider-snoozed .divider-selall');
    if (sel) sel.onclick({ stopPropagation() {} });
    check('selection mode gives Snoozed a select-all',
      !!sel && T.selectedSessionIDs.has('z1') && T.selectedSessionIDs.has('z2') && !T.selectedSessionIDs.has('a'));
    T.render(list);
    sidebar.querySelector('.divider-snoozed .shelf-toggle').onclick({ stopPropagation() {} });
    check('a second click folds it again', rowsUnder('Snoozed').length === 0
      && window.localStorage.getItem(T.SNOOZED_EXPANDED_KEY) === null);
    T.render([term('z1', { snoozed_until: at(3600) })]);
    check('a folded Snoozed with every session in it is not "No sessions"',
      !sidebar.querySelector('.empty') && !!sidebar.querySelector('.divider-snoozed'));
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
    check('picked PR events are in the tooltip', /a change request or a merge or close\.$/.test(view.title));
  }

  console.log('\ncrow#1828 a woken session shows Woke until it is opened');
  {
    T.snooze = true;
    T.setNow(T0);
    T.render([term('w', { snooze_woke: true, last_snooze_wake_reason: 'failed_run', last_snooze_wake_at: at(0) })]);
    const pill = sidebar.querySelector('.snooze-woke-badge');
    check('a Woke pill on its row, back in its own section', !!pill && pill.textContent === 'Woke'
      && namesOf(rowsUnder('Active')) === 'w');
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

  console.log('\ncrow#1828 a snoozed session nests nowhere (crow#1984)');
  {
    T.snooze = true;
    T.setSnoozedExpanded(true);
    T.select(null);
    const list = [
      term('p'),
      term('c', under('p')),
      term('z1', under('p', { snoozed_until: at(3600) })),
      term('z2', { snoozed_until: at(600) }),
      term('open', under('z2')),
      Object.assign(manager('zm'), { snoozed_until: at(1200) }),
      term('mc', under('zm')),
    ];
    T.setNow(T0);
    T.render(list);
    check('Snoozed stays one list in wake order; an awake child of a snoozed parent stays in its section',
      outline() === 'D:Active | R:p | N:1 | R>c | R:open | R:mc | D:Snoozed | R:z2 | R:zm | R:z1');
    T.setSnoozedExpanded(false);
    T.render(list);
    check('folded, Snoozed draws no rows', outline() === 'D:Active | R:p | N:1 | R>c | R:open | R:mc | D:Snoozed');
    T.snooze = false;
    T.render(list);
    check('with snoozing off they all nest again', outline() === 'R:zm | N:1 | R>mc | D:Active | R:p | N:2 | R>c | R>z1 | R:z2 | N:1 | R>open');
  }

  console.log('\ncrow#1828 the flag comes from list-sessions');
  {
    T.snooze = false;
    let flags = { 'threads.snooze': true };
    const list = [term('a'), term('z', { snoozed_until: at(3600) })];
    T.setRpc(async (method) => (method === 'list-sessions' ? { sessions: list, flags } : {}));
    T.setNow(T0);
    await T.refreshSessions();
    check('flags["threads.snooze"] true turns Snoozed on', T.snooze === true && !!sidebar.querySelector('.divider-snoozed'));
    flags = {};
    await T.refreshSessions();
    check('off at the next poll, and the row is back in Active', T.snooze === false
      && !sidebar.querySelector('.divider-snoozed') && namesOf(rowsUnder('Active')) === 'a z');
  }

  T.snooze = false;
  T.inbox = false;
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
