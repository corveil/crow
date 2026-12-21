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
  const dividers = [...sidebar.querySelectorAll('.divider')].map((n) => n.textContent);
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
    // An SDK turn that ended with background work running: at its prompt.
    const background = sdk('bg', { activity: 'working', agent_state: 'idle', background_tasks: [{ task_id: 't1' }] });
    check('an SDK row with only background work comes back to Active',
      (groupsAt([background], T0).Active || []).includes('bg'));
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
    sidebar.querySelector('.shelf-toggle').onclick({ stopPropagation() {} });
    check('a second click unfolds it', sidebar.querySelectorAll('.session-row').length === 3
      && window.localStorage.getItem(T.WORKING_COLLAPSED_KEY) === null);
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

  T.inbox = false;
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
