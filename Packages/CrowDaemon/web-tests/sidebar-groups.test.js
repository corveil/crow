const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// Sidebar grouping/dedup regression tests (CROW-877). Runs the REAL app.js in a
// jsdom VM and drives `groupSessions` directly — the pure section-assignment
// helper behind renderSidebar. Same loader shape as row.test.js / board.test.js.
const epilogue = `
;globalThis.__t = {
  groupSessions(list){ return groupSessions(list); },
  // crow#1813: drive the real renderSidebar for the "No sessions" and
  // select-all checks.
  render(list, { selecting = false } = {}){
    sessions = list; sessionsLoaded = true; selectionMode = selecting;
    selectedSessionIDs.clear(); lastSidebarSig = null; renderSidebar();
  },
  get selectedSessionIDs(){ return selectedSessionIDs; },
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
window.setTimeout = () => 0;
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

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
