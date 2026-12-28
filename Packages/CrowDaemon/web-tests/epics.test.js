const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// CROW-1609: the Ticket Board's Epics section, the ticket-card epic chip, the
// epic filter, and the Cascade action. Same harness as board.test.js: the real
// client scripts, with module state reached through an epilogue.
const epilogue = `
;globalThis.__t = {
  get boardData(){return boardData;},
  set selectedBoard(v){selectedBoard=v;},
  set ticketSort(v){ticketSort=v;},
  set ticketRepoFilter(v){ticketRepoFilter=v;},
  get ticketFilter(){return ticketFilter;},
  set ticketFilter(v){ticketFilter=v;},
  set ticketSearch(v){ticketSearch=v;},
  get ticketEpicFilter(){return ticketEpicFilter;},
  set ticketEpicFilter(v){ticketEpicFilter=v;},
  set epicsCollapsed(v){epicsCollapsed=v;},
  set sessions(v){sessions=v;},
  get ticketSelectionMode(){return ticketSelectionMode;},
  set ticketSelectionMode(v){ticketSelectionMode=v;},
  get selectedIssueIDs(){return selectedIssueIDs;},
  set rpc(v){rpc = v;},
  set selectSession(v){selectSession = v;},
  set alertModal(v){alertModal = v;},
  renderBoard(){ return renderBoard(); },
  collectEpics(i){ return collectEpics(i); },
};
`;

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
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run (app.js threw before it)'); process.exit(2); }

const EPIC_URL = 'https://github.com/corveil/crow/issues/1600';
const epicFields = {
  parent_key: 'corveil/crow#1600', parent_summary: 'Epics on the board',
  parent_url: EPIC_URL, parent_progress: { done: 3, total: 7 },
};
const iso = (h) => new Date(Date.now() - h * 3600 * 1000).toISOString();
const ticket = (n, extra) => Object.assign({
  id: 'github:corveil/crow#' + n, number: n, title: 'Ticket ' + n, state: 'open',
  url: 'https://github.com/corveil/crow/issues/' + n, repo: 'corveil/crow', provider: 'github',
  project_status: 'Backlog', updated_at: iso(n % 10), labels: [], linked_session_id: null,
  is_epic: false,
}, extra || {});

const withEpic = {
  done_last_24h: 0,
  counts: { All: 4 },
  issues: [
    ticket(1601, Object.assign({ project_status: 'In Progress', pr_number: 1700,
      pr_url: 'https://github.com/corveil/crow/pull/1700', pr_state: 'open' }, epicFields)),
    ticket(1602, Object.assign({ project_status: 'In Review', pr_number: 1701,
      pr_url: 'https://github.com/corveil/crow/pull/1701', pr_state: 'merged' }, epicFields)),
    ticket(1603, Object.assign({ project_status: 'Backlog' }, epicFields)),
    ticket(42, { title: 'A ticket with no epic' }),
  ],
};
const noEpic = {
  done_last_24h: 0,
  counts: { All: 2 },
  issues: [ticket(10), ticket(11, { parent_key: null, parent_url: null, parent_progress: null })],
};

const doc = window.document;
const q = (sel) => doc.querySelectorAll(sel);
const board = doc.getElementById('board');
let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };
function render(payload) {
  T.boardData.tickets = payload; T.selectedBoard = 'tickets'; T.renderBoard();
}
function reset() {
  T.ticketSort = 'updated_desc'; T.ticketRepoFilter = 'All'; T.ticketFilter = 'All';
  T.ticketSearch = ''; T.ticketEpicFilter = 'All'; T.epicsCollapsed = false; T.sessions = [];
  T.ticketSelectionMode = false; T.selectedIssueIDs.clear();
}
const flush = () => new Promise((r) => setImmediate(r));

console.log('No epics:');
reset();
render(noEpic);
check('no Epics section', q('.epics-section').length === 0);
check('no epic cards', q('.epic-card').length === 0);
check('no Epic filter select', q('select.ticket-epic').length === 0);
check('no epic chips on cards', q('.epic-chip').length === 0);
check('ticket cards still render', q('.card-list .board-card').length === 2);

console.log('\nOne epic:');
reset();
render(withEpic);
check('one Epics section', q('.epics-section').length === 1);
check('heading counts 1 epic', q('.epics-count')[0].textContent === '1');
check('one epic card', q('.epic-card').length === 1);
const card = q('.epic-card')[0];
check('epic title', card.querySelector('.card-title').textContent === 'Epics on the board');
check('epic link chip reads Epic #1600', [...card.querySelectorAll('.link-chip')]
  .some((a) => a.textContent === 'Epic #1600' && a.getAttribute('href') === EPIC_URL));
check('done/total from the tracker (3/7), not the board', card.querySelector('.epic-count').textContent === '3/7 done');
check('progress bar fill at 43%', card.querySelector('.epic-bar-fill').style.width === '43%');
check('open PRs: only the open one (merged #1701 is out)',
  card.querySelector('.epic-prs-label').textContent === '1 open PR'
  && [...card.querySelectorAll('.epic-prs .link-chip')].map((a) => a.textContent).join() === 'PR #1700');
check('View Epic button links the epic', [...card.querySelectorAll('.open-link-btn')]
  .some((a) => a.textContent === 'View Epic' && a.getAttribute('href') === EPIC_URL));
check('Show tickets counts its 3 board tickets', [...card.querySelectorAll('.epic-filter-btn')]
  .some((b) => b.textContent === 'Show tickets (3)'));
const cascade = card.querySelector('.epic-cascade-btn');
check('Cascade button present and enabled', cascade && cascade.textContent === 'Cascade' && !cascade.disabled);
check('Epic filter select lists the epic', [...q('select.ticket-epic option')].some((o) => o.value === EPIC_URL));
check('epic chip on each of its 3 tickets', q('.card-list .epic-chip').length === 3);
check('chip names the epic', q('.card-list .epic-chip')[0].textContent.includes('Epics on the board'));
check('ticket without an epic has no chip', (() => {
  const c = [...q('.card-list .board-card')].find((x) => /no epic/.test(x.textContent));
  return c && !c.querySelector('.epic-chip');
})());

console.log('\nEpic filter:');
reset();
T.ticketFilter = 'Backlog';
render(withEpic);
[...q('.epic-filter-btn')][0].onclick();
check('filter set to the epic', T.ticketEpicFilter === EPIC_URL);
check('status segment cleared to All so every sub-ticket shows', T.ticketFilter === 'All');
check('only the epic\'s 3 sub-tickets listed', q('.card-list .board-card').length === 3
  && !/no epic/.test(doc.querySelector('.card-list').textContent));
check('epic card marked active', q('.epic-card.active').length === 1);
check('button now clears', [...q('.epic-filter-btn')][0].textContent === 'Show all tickets');
[...q('.epic-filter-btn')][0].onclick();
check('clearing restores every ticket', T.ticketEpicFilter === 'All' && q('.card-list .board-card').length === 4);
q('.card-list .epic-chip')[0].onclick({ stopPropagation() {} });
check('clicking a card\'s epic chip filters to that epic', T.ticketEpicFilter === EPIC_URL
  && q('.card-list .board-card').length === 3);
render(noEpic);
check('a stale epic filter resets when the epic leaves the board', T.ticketEpicFilter === 'All');

console.log('\nProgress fallback and an epic of your own:');
reset();
render({
  counts: {}, issues: [
    ticket(5, { provider: 'jira', parent_key: 'PROJ-100', parent_summary: 'Jira epic',
      parent_url: 'https://acme.atlassian.net/browse/PROJ-100', project_status: 'Done', state: 'closed' }),
    ticket(6, { provider: 'jira', parent_key: 'PROJ-100', parent_summary: 'Jira epic',
      parent_url: 'https://acme.atlassian.net/browse/PROJ-100' }),
    ticket(1600, { title: 'My own epic', is_epic: true, sub_issues: { done: 2, total: 2 },
      labels: [{ name: 'epic' }] }),
  ],
});
const jira = [...q('.epic-card')].find((c) => /Jira epic/.test(c.textContent));
check('a tracker without progress counts the board tickets (1/2)',
  jira && jira.querySelector('.epic-count').textContent === '1/2 done'
  && /board/.test(jira.querySelector('.epic-count').title));
check('Jira epic ref is its key', jira && /PROJ-100/.test(jira.querySelector('.card-meta').textContent));
const own = [...q('.epic-card')].find((c) => /My own epic/.test(c.textContent));
check('an is_epic ticket is an epic card', !!own);
check('its progress is its own sub-issues', own && own.querySelector('.epic-count').textContent === '2/2 done');
check('a finished epic can\'t be cascaded', own && own.querySelector('.epic-cascade-btn').disabled);
check('finished epics sort after unfinished ones', q('.epic-card')[0] === jira);
check('the epic ticket\'s own card carries an Epic badge', [...q('.card-list .epic-badge')]
  .some((b) => b.textContent === 'Epic · 2/2'));

console.log('\nFolding:');
reset();
render(withEpic);
q('.epics-head')[0].onclick();
check('heading click folds the section', q('.epics-section.collapsed').length === 1 && q('.epic-card').length === 0);
check('folded heading still counts', q('.epics-count')[0].textContent === '1');
q('.epics-head')[0].onclick();
check('a second click unfolds it', q('.epic-card').length === 1);

console.log('\nUnsafe epic URL:');
reset();
render({ counts: {}, issues: [ticket(7, Object.assign({}, epicFields,
  { parent_url: 'javascript:alert(1)', parent_progress: { done: 0, total: 2 } }))] });
check('Cascade is disabled for a non-http(s) epic link', q('.epic-cascade-btn')[0].disabled);
check('no epic href rendered for it', ![...q('.epic-card a')].some((a) => /javascript/.test(a.getAttribute('href') || '')));

// CROW-1721: the Epics section follows the status tab, by each epic's own state.
// The board holds tickets closed since yesterday (the Done column), so a closed
// epic ticket, and a closed parent named by a still-open ticket, both reach it.
const CLOSED_PARENT = 'https://github.com/corveil/crow/issues/1650';
const OPEN_DONE = 'https://github.com/corveil/crow/issues/1660';
const mixed = {
  counts: {}, issues: [
    // An open epic: a parent named by a Backlog ticket, open on the tracker.
    ticket(1601, Object.assign({}, epicFields, { parent_state: 'open' })),
    // A closed parent still named by an open Backlog ticket.
    ticket(1651, { parent_key: 'corveil/crow#1650', parent_summary: 'Closed parent epic',
      parent_url: CLOSED_PARENT, parent_state: 'closed', parent_progress: { done: 3, total: 4 } }),
    // A closed epic ticket of your own, in Done (like corveil/corveil#5616).
    ticket(5616, { title: 'Closed epic ticket', is_epic: true, state: 'closed', project_status: 'Done',
      sub_issues: { done: 5, total: 5 }, labels: [{ name: 'epic' }] }),
    // An open epic whose sub-tickets are all done: it is still open.
    ticket(1661, { project_status: 'Done', state: 'closed', parent_key: 'corveil/crow#1660',
      parent_summary: 'Open epic, all done', parent_url: OPEN_DONE, parent_state: 'open',
      parent_progress: { done: 2, total: 2 } }),
    // A Jira epic: no parent state, so it counts as open.
    ticket(5, { provider: 'jira', parent_key: 'PROJ-100', parent_summary: 'Jira epic',
      parent_url: 'https://acme.atlassian.net/browse/PROJ-100' }),
  ],
};
const epicTitles = () => [...q('.epic-card .card-title')].map((t) => t.textContent);
const epicOptions = () => [...q('select.ticket-epic option')].map((o) => o.value).filter((v) => v !== 'All');

console.log('\nEpics follow the status tab:');
for (const tab of ['Backlog', 'Ready', 'In Progress', 'In Review']) {
  reset();
  T.ticketFilter = tab;
  render(mixed);
  const titles = epicTitles();
  check(tab + ': open epics only', titles.length === 3
    && titles.includes('Epics on the board') && titles.includes('Open epic, all done') && titles.includes('Jira epic'));
  check(tab + ': no closed epic ticket, no closed parent',
    !titles.includes('Closed epic ticket') && !titles.includes('Closed parent epic'));
}
reset();
T.ticketFilter = 'Backlog';
render(mixed);
check('the heading counts the open epics', q('.epics-count')[0].textContent === '3');
check('the Epic select lists the same epics as the section',
  epicOptions().length === 3 && !epicOptions().includes(CLOSED_PARENT)
  && !epicOptions().includes('https://github.com/corveil/crow/issues/5616'));
check('an open epic with every sub-ticket done still sorts last', epicTitles()[2] === 'Open epic, all done');
check('no Closed badge on the open tabs', q('.epic-closed-badge').length === 0);

reset();
T.ticketFilter = 'Done';
render(mixed);
check('Done: closed epics only', epicTitles().length === 2
  && epicTitles().includes('Closed epic ticket') && epicTitles().includes('Closed parent epic'));
check('Done: the Epic select lists them too', epicOptions().length === 2
  && epicOptions().includes(CLOSED_PARENT) && epicOptions().includes('https://github.com/corveil/crow/issues/5616'));
check('Done: each closed epic is marked Closed', q('.epic-card .epic-closed-badge').length === 2);
check('a closed epic can\'t be cascaded', [...q('.epic-cascade-btn')].every((b) => b.disabled && /closed/.test(b.title)));

reset();
T.ticketFilter = 'All';
render(mixed);
const all = epicTitles();
check('All: every epic', all.length === 5);
check('All: open epics first, closed ones last',
  all.slice(3).sort().join() === 'Closed epic ticket,Closed parent epic');
check('All: only the closed ones are marked Closed', q('.epic-closed-badge').length === 2);

console.log('\nA tab with no epics for it:');
reset();
T.ticketFilter = 'Done';
render(withEpic);
check('no Epics section', q('.epics-section').length === 0);
check('no Epic select', q('select.ticket-epic').length === 0);
check('the ticket list still renders (empty on Done)', /No tickets in this view/.test(board.textContent));

console.log('\nAn epic filter survives a tab that hides its epic:');
reset();
T.ticketFilter = 'Backlog';
render(mixed);
// The chip on a Backlog ticket whose epic is closed still filters to it: it
// clears the status segment to All, where the closed epic shows.
const closedChip = [...q('.card-list .epic-chip')].find((c) => /Closed parent epic/.test(c.textContent));
closedChip.onclick({ stopPropagation() {} });
check('the chip filters to the closed epic, on All', T.ticketEpicFilter === CLOSED_PARENT && T.ticketFilter === 'All'
  && epicTitles().includes('Closed parent epic'));
// The #5616 case: a closed epic's leftover Backlog tickets, on Backlog.
T.ticketFilter = 'Backlog';
render(mixed);
const listed = () => [...q('.card-list .board-card .card-title')].map((t) => t.textContent);
check('Backlog keeps the closed epic\'s filter', T.ticketEpicFilter === CLOSED_PARENT);
check('and lists only its Backlog tickets', listed().join() === 'Ticket 1651');
check('its card stays listed, active, among the open epics', epicTitles().length === 4
  && epicTitles().includes('Closed parent epic') && q('.epic-card.active').length === 1
  && /Closed parent epic/.test(q('.epic-card.active')[0].textContent));
check('and the Epic select still shows it', epicOptions().length === 4
  && doc.querySelector('select.ticket-epic').value === CLOSED_PARENT);
// An open epic's Done sub-tickets, on Done.
reset();
T.ticketFilter = 'All';
render(mixed);
[...q('.epic-card')].find((c) => /Open epic, all done/.test(c.textContent)).querySelector('.epic-filter-btn').onclick();
T.ticketFilter = 'Done';
render(mixed);
check('Done keeps an open epic\'s filter', T.ticketEpicFilter === OPEN_DONE);
check('and lists only its Done sub-tickets, not other Done tickets', listed().join() === 'Ticket 1661');
check('Done shows the closed epics plus the filtered open one', epicTitles().length === 3
  && epicTitles().includes('Open epic, all done'));
// Clearing the filter drops the open epic from Done again.
[...q('.epic-card.active .epic-filter-btn')][0].onclick();
check('clearing the filter from its card', T.ticketEpicFilter === 'All');
T.ticketFilter = 'Done';
render(mixed);
check('Done lists only closed epics once the filter is clear', epicTitles().length === 2
  && !epicTitles().includes('Open epic, all done'));

// CROW-1721: the desktop app opens `_blank` links from a bubbling click listener
// on `window` (tauri-plugin-opener), skipping clicks already default-prevented.
// A link button must let its click reach it, as the pill does.
console.log('\nLink buttons reach the opener\'s window listener:');
const opened = [];
const opener = (e) => {
  if (e.defaultPrevented) return;
  const a = e.composedPath().find((n) => n.nodeName && n.nodeName.toUpperCase() === 'A');
  if (!a || !a.href || a.target !== '_blank') return;
  e.preventDefault(); // the plugin opens the browser and cancels the webview's navigation
  opened.push(a.getAttribute('href'));
};
window.addEventListener('click', opener);
const click = (node) => node.dispatchEvent(new window.MouseEvent('click', { bubbles: true, cancelable: true, button: 0 }));
reset();
render(withEpic);
const viewEpic = [...q('.epic-card .open-link-btn')].find((a) => a.textContent === 'View Epic');
opened.length = 0;
click(viewEpic);
check('View Epic reaches the window listener', opened.join() === EPIC_URL);
opened.length = 0;
click(q('.epic-card .link-chip')[0]);
check('the epic pill does too, as before', opened.join() === EPIC_URL);
const issueCard = [...q('.card-list .board-card')].find((c) => /Ticket 1601/.test(c.textContent));
const viewIssue = [...issueCard.querySelectorAll('.open-link-btn')].find((a) => a.textContent === 'View Issue');
const viewPR = [...issueCard.querySelectorAll('.open-link-btn')].find((a) => a.textContent === 'View PR');
opened.length = 0;
click(viewIssue); click(viewPR);
check('View Issue and View PR reach it', opened.join() === 'https://github.com/corveil/crow/issues/1601,https://github.com/corveil/crow/pull/1700');

console.log('\nSelect mode still ignores link clicks:');
reset();
T.ticketSelectionMode = true;
render(withEpic);
const selCard = () => [...q('.card-list .board-card')].find((c) => /Ticket 1603/.test(c.textContent));
const ISSUE_1603 = 'https://github.com/corveil/crow/issues/1603';
opened.length = 0;
click([...selCard().querySelectorAll('.open-link-btn')].find((a) => a.textContent === 'View Issue'));
check('View Issue opens in select mode', opened.join() === ISSUE_1603);
check('and the card\'s selection doesn\'t change', !T.selectedIssueIDs.has(ISSUE_1603) && !selCard().classList.contains('selected'));
opened.length = 0;
click(selCard().querySelector('.link-chip'));
check('the Issue pill opens without toggling either', opened.join() === ISSUE_1603 && !T.selectedIssueIDs.has(ISSUE_1603));
click(selCard().querySelector('.card-title'));
check('a click elsewhere on the card still selects it', T.selectedIssueIDs.has(ISSUE_1603));
click([...selCard().querySelectorAll('.open-link-btn')].find((a) => a.textContent === 'View Issue'));
check('and a link click leaves it selected', T.selectedIssueIDs.has(ISSUE_1603));
window.removeEventListener('click', opener);

(async () => {
  console.log('\nCascade:');
  reset();
  const calls = [];
  T.alertModal = (m) => calls.push(['alert', m]);
  T.selectSession = () => {};
  T.rpc = async (method, params) => {
    calls.push([method, params]);
    switch (method) {
      case 'workspace-list': return { workspaces: [{ id: 'w1', name: 'Corveil' }] };
      case 'defaults-get': return { defaults: { manager_workspace: 'Corveil' } };
      case 'work-on-issue': return { route: 'start-work', status: 'ok', session_id: 'new-1', session_name: 'crow-1600-cascade-x' };
      default: return {};
    }
  };
  render(withEpic);
  q('.epic-cascade-btn')[0].onclick();
  await flush(); await flush();
  const box = doc.querySelector('#board .quick-spawn');
  check('Cascade opens New', !!box);
  check('with the cascade as its text', box && box.querySelector('.qs-prompt').value === '/crow-cascade-epic ' + EPIC_URL);
  check('which names the epic, and no Manager', box && /session that cascades corveil\/crow#1600/.test(box.querySelector('.nb-plan').textContent)
    && !/Manager/.test(box.querySelector('.nb-plan').textContent));
  check('nothing created before confirming', !calls.some(([m]) => m === 'work-on-issue'));
  box.querySelector('.qs-send').click();
  await flush(); await flush();
  const start = calls.find(([m]) => m === 'work-on-issue');
  check('Start makes a cascade session on the epic', !!start && start[1].url === EPIC_URL && start[1].cascade === true
    && !('cascade_flags' in start[1]));
  check('and no Manager', !calls.some(([m]) => m === 'create-manager'));
  check('no error shown', !calls.some(([m]) => m === 'alert'));

  // Once the epic has a cascade session, the card goes to it instead of
  // starting another.
  let selected = null;
  T.selectSession = (id) => { selected = id; };
  const cascadeText = () => q('.epic-cascade-btn')[0].textContent;
  const onEpic = (over) => Object.assign({ id: 's-9', kind: 'work', name: 'renamed', status: 'active', ticket_url: EPIC_URL }, over);
  T.sessions = [onEpic({ is_cascade: false })];
  render(withEpic);
  check('a plain session on the epic isn\'t its cascade', cascadeText() === 'Cascade');
  T.sessions = [onEpic({ id: 's-8', status: 'completed', is_cascade: true }), onEpic({ is_cascade: true })];
  render(withEpic);
  check('a cascade session shows Go to Cascade, whatever its name', cascadeText() === 'Go to Cascade');
  q('.epic-cascade-btn')[0].onclick();
  check('and goes to the open one', selected === 's-9');
  T.sessions = [onEpic({ id: 's-8', status: 'completed', is_cascade: true })];
  render(withEpic);
  q('.epic-cascade-btn')[0].onclick();
  check('or to a finished one, when that is all there is', selected === 's-8');
  T.sessions = [{ id: 'mgr-9', kind: 'manager', name: 'cascade corveil/crow#1600' }];
  render(withEpic);
  q('.epic-cascade-btn')[0].onclick();
  check('a cascade an older Crow started in a Manager is still reached', selected === 'mgr-9');

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
