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

(async () => {
  console.log('\nCascade:');
  reset();
  const calls = [];
  T.alertModal = (m) => calls.push(['alert', m]);
  T.rpc = async (method, params) => {
    calls.push([method, params]);
    switch (method) {
      case 'list-agents': return { agents: [{ kind: 'claude', name: 'Claude Code', default: true }] };
      case 'workspace-list': return { workspaces: [{ id: 'w1', name: 'Corveil' }] };
      case 'agents-get': return { agents: { effective: { manager: 'claude' } } };
      case 'defaults-get': return { defaults: { manager_workspace: 'Corveil' } };
      case 'create-manager': return { session_id: 'new-1', name: params.name, seeded: true };
      default: return {};
    }
  };
  render(withEpic);
  q('.epic-cascade-btn')[0].onclick();
  await flush(); await flush();
  const dialog = doc.querySelector('.new-manager-card');
  check('Cascade opens the New Manager dialog', !!dialog);
  check('dialog is titled for the epic', dialog && /Cascade Epic #1600/.test(dialog.querySelector('.text-prompt-title').textContent));
  check('dialog says what will run', dialog && dialog.textContent.includes('/crow-cascade-epic ' + EPIC_URL));
  const ok = dialog && [...dialog.querySelectorAll('button')].find((b) => b.textContent === 'Start Cascade');
  check('primary button reads Start Cascade', !!ok);
  check('nothing created before confirming', !calls.some(([m]) => m === 'create-manager'));
  ok.onclick();
  await flush(); await flush();
  const create = calls.find(([m]) => m === 'create-manager');
  check('confirming calls create-manager', !!create);
  check('seeded with /crow-cascade-epic <url>', create && create[1].prompt === '/crow-cascade-epic ' + EPIC_URL);
  check('named for the epic', create && create[1].name === 'cascade corveil/crow#1600');
  check('in the chosen workspace', create && create[1].workspace === 'Corveil');
  check('no error shown', !calls.some(([m]) => m === 'alert'));

  // Once that Manager exists, the card goes to it instead of starting another.
  let selected = null;
  T.selectSession = (id) => { selected = id; };
  T.sessions = [{ id: 'mgr-9', kind: 'manager', name: 'cascade corveil/crow#1600' }];
  render(withEpic);
  const go = q('.epic-cascade-btn')[0];
  check('a running cascade shows Go to Cascade', go.textContent === 'Go to Cascade');
  go.onclick();
  check('Go to Cascade selects that Manager', selected === 'mgr-9');

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
