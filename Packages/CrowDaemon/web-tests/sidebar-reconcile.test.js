const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// The sidebar reconciles in place (crow#1858). Before, renderSidebar tore every
// row down whenever any session field moved, and while agents worked a field
// moved on every poll (`doing_now`, `context.tokens`, `usage.used_tokens`,
// `agent_runner.live_tasks`, `recording` detail), so every pulsing dot and the
// brand mark's formation restarted every second. These drive the REAL
// renderSidebar and assert on DOM node identity. Same loader shape as
// sidebar-groups.test.js.
const epilogue = `
;globalThis.__t = {
  // A fresh, forced render, as on load.
  render(list){
    sessions = list; sessionsLoaded = true; lastSidebarSig = null; renderSidebar();
  },
  // A poll: the sessions as they are now, no forced rebuild.
  repaint(list){ sessions = list; sessionsLoaded = true; renderSidebar(); },
  force(){ lastSidebarSig = null; renderSidebar(); },
  coldStart(){ sessions = []; sessionsLoaded = false; sidebarCacheHit = false; lastSidebarSig = null; renderSidebar(); },
  set debug(v){ uiConfig.debugMode = v; },
  set inbox(v){ threadsInboxOn = v; },
  setGroups(on, list){ applySessionGroups(on, list); },
  foldSection(title, v){ setSectionCollapsed(title, v); },
  foldGroup(section, id, v){ setGroupCollapsed(section, id, v); },
  set selecting(v){ selectionMode = v; if (!v) selectedSessionIDs.clear(); },
  select(id){ selectedSessionIDs.add(id); },
  set selectedId(v){ selectedId = v; },
  set live(v){ liveById = v; },
  signature: (s) => sessionRowSignature(s),
  setNow(ms){ Date.now = () => ms; },
  diag: [],
};
window.crowDiag.count = (name, n) => { globalThis.__t.diag.push([name, typeof n === 'number' ? n : 1]); };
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

const sidebar = realGet('sidebar');
const rows = () => [...sidebar.querySelectorAll('.session-row')];
const rowMap = () => new Map(rows().map((r) => [r.dataset.sessionId, r]));
const rowIds = () => rows().map((r) => r.dataset.sessionId);
const brand = () => sidebar.querySelector('.brand-mark');
const top = () => sidebar.querySelector('.sidebar-top');
const renders = () => T.diag.filter(([n]) => n === 'sidebar_renders').length;
const rowsRebuilt = () => T.diag.filter(([n]) => n === 'sidebar_rows_rebuilt').reduce((a, [, n]) => a + n, 0);
const clone = (x) => JSON.parse(JSON.stringify(x));

// Three SDK agents working, one idle terminal row, one paused row.
function fleet() {
  const working = (id, n) => ({
    id, name: 'agent-' + n, kind: 'work', status: 'active', agent_kind: 'claude',
    agent_runtime: 'sdk', activity: 'working', agent_state: 'working',
    working_since: '2026-12-20T10:00:00Z',
    doing_now: 'Reading files', context: { tokens: 42000, last_request_at: '2026-12-20T10:00:00Z' },
    usage: { used_tokens: 1000 }, agent_runner: { live_tasks: 1 },
    recording: { gateway: { state: 'ok' },
      transcripts: { state: 'uploading', uploaded: 1, total: 3, detail: 'uploading 1 of 3' } },
  });
  return [
    working('w1', 1), working('w2', 2), working('w3', 3),
    { id: 't1', name: 'term', kind: 'work', status: 'active', agent_kind: 'claude', activity: 'idle' },
    { id: 'p1', name: 'paused', kind: 'work', status: 'paused', agent_kind: 'claude', activity: 'idle' },
  ];
}

T.setNow(Date.parse('2026-12-20T10:05:00Z'));

console.log('crow#1858 per-poll field ticks keep every node:');
{
  T.debug = false; T.inbox = false;
  let list = fleet();
  T.render(list);
  const before = rowMap(), b = brand(), tp = top();
  check('five rows render', before.size === 5);
  const r0 = renders();
  for (const [field, mutate] of [
    ['doing_now', (s) => { s.doing_now = 'Running tests'; }],
    ['context.tokens', (s) => { s.context.tokens = 42300; s.context.last_request_at = '2026-12-20T10:01:00Z'; }],
    ['usage.used_tokens', (s) => { s.usage.used_tokens = 5000; }],
    ['agent_runner.live_tasks', (s) => { s.agent_runner.live_tasks = 2; }],
  ]) {
    list = clone(list);
    mutate(list[1]);
    T.repaint(list);
    const after = rowMap();
    check(`${field}: every row keeps its DOM node`, [...before].every(([id, n]) => after.get(id) === n));
    check(`${field}: brand mark and top stack are kept`, brand() === b && top() === tp);
  }
  check('no field tick counts a sidebar render', renders() === r0);
  const pill = before.get('w2').querySelector('.sdk-pill');
  check('doing_now reaches the kept pill\'s tooltip in place', pill && pill.title === 'Running tests');
}

console.log('crow#1858 recording detail outside debug mode rebuilds nothing:');
{
  T.debug = false;
  let list = fleet();
  T.render(list);
  const before = rowMap(), kids = [...sidebar.children];
  const r0 = renders(), rb0 = rowsRebuilt();
  list = clone(list);
  for (const s of list) if (s.recording) {
    s.recording.transcripts.detail = 'uploading 2 of 3 (240 KB)';
    s.recording.transcripts.uploaded = 2;
  }
  T.repaint(list);
  const after = [...sidebar.children];
  check('every sidebar child is the same node', kids.length === after.length && kids.every((n, i) => after[i] === n));
  check('no render and no row rebuilt', renders() === r0 && rowsRebuilt() === rb0);
  check('rows unchanged', [...before].every(([id, n]) => rowMap().get(id) === n));
}

console.log('crow#1858 in debug mode only the drawn recording state updates a row:');
{
  T.debug = true;
  let list = fleet();
  T.render(list);
  const before = rowMap();
  const r0 = renders();
  list = clone(list);
  list[0].recording.transcripts.detail = 'still uploading';
  T.repaint(list);
  check('detail text alone rebuilds nothing (row not expanded)', renders() === r0
    && [...before].every(([id, n]) => rowMap().get(id) === n));
  list = clone(list);
  list[0].recording.transcripts.uploaded = 2;
  const rb0 = rowsRebuilt();
  T.repaint(list);
  const after = rowMap();
  check('an uploaded count change renders once, into the rows there are', renders() - r0 === 1 && rowsRebuilt() === rb0
    && [...before].every(([id, n]) => after.get(id) === n));
  T.debug = false;
}

console.log('crow#1858 three agents working for many polls render nothing:');
{
  let list = fleet();
  T.render(list);
  const before = rowMap();
  const r0 = renders();
  for (let i = 0; i < 30; i++) {
    list = clone(list);
    for (const s of list.slice(0, 3)) {
      s.doing_now = 'step ' + i;
      s.context.tokens += 137;
      s.usage.used_tokens += 50;
      s.agent_runner.live_tasks = i % 3;
      s.recording.transcripts.detail = 'tick ' + i;
    }
    T.repaint(list);
  }
  check('30 polls of three working agents: zero DOM renders', renders() === r0);
  check('...and every row node is still the first one', [...before].every(([id, n]) => rowMap().get(id) === n));
}

console.log('crow#1858 a real change draws only its row:');
{
  let list = fleet();
  T.render(list);
  const before = rowMap(), b = brand(), tp = top();
  const rb0 = rowsRebuilt();
  list = clone(list);
  list[3].name = 'term-renamed';
  T.repaint(list);
  const after = rowMap();
  check('the renamed row keeps its node and shows the name', after.get('t1') === before.get('t1')
    && after.get('t1').textContent.includes('term-renamed'));
  check('every other row is kept', [...before].filter(([id]) => id !== 't1').every(([id, n]) => after.get(id) === n));
  check('no row rebuilt', rowsRebuilt() === rb0);
  check('brand mark and top stack kept', brand() === b && top() === tp);
}

console.log('crow#1858 order and section changes move nodes:');
{
  let list = fleet();
  T.render(list);
  const before = rowMap();
  // Reorder within Active.
  list = clone(list);
  [list[0], list[2]] = [list[2], list[0]];
  T.repaint(list);
  const after = rowMap();
  check('a reorder keeps every node', [...before].every(([id, n]) => after.get(id) === n));
  check('...and the DOM follows the new order', rowIds().join(',') === 'w3,w2,w1,t1,p1');
  // A row leaves (archived elsewhere) — the rest keep their nodes.
  list = clone(list).filter((s) => s.id !== 'w2');
  T.repaint(list);
  const gone = rowMap();
  check('a removed row leaves the DOM', !gone.has('w2') && !before.get('w2').parentNode);
  check('the rest keep their nodes', ['w1', 'w3', 't1', 'p1'].every((id) => gone.get(id) === before.get(id)));
  // A paused row resumes: it moves to Active (its status shows).
  list = clone(list);
  list.find((s) => s.id === 'p1').status = 'active';
  T.repaint(list);
  const moved = rowMap();
  check('a section change lands the row in its new section', rowIds().join(',') === 'w3,w1,t1,p1'
    && ![...sidebar.querySelectorAll('.divider-label')].some((d) => d.textContent === 'Paused'));
  check('...and the other rows keep their nodes', ['w1', 'w3', 't1'].every((id) => moved.get(id) === before.get(id)));
}

console.log('crow#1858 the Working shelf (crow#1819):');
{
  T.inbox = true;
  let list = fleet();
  T.render(list);
  const shelf = () => [...sidebar.querySelectorAll('.divider')].find((d) => /Working/.test(d.textContent));
  check('working agents sit on the Working shelf', !!shelf());
  const before = rowMap(), sh = shelf();
  list = clone(list);
  for (const s of list.slice(0, 3)) { s.doing_now = 'shelf tick'; s.context.tokens += 1; }
  T.repaint(list);
  const after = rowMap();
  check('a tick keeps every row and the shelf header', [...before].every(([id, n]) => after.get(id) === n) && shelf() === sh);
  // One agent stops working and asks a question: it leaves the shelf.
  list = clone(list);
  Object.assign(list[1], { activity: 'waiting', agent_state: 'waiting', pending_request: { kind: 'user_input' } });
  T.repaint(list);
  const left = rowMap();
  check('the agent that left the shelf keeps its node and reads Needs you', left.get('w2') === before.get('w2')
    && left.get('w2').textContent.includes('Needs you'));
  check('the other rows keep their nodes', ['w1', 'w3', 't1', 'p1'].every((id) => left.get(id) === before.get(id)));
  check('the shelf header keeps its node and shows its new count', shelf() === sh && /2/.test(shelf().textContent));
  T.inbox = false;
}

console.log('a folded heading over working agents (crow#1858):');
for (const what of ['section', 'group']) {
  T.inbox = false;
  T.setGroups(what === 'group', [{ id: 'g', name: 'G', origin: 'manual' }]);
  let list = fleet().map((s) => Object.assign(s, what === 'group' && s.status === 'active' ? { group_id: 'g' } : {}));
  const fold = (v) => (what === 'group' ? T.foldGroup('Active', 'g', v) : T.foldSection('Active', v));
  const head = () => (what === 'group' ? sidebar.querySelector('.group-heading')
    : [...sidebar.querySelectorAll('.divider')].find((d) => d.querySelector('.divider-label').textContent === 'Active'));
  const toggle = () => head().querySelector('button');
  const pill = () => head().querySelector('.sdk-pill');
  T.render(list);
  toggle().focus();
  const h = head(), t = toggle();
  t.click();
  check(what + ': a click folds it, keeping the toggle and its focus', head() === h && toggle() === t
    && window.document.activeElement === t && t.getAttribute('aria-expanded') === 'false' && pill().textContent === 'Working');
  const p = pill(), dot = p.querySelector('.sdk-pill-dot');
  let kept = true;
  for (let i = 0; i < 5; i++) {
    list = clone(list);
    for (const s of list) if (s.activity === 'working') s.doing_now = 'step ' + i;
    T.repaint(list);
    kept = kept && head() === h && pill() === p && p.querySelector('.sdk-pill-dot') === dot
      && window.document.activeElement === t && p.title === 'step ' + i;
  }
  check('…each new step keeps the heading, its dot and focus, and updates the tooltip', kept);
  list = clone(list);
  Object.assign(list[1], { activity: 'waiting', agent_state: 'waiting_permission', pending_request: { kind: 'user_input' } });
  T.repaint(list);
  check('…a new status is drawn into the same heading', head() === h && window.document.activeElement === t
    && pill().textContent === 'Awaiting input');
  t.click();
  check('…and the kept toggle still unfolds it', head() === h && t.getAttribute('aria-expanded') === 'true'
    && !pill() && rowIds().includes('w1'));
  fold(false);
}
T.setGroups(false, []);

console.log('crow#1858 selection mode:');
{
  let list = fleet();
  T.render(list);
  T.selecting = true;
  T.force();
  const before = rowMap();
  check('selection mode renders selecting rows', rows().every((r) => r.classList.contains('selecting')));
  check('the bulk bar shows', !!sidebar.querySelector('.bulk-bar'));
  T.select('w1');
  T.repaint(list);
  const after = rowMap();
  check('selecting one row marks it in place, its box checked', after.get('w1') === before.get('w1')
    && after.get('w1').classList.contains('multi-selected') && after.get('w1').querySelector('.row-check').checked);
  after.get('w1').querySelector('.row-check').click();
  T.repaint(list);
  check('a click on the box clears it', rowMap().get('w1') === before.get('w1')
    && !rowMap().get('w1').classList.contains('multi-selected') && !rowMap().get('w1').querySelector('.row-check').checked);
  check('the unselected rows keep their nodes', ['w2', 'w3', 't1', 'p1'].every((id) => after.get(id) === before.get(id)));
  T.selecting = false;
  T.repaint(list);
  check('leaving selection mode rebuilds the rows plain', rows().every((r) => !r.classList.contains('selecting')
    && r !== before.get(r.dataset.sessionId) && !r.querySelector('.row-check')));
}

console.log('crow#1898 a changed row is updated in place:');
{
  const pr = (over) => Object.assign({ has_pr: true, checks: 'passing', review: 'approved', merge: 'mergeable',
    is_merged: false, has_blockers: false, ready_to_merge: false }, over);
  const live = (over) => ({ w1: { pr_link: { label: 'PR #7' }, pr: pr(over) } });
  T.live = live();
  let list = fleet();
  T.render(list);
  const row = rowMap().get('w1');
  const dot = row.querySelector('.dot'), pillDot = row.querySelector('.sdk-pill-dot');
  const badge = row.querySelector('.pr-badge');
  const kept = () => rowMap().get('w1') === row && row.querySelector('.dot') === dot
    && row.querySelector('.sdk-pill-dot') === pillDot && dot.classList.contains('pulse');
  check('a working row pulses', dot.classList.contains('pulse') && !!pillDot);

  // Which nodes left the row, even for an instant: re-inserting one restarts
  // its animation too.
  const watcher = new window.MutationObserver(() => {});
  watcher.observe(row, { childList: true, subtree: true });
  const pulled = () => watcher.takeRecords().flatMap((r) => [...r.removedNodes])
    .some((n) => n === dot || n === pillDot || n.contains(dot) || n.contains(pillDot));

  const sig = T.signature(list[0]), r0 = renders(), rb0 = rowsRebuilt();
  T.live = live({ merge: 'unknown' });
  check('merge going from mergeable to unknown signs the same', T.signature(list[0]) === sig);
  T.repaint(list);
  check('...and renders nothing', renders() === r0 && kept());

  T.live = live({ checks: 'failing', has_blockers: true, merge: 'conflicting', reviewing_by: 'pat' });
  T.repaint(list);
  check('a PR badge change keeps the row and its dots', kept() && !pulled());
  check('...and shows on the same badge', row.querySelector('.pr-badge') === badge
    && /Checks failing.*Conflicts/.test(badge.title) && badge.style.color === 'var(--red)'
    && row.textContent.includes('being reviewed by @pat'));

  list = clone(list);
  Object.assign(list[0], { ticket_badge: 'Issue #42', ticket_title: 'A title', repo: 'acme/api', branch: 'b', running_subagents: 2 });
  T.repaint(list);
  check('new badges and context lines go in around the kept dots', kept() && !pulled()
    && ['Issue #42', 'A title', 'acme/api · b'].every((t) => row.textContent.includes(t)) && !!row.querySelector('.subagent-badge'));
  const order = [...row.children].map((n) => n.className);
  check('...in the order a fresh row has', JSON.stringify(order)
    === JSON.stringify((T.force(), [...rowMap().get('w1').children].map((n) => n.className))));

  // From here on, the row the forced rebuild made.
  const row2 = rowMap().get('w1'), dot2 = row2.querySelector('.dot'), pill2 = row2.querySelector('.sdk-pill-dot');
  list = clone(list);
  Object.assign(list[0], { activity: 'waiting', agent_state: 'waiting', pending_request: { kind: 'command', tool_name: 'Bash' } });
  T.repaint(list);
  check('Working to Pending approval keeps both dots, now orange', rowMap().get('w1') === row2
    && row2.querySelector('.dot') === dot2 && row2.querySelector('.sdk-pill-dot') === pill2
    && dot2.style.background === 'var(--orange)' && dot2.classList.contains('pulse')
    && row2.textContent.includes('Pending approval') && !row2.querySelector('.sdk-elapsed'));
  list = clone(list);
  Object.assign(list[0], { activity: 'idle', agent_state: 'idle', pending_request: null, ticket_badge: null, running_subagents: 0 });
  T.repaint(list);
  check('idle: the pill and ticket badge go, the dot stops pulsing', rowMap().get('w1') === row2
    && !row2.querySelector('.sdk-pill') && !row2.textContent.includes('Issue #42') && !dot2.classList.contains('pulse'));

  list = clone(list);
  Object.assign(list[3], { ticket_badge: 'Issue #9', ticket_state: 'closed' });
  T.repaint(list);
  const tb = rowMap().get('t1').querySelector('.badge');
  check('a closed ticket is purple', tb.classList.contains('badge-closed') && tb.title === 'Issue closed');
  list = clone(list);
  list[3].ticket_state = 'open';
  T.repaint(list);
  check('...and reopened, the same badge is plain', rowMap().get('t1').querySelector('.badge') === tb
    && !tb.classList.contains('badge-closed') && !tb.hasAttribute('title') && !tb.hasAttribute('aria-label'));
  check('no row was rebuilt but the forced ones', rowsRebuilt() - rb0 === 5);
  T.live = {};
}

console.log('crow#1898 a Manager row keeps its drag grip and menu:');
{
  const mgr = (id, name) => ({ id, name, kind: 'manager', is_primary_manager: false, status: 'active', agent_kind: 'claude', activity: 'working' });
  let list = [mgr('m1', 'Manager 2'), mgr('m2', 'Manager 3')];
  T.render(list);
  const row = rowMap().get('m1'), grip = row.querySelector('.mgr-grip'), dot = row.querySelector('.dot');
  list = clone(list);
  Object.assign(list[0], { name: 'renamed', manager_workspace_id: 'ws', manager_workspace_name: 'Acme' });
  T.repaint(list);
  check('a change keeps the row, its grip and its dot', !!grip && rowMap().get('m1') === row
    && row.querySelector('.mgr-grip') === grip && row.querySelector('.dot') === dot && row.dataset.extraManager === '1'
    && row.textContent.includes('renamed') && row.textContent.includes('Acme'));
  T.repaint([list[0]]);
  check('one Manager left: its row has no grip', !rowMap().get('m1').querySelector('.mgr-grip')
    && rowMap().get('m1').dataset.extraManager === undefined);
}

console.log('crow#1858 a forced rebuild:');
{
  let list = fleet();
  T.render(list);
  const before = rowMap(), b = brand();
  const r0 = renders();
  T.force();
  const after = rowMap();
  check('rebuilds every row', [...before].every(([id, n]) => after.get(id) !== n));
  check('keeps the one brand mark', brand() === b && sidebar.querySelectorAll('.brand-mark').length === 1);
  check('counts exactly one render', renders() - r0 === 1);
}

console.log('crow#1858 skeleton cold start, then load:');
{
  T.coldStart();
  const skeletons = sidebar.querySelectorAll('.skeleton-row').length;
  check('the cold start draws skeleton rows', skeletons > 0);
  const b = brand(), foot = sidebar.querySelector('.sidebar-status');
  T.repaint(fleet());
  check('loading replaces the skeleton with rows', rows().length === 5
    && !sidebar.querySelector('.skeleton-row'));
  // The top stack may rebuild here: SDK sessions arriving offer the Inbox pill.
  check('the brand mark is kept across the load', brand() === b);
  check('the one footer is kept, last', sidebar.querySelectorAll('.sidebar-status').length === 1
    && sidebar.lastElementChild === foot);
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
