const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource } = require('./load-client');
const { withNeedsAll } = require('./needs-fixture');

// crow#1714: the Inbox (inbox.js). Every open question and approval across
// this machine's SDK sessions on one board, oldest first, answered in place.
// Runs the real client against the real index.html body, with a stubbed rpc
// that serves `get-agent-snapshot` per session, and checks:
//   - which sessions it reads (SDK, waiting, agent not exited, not completed
//     or archived) and when (a changed row; Refresh), each with `limit: 1`;
//   - listing: oldest first across sessions, each card with its kind, its
//     session, its ticket, how long it has waited, the brief, the options;
//   - answering in place: Approve and the "…" menu through `approve`, a
//     question through `answer-question` (a pick, an answer of one's own,
//     every question of the request), a restarted runner's question through
//     `send` or Dismiss; in-flight and failed sends; an answered card leaving
//     the list, and staying gone until crowd drops the request;
//   - a half-typed answer surviving a poll;
//   - a session that can't be read, standing in with Open session;
//   - the count on the sidebar's Inbox pill and on the phone's ☰;
//   - the pill shown only where the SDK runtime is (its flag on, or a session
//     still on the SDK), and the board saying why it is empty when it isn't;
//   - an empty inbox;
//   - Dispatch cards (crow#1824): read only while `machines.dispatch` is on,
//     shown with the SDK off, every fact drawn as text and the prompt behind
//     its marker, Approve and Decline through their RPCs, a failed answer
//     keeping the card, and the cards gone when the flag goes off;
//   - second-PR offers (crow#1833): one card per `pr_offers` entry on a live
//     session's row, shown with no SDK session, the branch drawn as text,
//     Spawn a child through `spawn-child` (parent and PR) and Not separate
//     work through `pr-offer-dismiss`, a failed answer keeping the card under
//     its reason, an answered card staying gone until crowd drops the offer,
//     and spawn-child's `warning` (a worktree taken over, an agent not
//     started) shown in a dialog, saying whether the parent's agent was told;
//   - approved PRs set to Ask me (crow#1977): one card per `merge_ask`, shown
//     with no SDK session, Ship and Hold through `set-autonomy`, and the card
//     gone at once and for good after an answer;
//   - failing jobs (crow#1980): one card per `failing_jobs` entry, shown with
//     no SDK session, the error drawn as text, Open job and Open session, and
//     the card gone once crowd stops listing it;
//   - merge alerts (crow#1982): one card per repo, not per number, kept in
//     place while it stands, and gone once crowd stops listing it;
//   - AWS sign-ins (crow#2014): one card per `aws_waits` entry, naming who
//     waits with which steps, Sign in on this Mac only in a local browser, the
//     link and code only on the page that started the sign-in, Cancel, why the
//     last one failed, the account found, and no sign-in for a profile that
//     isn't added.
const epilogue = `
;globalThis.__t = {
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  get selectedBoard() { return selectedBoard; },
  selectBoard: (k) => selectBoard(k),
  renderBoard: () => renderBoard(),
  renderSidebar() { lastSidebarSig = null; renderSidebar(); },
  refreshSessions: () => refreshSessions(),
  loadUIConfig: () => loadUIConfig(),
  inboxOnSessions: () => inboxOnSessions(),
  inboxCount: () => inboxCount(),
  inboxEntries: () => inboxEntries(),
  tickInboxWaited: () => tickInboxWaited(),
  parseRoute: (h) => parseRoute(h),
  get inboxSettled() { return inboxSettled; },
  get agentDismissed() { return agentDismissed; },
  get agentQuestionDrafts() { return agentQuestionDrafts; },
  stub(opened) {
    refreshLive = async function () {};
    refreshArtifacts = async function () {};
    detectSessionSounds = function () {};
    persistSidebarCache = function () {};
    selectSession = function (id) { opened.push(id); };
  },
  setRpc(fn) { rpc = fn; },
  setAlert(fn) { alertModal = fn; },
  uiConfig,
  setOpenSettings(fn) { window.openSettings = fn; },
};
`;

const html = fs.readFileSync(WEB + 'index.html', 'utf8');
const BODY = html.slice(html.indexOf('<body'), html.lastIndexOf('</body>') + '</body>'.length)
  .replace(/<script[\s\S]*?<\/script>/g, '');

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
function eq(name, got, want) {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) console.log('    got ' + JSON.stringify(got) + ' want ' + JSON.stringify(want));
  check(name, ok);
}
const tick = () => new Promise((r) => setImmediate(r));
async function settle() { for (let i = 0; i < 15; i++) await tick(); }
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const ago = (min) => new Date(Date.now() - min * 60000).toISOString();

// ---------------------------------------------------------------------------
// Sessions and their open requests
// ---------------------------------------------------------------------------

const PRIMARY = { id: '00000000-0000-0000-0000-000000000000', name: 'Manager', status: 'active', kind: 'manager',
  agent_kind: 'claude-code', agent_runtime: 'terminal', is_primary_manager: true };

const BRIEF = 'I\'m adding the Inbox to the web UI (crow#1714). The sidebar needs a place for its count, and '
  + 'the 2x2 pill grid is full. Option one puts it beside Manager; option two adds a row. I recommend '
  + 'beside Manager: no new row, and the pills stay equal.\n\nWhere should the Inbox pill go?';

function sdk(id, name, extra) {
  return Object.assign({ id, name, status: 'active', kind: 'work', agent_kind: 'claude-code',
    agent_runtime: 'sdk', agent_state: 'waiting',
    agent_runner: { state: 'running', connected: true, runner_id: 'r-' + id, turn_state: 'running', pending_requests: [] },
  }, extra || {});
}

function question(id, minutes, extra) {
  return Object.assign({
    request_id: 'request:claude:toolu_q' + id, item_id: 'item:claude:toolu_q' + id, turn_id: 'turn:' + id,
    kind: 'user_input', status: 'pending', tool_name: 'AskUserQuestion', created_at: ago(minutes),
    response_capability: { type: 'live', supports_feedback: false },
    questions: [{ id: 'q1', header: 'Pill', question: BRIEF, multi_select: false, options: [
      { label: 'Beside Manager (Recommended)', description: 'Row 3 holds Inbox and Manager' },
      { label: 'A row of its own', description: 'A fourth row of nav pills' },
    ] }],
  }, extra || {});
}

function approval(id, minutes, extra) {
  return Object.assign({
    request_id: 'request:claude:toolu_a' + id, item_id: 'item:claude:toolu_a' + id, turn_id: 'turn:' + id,
    kind: 'command', status: 'pending', tool_name: 'Bash', created_at: ago(minutes),
    response_capability: { type: 'live', supports_feedback: true },
    offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'],
  }, extra || {});
}

function bashItem(req, command, description) {
  return { item: { item_id: req.item_id, turn_id: req.turn_id, kind: 'tool_call', status: 'waiting',
    tool_name: 'Bash', tool_kind: 'command', input: { command, description } }, ordinal: 7 };
}

function pending(req) {
  return { id: req.request_id, kind: req.kind, tool_name: req.tool_name, since: req.created_at,
    response_capability: req.response_capability.type };
}

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

function load() {
  const dom = new JSDOM(`<!doctype html><html>${BODY}</html>`,
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {},
      set binaryType(v) {} };
  };
  window.WebSocket.OPEN = 1;
  window.fetch = async () => { throw new Error('offline'); };
  window.setInterval = () => 0;
  window.clearInterval = () => {};
  window.setTimeout = () => 0;
  window.clearTimeout = () => {};
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.HTMLElement.prototype.scrollIntoView = function () {};

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.opened = [];
  T.stub(T.opened);
  T.window = window;
  T.doc = window.document;

  T.calls = [];
  // Each method's answer; a function may return a promise the test holds.
  T.server = {
    sessions: [],
    snapshots: {},
    approve: (p) => ({ session_id: p.session_id, request_id: p.request_id, decision: p.decision }),
    'answer-question': (p) => ({ delivered: 'runtime', request_id: p.request_id }),
    send: () => ({ sent: true }),
  };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') {
      return { sessions: withNeedsAll(T.server.sessions), flags: T.server.flags || {}, failing_jobs: T.server.failing_jobs,
        merge_alerts: T.server.merge_alerts, aws_waits: T.server.aws_waits, releases: T.server.releases };
    }
    // Open Scorecard goes there; what it draws is scorecard.test.js's.
    if (method === 'get-scorecard' || method === 'get-merge-numbers') throw new Error('not here');
    if (method === 'get-agent-snapshot') {
      const snap = T.server.snapshots[params.session_id];
      if (typeof snap === 'function') return snap(params);
      if (!snap) throw new Error('Session ' + params.session_id + ' has never run on the SDK runtime');
      return snap;
    }
    if (typeof T.server[method] === 'function') return T.server[method](params);
    return {};
  });
  T.called = (m) => T.calls.filter((c) => c.method === m);
  T.reads = () => T.called('get-agent-snapshot').map((c) => c.params.session_id);
  T.$ = (sel) => T.doc.querySelector(sel);
  T.$$ = (sel) => [...T.doc.querySelectorAll(sel)];
  T.click = (node) => node.dispatchEvent(new window.MouseEvent('click', { bubbles: true, cancelable: true }));
  T.cards = () => T.$$('#board .inbox-card');
  T.card = (requestId) => T.$('#board .inbox-card[data-request="' + requestId + '"]');
  T.button = (root, text) => [...root.querySelectorAll('button')].find((b) => b.textContent === text);
  T.pillBadge = () => {
    const pill = T.$$('#sidebar .nav-pill').find((p) => p.querySelector('.pill-label').textContent === 'Inbox');
    return pill ? pill.querySelector('.inbox-badge') : undefined;
  };
  T.backBadge = () => T.$('#back-to-sidebar .back-inbox-badge');
  // A `list-sessions` that lands: what refreshSessions does with it.
  T.land = async (rows) => {
    T.server.sessions = rows;
    await T.refreshSessions();
    await settle();
  };
  return T;
}

// Three waiting SDK sessions, and some that don't count.
function world() {
  const qA = question('A', 5);
  const aB = approval('B', 12);
  const qOld = question('A2', 30, { response_capability: { type: 'message' },
    questions: [{ id: 'q1', header: 'Web file', question: 'Delete the spike\'s web file too?', multi_select: false,
      options: [{ label: 'Delete it' }, { label: 'Keep both' }] }] });
  const multi = question('C', 2, { questions: [
    { id: 'q1', header: 'Scope', question: 'Which surfaces get the count?', multi_select: true,
      options: [{ label: 'Sidebar' }, { label: 'Phone' }, { label: 'Title bar' }] },
    { id: 'q2', header: 'Order', question: 'Oldest or newest first?', multi_select: false,
      options: [{ label: 'Oldest first' }, { label: 'Newest first' }] },
  ] });
  const rows = [
    PRIMARY,
    sdk('A', 'crow-1714-question-inbox', { ticket_title: 'Question inbox', ticket_badge: 'Issue #1714',
      pending_request: pending(qOld),
      agent_runner: { state: 'running', connected: true, runner_id: 'r-A', turn_state: 'running', pending_requests: [qA.request_id] } }),
    sdk('B', 'ios-keyboard-cursor', { pending_request: pending(aB) }),
    sdk('C', 'docs-sweep', { pending_request: pending(multi) }),
    // Not read: an exited agent's request is stale; a completed session waits
    // on no one; a terminal session's question isn't structured; no request.
    sdk('X', 'exited-one', { agent_state: 'exited', pending_request: pending(question('X', 40)) }),
    sdk('D', 'done-one', { status: 'completed', pending_request: pending(question('D', 50)) }),
    { id: 'T', name: 'terminal-one', status: 'active', kind: 'work', agent_runtime: 'terminal', attention: 'question' },
    sdk('N', 'idle-one', { pending_request: null }),
  ];
  const snapshots = {
    A: { session_id: 'A', open_requests: [qOld, qA], items: [], request_items: [] },
    B: { session_id: 'B', open_requests: [aB], items: [bashItem(aB, 'git push origin main', 'Push the release branch')],
      request_items: [] },
    C: { session_id: 'C', open_requests: [multi], items: [], request_items: [] },
  };
  return { qA, aB, qOld, multi, rows, snapshots };
}

async function run() {
  // -------------------------------------------------------------------------
  console.log('Reading: only waiting SDK sessions, one snapshot each');
  {
    const T = load();
    const w = world();
    T.server.snapshots = w.snapshots;
    T.sessionsLoaded = true;
    await T.land(w.rows);
    eq('reads A, B and C, and nothing else', T.reads().sort(), ['A', 'B', 'C']);
    check('each read asks for one item: the requests ride the snapshot',
      T.called('get-agent-snapshot').every((c) => c.params.limit === 1));
    eq('five sessions wait: the exited agent and the terminal question count, the completed one doesn\'t, and two '
      + 'requests of one session count once', T.inboxCount(), 5);

    await T.land(w.rows.map((r) => Object.assign({}, r)));
    eq('an unchanged poll reads nothing again', T.reads().length, 3);
    const rows = w.rows.map((r) => (r.id === 'B'
      ? Object.assign({}, r, { agent_runner: Object.assign({}, r.agent_runner, { pending_requests: [w.aB.request_id, 'x'] }) })
      : r));
    await T.land(rows);
    eq('a row whose requests changed is read again', T.reads().slice(3), ['B']);

    T.selectBoard('inbox');
    await settle();
    eq('opening the Inbox reads every waiting session', T.reads().slice(4).sort(), ['A', 'B', 'C']);
    eq('the route is #/inbox', T.window.location.hash, '#/inbox');
    eq('#/inbox parses as the board', T.parseRoute('#/inbox'), { view: 'board', board: 'inbox' });
    T.click(T.button(T.$('#board .board-head'), 'Refresh'));
    await settle();
    eq('Refresh reads them all again', T.reads().slice(7).sort(), ['A', 'B', 'C']);
  }

  // -------------------------------------------------------------------------
  console.log('\nListing: oldest first, each with its session, what it asks, its options and its wait');
  {
    const T = load();
    const w = world();
    T.server.snapshots = w.snapshots;
    T.sessionsLoaded = true;
    await T.land(w.rows);
    T.selectBoard('inbox');
    await settle();
    // What can't be answered here has a card that says so, and opens the session.
    const plain = T.$$('#board .inbox-card-needs');
    eq('a card each for the terminal question and the exited agent', plain.map((c) => c.querySelector('.inbox-session').textContent),
      ['terminal-one', 'exited-one']);
    eq('…named for what it is', plain.map((c) => c.querySelector('.inbox-kind').textContent), ['Question', 'Agent exited']);
    eq('…saying what crowd says', plain[0].querySelector('.inbox-need-text').textContent, 'The agent asked a question.');
    eq('…with Open session and Dismiss', plain.map((c) => [...c.querySelectorAll('.agent-request-actions button')]
      .map((b) => b.textContent)), [['Open session', 'Dismiss'], ['Open session', 'Dismiss']]);
    const cards = T.cards().filter((c) => c.dataset.request);
    eq('one card per open request, oldest first across sessions',
      cards.map((c) => c.dataset.request), [w.qOld.request_id, w.aB.request_id, w.qA.request_id, w.multi.request_id]);
    eq('each names its session', cards.map((c) => c.querySelector('.inbox-session').textContent),
      ['crow-1714-question-inbox', 'ios-keyboard-cursor', 'crow-1714-question-inbox', 'docs-sweep']);
    eq('kinds', cards.map((c) => c.querySelector('.inbox-kind').textContent),
      ['Question', 'Command approval', 'Question', 'Question']);
    eq('how long each has waited', cards.map((c) => c.querySelector('.inbox-waited').textContent),
      ['waiting 30m', 'waiting 12m', 'waiting 5m', 'waiting 2m']);
    check('the wait has the time it was asked', /^Asked /.test(cards[1].querySelector('.inbox-waited').title));
    eq('the board head counts them', T.$('#board .inbox-total').textContent, '5 waiting');

    const qa = T.card(w.qA.request_id);
    eq('the session\'s ticket', qa.querySelector('.inbox-ticket').textContent, 'Issue #1714Question inbox');
    eq('the question text is the agent\'s brief, kept as written', qa.querySelector('.inbox-question-text').textContent, BRIEF);
    eq('its header', qa.querySelector('.agent-question-header').textContent, 'Pill');
    eq('its options, with their descriptions',
      [...qa.querySelectorAll('.agent-question-option')].map((b) => [
        b.querySelector('.agent-question-option-label').textContent,
        b.querySelector('.agent-question-option-desc').textContent]),
      [['Beside Manager (Recommended)', 'Row 3 holds Inbox and Manager'], ['A row of its own', 'A fourth row of nav pills']]);
    eq('single-select options are radios', qa.querySelector('.agent-question-options').getAttribute('role'), 'radiogroup');
    check('a field for an answer of one\'s own', !!qa.querySelector('input.inbox-other'));
    check('Submit answer and Open session', !!T.button(qa, 'Submit answer') && !!T.button(qa, 'Open session'));

    const ab = T.card(w.aB.request_id);
    eq('an approval shows what it runs, in full, with its description',
      [ab.querySelector('.agent-request-code').textContent, ab.querySelector('.agent-request-desc').textContent],
      ['git push origin main', 'Push the release branch']);
    eq('Decline and Approve, a "…" menu, and Open session',
      [...ab.querySelectorAll('.agent-request-actions > button, .agent-request-more > button')].map((b) => b.textContent),
      ['Open session', '…', 'Decline', 'Approve']);

    const mc = T.card(w.multi.request_id);
    eq('every question of a request shows at once', [...mc.querySelectorAll('.agent-question-progress')].map((n) => n.textContent),
      ['1/2', '2/2']);
    eq('a multi-select is a group of checkboxes', mc.querySelector('.agent-question-options').getAttribute('role'), 'group');
    check('…and Submit answers', !!T.button(mc, 'Submit answers'));

    const old = T.card(w.qOld.request_id);
    check('a question whose runner restarted says its answer goes as a message',
      /goes to it as a message/.test(old.querySelector('.inbox-note').textContent));
    check('…and can be dismissed', !!T.button(old, 'Dismiss'));

    T.click(qa.querySelector('.inbox-session'));
    eq('the session name opens the session', T.opened, ['A']);
    T.click(T.button(ab, 'Open session'));
    eq('so does Open session', T.opened, ['A', 'B']);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe count: the sidebar pill and the phone\'s ☰');
  {
    const T = load();
    const w = world();
    T.server.snapshots = w.snapshots;
    T.sessionsLoaded = true;
    await T.land(w.rows);
    T.renderSidebar();
    const rows = T.$$('#sidebar .nav-pills-row').map((r) => [...r.querySelectorAll('.pill-label')].map((n) => n.textContent));
    eq('rows: Scorecard · Reviews, Scratch · Inbox, Manager', rows,
      [['Scorecard', 'Reviews'], ['Scratch', 'Inbox'], ['Manager']]);
    eq('the Inbox pill counts every session that needs you', T.pillBadge() && T.pillBadge().textContent, '5');
    eq('…and so does the Needs you heading',
      T.$('#sidebar .divider-needs .shelf-count') && T.$('#sidebar .divider-needs .shelf-count').textContent, '5');
    check('…and says what it counts', /5 things wait on you/.test(T.pillBadge().title));
    eq('the ☰ carries the count too', T.backBadge() && T.backBadge().textContent, '5');
    check('…and says it', /5 things wait on you/.test(T.$('#back-to-sidebar').getAttribute('aria-label')));
    check('the ☰ still reads as its glyph', T.$('#back-to-sidebar').textContent.startsWith('☰'));
    T.click(T.$$('#sidebar .nav-pill').find((p) => p.querySelector('.pill-label').textContent === 'Inbox'));
    await settle();
    eq('the pill opens the Inbox', T.selectedBoard, 'inbox');
    check('…marked active', T.$$('#sidebar .nav-pill.active').some((p) => p.textContent.startsWith('Inbox')));

    // Without a primary Manager, the Inbox closes row 2 and there is no row 3.
    await T.land(w.rows.filter((r) => r !== PRIMARY));
    T.renderSidebar();
    const rows2 = T.$$('#sidebar .nav-pills-row').map((r) => [...r.querySelectorAll('.pill-label')].map((n) => n.textContent));
    eq('no primary Manager: two rows, Inbox beside Scratch', rows2,
      [['Scorecard', 'Reviews'], ['Scratch', 'Inbox']]);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe pill always shows: terminal sessions wait on you too (crow#1987)');
  {
    const T = load();
    const config = (enabled) => () => ({ config: JSON.stringify({ sdkRuntime: { enabled } }) });
    const labels = () => T.$$('#sidebar .nav-pills-row')
      .map((r) => [...r.querySelectorAll('.pill-label')].map((n) => n.textContent));
    const terminal = { id: 'T', name: 'terminal-one', status: 'active', kind: 'work', agent_runtime: 'terminal',
      attention: 'question' };
    T.server['get-config'] = config(false);
    await T.loadUIConfig();
    T.sessionsLoaded = true;
    await T.land([PRIMARY, terminal]);
    eq('the SDK runtime off and every session in a terminal: the pill shows', labels(),
      [['Scorecard', 'Reviews'], ['Scratch', 'Inbox'], ['Manager']]);
    eq('…counting the terminal session that asks', T.pillBadge().textContent, '1');
    eq('…and so does the ☰', T.backBadge().textContent, '1');

    T.selectBoard('inbox');
    await settle();
    T.click(T.button(T.$('#board .inbox-card-needs'), 'Open session'));
    eq('its card opens it', T.opened, ['T']);
    const card = T.$('#board .inbox-card-needs');
    await T.land([PRIMARY, Object.assign({}, terminal)]);
    check('an unchanged poll keeps the card', T.$('#board .inbox-card-needs') === card);
    await T.land([PRIMARY, Object.assign({}, terminal, { name: 'renamed' })]);
    eq('a rename shows on it', T.$('#board .inbox-card-needs .inbox-session').textContent, 'renamed');

    // Snoozed, it is in Later: neither counted nor listed.
    await T.land([PRIMARY, Object.assign({}, terminal, { snoozed_until: '9999-12-31T00:00:00Z' })]);
    eq('snoozed, it isn\'t counted', T.inboxCount(), 0);
    eq('…or listed', T.cards().length, 0);

    await T.land([PRIMARY, Object.assign({}, terminal, { attention: null })]);
    const note = () => T.$('#board .inbox-empty').textContent;
    check('with nothing waiting, the board says so', /Nothing waits on you/.test(note()));
    check('…and doesn\'t ask for the SDK', !/Agent SDK/.test(note()));
    eq('…and the pill stays', labels()[1], ['Scratch', 'Inbox']);

    // One session, several things, each said on its one card.
    await T.land([PRIMARY, Object.assign({}, terminal, { attention: null, needs_you: [
      { kind: 'merge_blocked', message: 'PR #9: a required check failed <b>twice</b>.', since: ago(20) },
      { kind: 'rebase_stuck', message: 'The rebase stopped on a conflict.', since: ago(5) },
    ] })]);
    eq('a session with two things is one card', T.cards().length, 1);
    check('…saying both, as text', /failed <b>twice<\/b>/.test(T.cards()[0].textContent)
      && /stopped on a conflict/.test(T.cards()[0].textContent) && !T.cards()[0].querySelector('.inbox-need-text b'));
    eq('…waiting since the first', T.cards()[0].querySelector('.inbox-waited').textContent, 'waiting 20m');
  }

  // -------------------------------------------------------------------------
  console.log('\nAnswering an approval in place');
  {
    const T = load();
    const w = world();
    T.server.snapshots = w.snapshots;
    T.sessionsLoaded = true;
    await T.land(w.rows);
    T.selectBoard('inbox');
    await settle();
    let release;
    T.server.approve = (p) => new Promise((resolve) => { release = () => resolve({ request_id: p.request_id }); });
    T.click(T.button(T.card(w.aB.request_id), 'Approve'));
    await settle();
    const sent = T.called('approve');
    eq('one approve', sent.length, 1);
    eq('…for its session and request', [sent[0].params.session_id, sent[0].params.request_id, sent[0].params.decision],
      ['B', w.aB.request_id, 'accept']);
    check('…with a fresh command id', UUID.test(sent[0].params.command_id));
    const busy = T.card(w.aB.request_id);
    check('while it is in flight the buttons are off',
      [...busy.querySelectorAll('button[data-decision]')].every((b) => b.disabled));
    check('…and the card says Sending…', /Sending/.test(busy.textContent));
    T.click(T.button(busy, 'Decline'));
    await settle();
    eq('a second click is ignored', T.called('approve').length, 1);
    release();
    await settle();
    check('answered, it leaves the list', !T.card(w.aB.request_id));
    eq('the count drops', [T.inboxCount(), T.pillBadge().textContent, T.backBadge().textContent], [4, '4', '4']);

    // crowd still lists it until its status catches up: it stays gone.
    await T.land(w.rows.map((r) => (r.id === 'B'
      ? Object.assign({}, r, { agent_runner: Object.assign({}, r.agent_runner, { turn_state: 'idle' }) }) : r)));
    check('a read that still holds it open keeps it hidden', !T.card(w.aB.request_id) && T.inboxSettled.has(w.aB.request_id));
    await T.land(w.rows.map((r) => (r.id === 'B' ? Object.assign({}, r, { pending_request: null }) : r)));
    check('once crowd drops it, the session leaves and the answer is forgotten',
      !T.inboxSettled.has(w.aB.request_id) && T.inboxCount() === 4);

    // The "…" menu: Always allow this session.
    const aE = approval('E', 1);
    T.server.snapshots.E = { session_id: 'E', open_requests: [aE], items: [bashItem(aE, 'npm test', 'Run the tests')] };
    T.server.approve = (p) => ({ request_id: p.request_id });
    await T.land(w.rows.concat([sdk('E', 'tests-one', { pending_request: pending(aE) })]));
    const card = T.card(aE.request_id);
    const toggle = card.querySelector('.agent-request-more-btn');
    T.click(toggle);
    const menu = card.querySelector('.agent-request-menu');
    check('the "…" menu opens', !menu.hidden && toggle.getAttribute('aria-expanded') === 'true');
    T.doc.body.dispatchEvent(new T.window.MouseEvent('pointerdown', { bubbles: true }));
    check('a tap elsewhere closes it', menu.hidden);
    T.click(toggle);
    T.click(T.button(menu, 'Always allow this session'));
    await settle();
    eq('Always allow this session sends accept_for_session', T.called('approve').slice(-1)[0].params.decision,
      'accept_for_session');
    check('…and the card leaves', !T.card(aE.request_id));

    // A send that fails keeps the card, with the reason, ready to try again.
    const aF = approval('F', 1);
    T.server.snapshots.F = { session_id: 'F', open_requests: [aF], items: [] };
    T.server.approve = () => { throw new Error('No pending request with that id'); };
    await T.land(w.rows.concat([sdk('F', 'fail-one', { pending_request: pending(aF) })]));
    T.click(T.button(T.card(aF.request_id), 'Decline'));
    await settle();
    const kept = T.card(aF.request_id);
    check('a failed send keeps the card', !!kept);
    eq('…with the reason', kept.querySelector('.agent-request-error').textContent,
      'Couldn’t send: No pending request with that id');
    check('…and the buttons back on', !T.button(kept, 'Decline').disabled);
  }

  // -------------------------------------------------------------------------
  console.log('\nA Codex session: an MCP server\'s form, and a change whose files didn\'t all fit (crow#1873)');
  {
    const T = load();
    const w = world();
    T.server.snapshots = w.snapshots;
    T.sessionsLoaded = true;
    // A form that needs an answer: no one-click accept, as the Codex runner sends it.
    const form = approval('G', 3, { request_id: 'request:codex:th:call_m#elicitation-1', item_id: 'item:codex:th:call_m',
      kind: 'mcp_elicitation', tool_name: 'mcp__linear__pick_team', offered_decisions: ['decline', 'cancel'],
      response_capability: { type: 'live', supports_feedback: false }, reason: 'Pick a team.',
      questions: [{ id: 'team', question: 'Team', multi_select: false, options: [{ label: 'Platform' }, { label: 'Web' }] },
        { id: 'count', question: 'How many', multi_select: false, options: [] }] });
    T.server.snapshots.G = { session_id: 'G', open_requests: [form], items: [], request_items: [],
      status: { harness: 'codex' } };
    // A change to three files whose frame carried only its first.
    const patch = approval('H', 4, { request_id: 'request:codex:th:patch', item_id: 'item:codex:th:patch',
      kind: 'file_change', tool_name: 'apply_patch', response_capability: { type: 'live', supports_feedback: false } });
    const first = { item: { item_id: patch.item_id, turn_id: patch.turn_id, kind: 'tool_call', status: 'waiting',
      tool_name: 'apply_patch', tool_kind: 'file_change', input: { file_path: '/w/NOTES.old', kind: 'delete' } }, ordinal: 3 };
    T.server.snapshots.H = { session_id: 'H', open_requests: [patch], items: [], request_items: [first],
      request_items_left_out: [patch.item_id + '#1', patch.item_id + '#2'], status: { harness: 'codex' } };
    // A change of 300 files, more than crowd reads for a request: it counts them.
    const big = approval('I', 5, { request_id: 'request:codex:th:big', item_id: 'item:codex:th:big',
      kind: 'file_change', tool_name: 'apply_patch', response_capability: { type: 'live', supports_feedback: false } });
    const bigFirst = { item: Object.assign({}, first.item, { item_id: big.item_id, turn_id: big.turn_id }), ordinal: 5 };
    T.server.snapshots.I = { session_id: 'I', open_requests: [big], items: [], request_items: [bigFirst],
      request_items_left_out: [], request_file_counts: { [big.item_id]: 300 }, status: { harness: 'codex' } };
    await T.land(w.rows.concat([
      sdk('G', 'codex-form', { agent_kind: 'codex', pending_request: pending(form) }),
      sdk('H', 'codex-patch', { agent_kind: 'codex', pending_request: pending(patch) }),
      sdk('I', 'codex-big', { agent_kind: 'codex', pending_request: pending(big) }),
    ]));
    T.selectBoard('inbox');
    await settle();

    const files = T.card(patch.request_id);
    eq('the change counts every file', [...files.querySelectorAll('.agent-request-body > .agent-request-field')]
      .map((f) => f.textContent), ['Files3, one approval for all of them']);
    eq('…and says how many it couldn\'t load', files.querySelector('.agent-request-missing').textContent,
      '2 more files of this change aren’t shown.');
    const many = T.card(big.request_id);
    eq('a change too large for crowd to read counts the files crowd counted',
      [many.querySelector('.agent-request-body > .agent-request-field').textContent, many.querySelector('.agent-request-missing').textContent],
      ['Files300, one approval for all of them', '299 more files of this change aren’t shown.']);

    let card = T.card(form.request_id);
    check('the form offers Approve though it has no one-click accept', !!T.button(card, 'Approve'));
    const web = [...card.querySelectorAll('input[type="radio"]')].find((i) => i.value === 'Web');
    web.checked = true;
    web.dispatchEvent(new T.window.Event('change', { bubbles: true }));
    const count = card.querySelector('input[type="text"]');
    count.value = '2';
    count.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    T.click(T.button(card, 'Approve'));
    await settle();
    const sent = T.called('approve').slice(-1)[0].params;
    eq('Approve sends the form\'s answers', [sent.session_id, sent.request_id, sent.decision, sent.answers],
      ['G', form.request_id, 'accept', { team: ['Web'], count: ['2'] }]);
    check('…and the card leaves', !T.card(form.request_id));
  }

  // -------------------------------------------------------------------------
  console.log('\nAnswering a question in place');
  {
    const T = load();
    const w = world();
    T.server.snapshots = w.snapshots;
    T.sessionsLoaded = true;
    await T.land(w.rows);
    T.selectBoard('inbox');
    await settle();

    let card = T.card(w.qA.request_id);
    T.click(T.button(card, 'Submit answer'));
    await settle();
    card = T.card(w.qA.request_id);
    eq('Submit with nothing picked asks for an answer', card.querySelector('.agent-request-error').textContent,
      'Pick an option or type an answer.');
    eq('…and sends nothing', T.called('answer-question').length, 0);

    T.click(card.querySelectorAll('.agent-question-option')[1]);
    card = T.card(w.qA.request_id);
    const opts = [...card.querySelectorAll('.agent-question-option')];
    eq('a pick is marked', opts.map((b) => b.getAttribute('aria-checked')), ['false', 'true']);
    check('…and the error clears', card.querySelector('.agent-request-error').hidden);
    T.click(opts[0]);
    card = T.card(w.qA.request_id);
    eq('a single-select pick replaces the last',
      [...card.querySelectorAll('.agent-question-option')].map((b) => b.classList.contains('selected')), [true, false]);
    check('the draft is the session view\'s: it carries over', !!T.agentQuestionDrafts.get(w.qA.request_id));
    T.click(T.button(card, 'Submit answer'));
    await settle();
    const ans = T.called('answer-question');
    eq('answer-question once', ans.length, 1);
    eq('…with the picked option', [ans[0].params.session_id, ans[0].params.request_id, ans[0].params.answers],
      ['A', w.qA.request_id, [{ selected: [0] }]]);
    check('…and a fresh command id', UUID.test(ans[0].params.command_id));
    check('answered, it leaves the list', !T.card(w.qA.request_id));
    check('…and its draft is gone', !T.agentQuestionDrafts.has(w.qA.request_id));

    // Every question of the request, a multi-select and one of one's own.
    card = T.card(w.multi.request_id);
    T.click(card.querySelectorAll('.inbox-question')[0].querySelectorAll('.agent-question-option')[0]);
    card = T.card(w.multi.request_id);
    T.click(card.querySelectorAll('.inbox-question')[0].querySelectorAll('.agent-question-option')[1]);
    card = T.card(w.multi.request_id);
    eq('a multi-select takes several picks',
      [...card.querySelectorAll('.inbox-question')[0].querySelectorAll('.agent-question-option')].map((b) => b.getAttribute('aria-checked')),
      ['true', 'true', 'false']);
    T.click(T.button(card, 'Submit answers'));
    await settle();
    card = T.card(w.multi.request_id);
    eq('a question left unanswered is named', card.querySelector('.agent-request-error').textContent,
      'Answer question 2 first.');
    const other = card.querySelectorAll('.inbox-question')[1].querySelector('input.inbox-other');
    other.value = 'Oldest first, then by session';
    other.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    // A poll while typing: the card and its field stay.
    await T.land(T.server.sessions.map((r) => Object.assign({}, r)));
    T.renderBoard();
    check('a poll keeps the field being typed in', T.card(w.multi.request_id).contains(other)
      && other.value === 'Oldest first, then by session');
    other.dispatchEvent(new T.window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
    await settle();
    const ans2 = T.called('answer-question').slice(-1)[0];
    eq('Enter in the field submits every answer, the typed one as other', ans2.params.answers,
      [{ selected: [0, 1] }, { selected: [], other: 'Oldest first, then by session' }]);
    check('…and the card leaves', !T.card(w.multi.request_id));

    // A question whose runner restarted: sent as a message.
    card = T.card(w.qOld.request_id);
    T.click(card.querySelectorAll('.agent-question-option')[1]);
    T.click(T.button(T.card(w.qOld.request_id), 'Submit answer'));
    await settle();
    const msg = T.called('send').slice(-1)[0];
    eq('a restarted runner\'s question goes as a message', [msg.params.session_id, msg.params.text, msg.params.raw],
      ['A', 'Web file: Keep both', true]);
    eq('no answer-question for it', T.called('answer-question').length, 2);
    eq('it is put away for the session view too', T.agentDismissed.get('A').get(w.qOld.request_id), 'sent');
    check('…and leaves the list', !T.card(w.qOld.request_id));
    eq('one request is left', T.cards().filter((c) => c.dataset.request).length, 1); // B's approval
  }

  // -------------------------------------------------------------------------
  console.log('\nDismissing, a failed answer, a session that can\'t be read');
  {
    const T = load();
    const w = world();
    T.server.snapshots = Object.assign({}, w.snapshots, { C: () => { throw new Error('store closed'); } });
    T.sessionsLoaded = true;
    await T.land(w.rows);
    T.selectBoard('inbox');
    await settle();
    T.click(T.button(T.card(w.qOld.request_id), 'Dismiss'));
    check('Dismiss puts a restarted runner\'s question away', !T.card(w.qOld.request_id)
      && T.agentDismissed.get('A').get(w.qOld.request_id) === 'dismissed');
    eq('…sending nothing', T.called('send').length, 0);

    const stand = T.$('#board .inbox-card[data-session-id="C"]');
    check('a session whose read failed still shows', !!stand && !stand.dataset.request);
    check('…saying what its row knows and why it couldn\'t load',
      /The agent asked a question\. Couldn’t load it: store closed/.test(stand.textContent));
    check('…with Open session', !!T.button(stand, 'Open session'));
    eq('it counts once', T.inboxCount(), 5);

    T.server['answer-question'] = () => { throw new Error('runner gone'); };
    let card = T.card(w.qA.request_id);
    T.click(card.querySelectorAll('.agent-question-option')[0]);
    T.click(T.button(T.card(w.qA.request_id), 'Submit answer'));
    await settle();
    card = T.card(w.qA.request_id);
    check('a failed answer keeps the card', !!card);
    eq('…with the reason', card.querySelector('.agent-request-error').textContent, 'Couldn’t send: runner gone');
    eq('…and the pick', card.querySelector('.agent-question-option.selected .agent-question-option-label').textContent,
      'Beside Manager (Recommended)');
  }

  // -------------------------------------------------------------------------
  console.log('\nTyping: a poll and a failed send keep the field and its focus');
  {
    const T = load();
    const w = world();
    T.server.snapshots = w.snapshots;
    T.sessionsLoaded = true;
    await T.land(w.rows);
    T.selectBoard('inbox');
    await settle();
    // A question that arrives while the board is open, drawn once, and typed
    // in at once: the next render must keep it.
    const qN = question('New', 0);
    T.server.snapshots.New = { session_id: 'New', open_requests: [qN], items: [] };
    await T.land(w.rows.concat([sdk('New', 'new-one', { pending_request: pending(qN) })]));
    const card = T.card(qN.request_id);
    const field = card.querySelector('input.inbox-other');
    field.focus();
    field.value = 'Beside Manager, but after it';
    field.dispatchEvent(new T.window.Event('input', { bubbles: true }));
    await T.land(T.server.sessions.map((r) => Object.assign({}, r)));
    T.renderBoard();
    check('a poll keeps a fresh card, its field and its focus',
      T.card(qN.request_id) === card && T.doc.activeElement === field && field.value === 'Beside Manager, but after it');
    check('the typed answer unmarks nothing picked yet',
      [...card.querySelectorAll('.agent-question-option')].every((b) => !b.classList.contains('selected')));

    let fail;
    T.server['answer-question'] = () => new Promise((_, reject) => { fail = () => reject(new Error('runner gone')); });
    field.setSelectionRange(6, 6);
    field.dispatchEvent(new T.window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
    await settle();
    const busy = T.card(qN.request_id);
    check('while it sends, the field is off', busy.querySelector('input.inbox-other').disabled);
    fail();
    await settle();
    const back = T.card(qN.request_id);
    const again = back.querySelector('input.inbox-other');
    check('after a failed send the field is on again, with what was typed',
      !again.disabled && again.value === 'Beside Manager, but after it');
    check('…and has its focus back, caret where it was',
      T.doc.activeElement === again && again.selectionStart === 6);
    eq('…under the reason', back.querySelector('.agent-request-error').textContent, 'Couldn’t send: runner gone');
  }

  // -------------------------------------------------------------------------
  console.log('\nA plan: its markdown, once markdown-it loads');
  {
    const T = load();
    const plan = approval('P', 3, { kind: 'permission', tool_name: 'ExitPlanMode', offered_decisions: undefined });
    T.server.snapshots.P = { session_id: 'P', open_requests: [plan], items: [{ item: { item_id: plan.item_id,
      turn_id: plan.turn_id, kind: 'tool_call', status: 'waiting', tool_name: 'ExitPlanMode',
      input: { plan: '## Plan\n\nAdd **The Inbox** section' } } }] };
    T.sessionsLoaded = true;
    await T.land([PRIMARY, sdk('P', 'docs-sweep', { pending_request: pending(plan) })]);
    T.selectBoard('inbox');
    await settle();
    const card = T.card(plan.request_id);
    eq('a plan approval', card.querySelector('.inbox-kind').textContent, 'Plan approval');
    eq('…with Keep planning and Approve',
      [...card.querySelectorAll('.agent-request-actions > button')].map((b) => b.textContent),
      ['Open session', 'Keep planning', 'Approve']);
    const body = card.querySelector('.agent-request-plan');
    check('before markdown-it loads, the plan is plain text', !!body.querySelector('.agent-md-plain'));
    const tag = [...T.doc.head.querySelectorAll('script')].find((s) => /markdown-it/.test(s.src));
    check('drawing it asked for markdown-it', !!tag);
    T.window.markdownit = () => ({
      render: (src) => '<h2>' + src.split('\n')[0].replace(/^#+\s*/, '') + '</h2>',
      renderer: { rules: {} }, utils: { escapeHtml: (x) => x },
    });
    tag.onload();
    eq('once it loads, the plan on the board draws as markdown', body.querySelector('h2') && body.querySelector('h2').textContent,
      'Plan');
    check('…in the same card', T.card(plan.request_id) === card);
    T.click(T.button(card, 'Keep planning'));
    await settle();
    eq('Keep planning declines it', T.called('approve').map((c) => c.params.decision), ['decline']);
  }

  // -------------------------------------------------------------------------
  console.log('\nAn empty inbox');
  {
    const T = load();
    T.sessionsLoaded = true;
    await T.land([PRIMARY, sdk('N', 'idle-one', { pending_request: null }),
      sdk('X', 'exited-one', { status: 'completed', agent_state: 'exited', pending_request: pending(question('X', 40)) })]);
    T.selectBoard('inbox');
    await settle();
    eq('nothing is read', T.reads(), []);
    eq('no cards', T.cards().length, 0);
    check('the board says nothing waits', /Nothing waits on you/.test(T.$('#board .inbox-empty').textContent));
    check('the head has no count', !T.$('#board .inbox-total'));
    T.renderSidebar();
    check('the pill has no badge', T.pillBadge() === null);
    check('…and says why', /nothing waits on you/.test(T.$$('#sidebar .nav-pill').find((p) => p.textContent === 'Inbox').title));
    check('the ☰ has none', !T.backBadge());
    eq('…and its plain label', T.$('#back-to-sidebar').getAttribute('aria-label'), 'Show sessions');

    // A question arrives, then is answered elsewhere.
    const q = question('Z', 0);
    T.server.snapshots.Z = { session_id: 'Z', open_requests: [q], items: [] };
    await T.land([PRIMARY, sdk('Z', 'new-one', { pending_request: pending(q) })]);
    eq('a new question shows', T.cards().map((c) => c.dataset.request), [q.request_id]);
    eq('…just now', T.card(q.request_id).querySelector('.inbox-waited').textContent, 'just now');
    check('…and the empty note goes', !T.$('#board .inbox-empty'));
    eq('the ☰ counts it', T.backBadge().textContent, '1');
    check('…in the singular', /1 thing waits on you/.test(T.$('#back-to-sidebar').getAttribute('aria-label')));
    T.card(q.request_id).querySelector('.inbox-waited').dataset.since = ago(3);
    T.tickInboxWaited();
    eq('the wait moves on without a redraw', T.card(q.request_id).querySelector('.inbox-waited').textContent, 'waiting 3m');
    await T.land([PRIMARY, sdk('Z', 'new-one', { pending_request: null })]);
    eq('answered elsewhere, it leaves', T.cards().length, 0);
    check('the empty note is back', !!T.$('#board .inbox-empty'));
    check('the ☰ badge goes', !T.backBadge());
  }

  // -------------------------------------------------------------------------
  console.log('\nDispatch: runs queued for this machine that wait for the operator');
  {
    const T = load();
    const RUN = '0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10';
    const RUN2 = '7d1e2f30-4b5c-4d6e-8f90-a1b2c3d4e5f6';
    const marker = '[via Corveil dispatch: ' + RUN + '] ';
    const runs = [
      { run_id: RUN, requested_by: 'user_123', source: 'decision', base_url: 'https://corveil.example',
        workspace: 'Acme', mode: 'manager', url: null, repo: null, agent: 'claude-code', autonomy: null,
        prompt: marker + 'Look into <img src=x onerror="window.__pwned=1"> the flaky test', created_at: ago(4) },
      { run_id: RUN2, requested_by: 'user_123', source: 'decision', base_url: 'https://corveil.example',
        workspace: 'Acme', mode: 'work', url: 'https://github.com/acme/widgets/issues/7', repo: null, agent: null,
        autonomy: 'stop', prompt: null, created_at: ago(2) },
    ];
    T.server['machine-dispatch-get'] = () => ({ pending_approvals: runs.slice() });
    T.sessionsLoaded = true;

    await T.land([PRIMARY]);
    eq('with the flag off, nothing is read', T.called('machine-dispatch-get').length, 0);
    eq('…and nothing waits', T.inboxCount(), 0);
    T.renderSidebar();
    check('…and the pill has no badge', T.pillBadge() === null);

    T.server.flags = { 'machines.dispatch': true };
    await T.land([PRIMARY]);
    eq('with the flag on, each poll reads the waiting runs', T.called('machine-dispatch-get').length, 1);
    eq('both runs wait', T.inboxCount(), 2);
    T.renderSidebar();
    check('the Inbox pill shows with the SDK off', !!T.pillBadge());
    eq('…counting them', T.pillBadge().textContent, '2');

    T.selectBoard('inbox');
    await settle();
    const cards = T.$$('#board .inbox-card-dispatch');
    eq('two Dispatch cards, oldest first', cards.map((c) => c.dataset.dispatch), [RUN, RUN2]);
    const card = cards[0];
    eq('the card says Dispatch', card.querySelector('.inbox-kind').textContent, 'Dispatch');
    eq('…and the mode', card.querySelector('.inbox-dispatch-mode').textContent, 'Start a Manager');
    eq('…who asked', card.querySelector('.inbox-dispatch-requester').textContent, 'user_123');
    eq('…from where', card.querySelector('.inbox-dispatch-source').textContent, 'decision via https://corveil.example');
    eq('…the workspace', card.querySelector('.inbox-dispatch-workspace').textContent, 'Acme');
    eq('…the agent', card.querySelector('.inbox-dispatch-agent').textContent, 'claude-code');
    const prompt = card.querySelector('.inbox-dispatch-prompt');
    check('the prompt shows behind its marker', prompt.textContent.startsWith(marker));
    check('…as text: no markup from it is drawn', !prompt.querySelector('img') && !T.window.__pwned);
    eq('the work run shows its URL', cards[1].querySelector('.inbox-dispatch-target').textContent,
      'https://github.com/acme/widgets/issues/7');
    check('…and its merge setting', /Hold/.test(cards[1].querySelector('.inbox-dispatch-facts').textContent));
    eq('each has Decline and Approve',
      [...card.querySelectorAll('.agent-request-actions > button')].map((b) => b.textContent), ['Decline', 'Approve']);

    // Approve: claim and start through the RPC, and the card leaves.
    let release;
    T.server['machine-dispatch-approve'] = (p) => new Promise((r) => { release = () => r({ ok: true, run_id: p.run_id }); });
    T.click(T.button(card, 'Approve'));
    await settle();
    eq('Approve sends machine-dispatch-approve with the run id',
      T.called('machine-dispatch-approve').map((c) => c.params), [{ run_id: RUN }]);
    const busy = T.$('#board .inbox-card[data-dispatch="' + RUN + '"]');
    check('while it goes, both buttons are off',
      [...busy.querySelectorAll('.agent-request-actions > button')].every((b) => b.disabled));
    runs.shift();
    release();
    await settle();
    eq('approved, it leaves', T.$$('#board .inbox-card-dispatch').map((c) => c.dataset.dispatch), [RUN2]);

    // Decline that fails: the reason shows and the card stays.
    T.server['machine-dispatch-decline'] = () => { throw new Error('Corveil refused the claim'); };
    T.click(T.button(T.$('#board .inbox-card[data-dispatch="' + RUN2 + '"]'), 'Decline'));
    await settle();
    eq('Decline sends machine-dispatch-decline', T.called('machine-dispatch-decline').map((c) => c.params),
      [{ run_id: RUN2 }]);
    const kept = T.$('#board .inbox-card[data-dispatch="' + RUN2 + '"]');
    check('a failed decline keeps the card', !!kept);
    eq('…under the reason', kept.querySelector('.agent-request-error').textContent,
      'Couldn’t decline: Corveil refused the claim');
    T.server['machine-dispatch-decline'] = (p) => ({ ok: true, run_id: p.run_id });
    T.click(T.button(kept, 'Decline'));
    await settle();
    eq('declined, it leaves', T.$$('#board .inbox-card-dispatch').length, 0);

    // The flag goes off: the cards go, and nothing more is read.
    runs.push({ run_id: RUN, requested_by: 'user_123', source: 'decision', workspace: 'Acme', mode: 'review',
      url: 'https://github.com/acme/widgets/pull/9', created_at: ago(1) });
    await T.land([PRIMARY]);
    eq('a new run shows', T.$$('#board .inbox-card-dispatch').length, 1);
    const reads = T.called('machine-dispatch-get').length;
    T.server.flags = {};
    await T.land([PRIMARY]);
    eq('flag off, its cards go', T.$$('#board .inbox-card-dispatch').length, 0);
    eq('…and nothing is read', T.called('machine-dispatch-get').length, reads);
  }

  // -------------------------------------------------------------------------
  console.log('\nSecond PRs: offers on list-sessions rows (crow#1833)');
  {
    const T = load();
    const PR = 'https://github.com/acme/infra/pull/42';
    const PR2 = 'https://github.com/acme/app/pull/77';
    const PARENT = sdk('P', 'app-work', { agent_runtime: 'terminal', pending_request: null });
    const offer = (url, number, repo, minutes, extra) => Object.assign({
      url, number, repo, branch: 'feature/second', reasons: ['custom_link'], since: ago(minutes),
      headline: 'PR #' + number + ' in ' + repo + ' isn\'t watched. Give it its own session?',
    }, extra || {});
    T.sessionsLoaded = true;

    await T.land([PRIMARY, PARENT]);
    eq('no offers, nothing waits', T.inboxCount(), 0);

    const rows = () => [PRIMARY, Object.assign({}, PARENT, { pr_offers: [
      offer(PR, 42, 'acme/infra', 6, { reasons: ['custom_link', 'worktree'] }),
      offer(PR2, 77, 'acme/app', 2, { branch: 'fix/<b>bold</b>', reasons: ['add_link_skip'] }),
    ] })];
    await T.land(rows());
    eq('the session with the offers waits', T.inboxCount(), 1);
    T.renderSidebar();
    check('the Inbox pill shows with no SDK session', !!T.pillBadge());
    eq('…counting it once', T.pillBadge().textContent, '1');
    const archived = Object.assign({}, rows()[1], { status: 'archived' });
    await T.land([PRIMARY, archived]);
    eq('an archived session offers nothing', T.inboxCount(), 0);
    await T.land(rows());

    T.selectBoard('inbox');
    await settle();
    const cards = T.$$('#board .inbox-card-offer');
    eq('two offer cards, oldest first', cards.map((c) => c.dataset.offer), [PR, PR2]);
    const card = cards[0];
    eq('the card says Second PR', card.querySelector('.inbox-kind').textContent, 'Second PR');
    eq('…names the session', card.querySelector('.inbox-session').textContent, 'app-work');
    eq('…asks the question', card.querySelector('.inbox-offer-text').textContent,
      'PR #42 in acme/infra isn\u2019t watched. Give it its own session?');
    eq('…links the PR', card.querySelector('.inbox-offer-link').getAttribute('href'), PR);
    check('…and says why it counts', /linked as custom, opened from another of its worktrees/
      .test(card.querySelector('.inbox-offer-why').textContent));
    check('a branch is drawn as text', !cards[1].querySelector('b')
      && /fix\/<b>bold<\/b>/.test(cards[1].querySelector('.inbox-offer-why').textContent));
    eq('each has Open session, Not separate work and Spawn a child',
      [...card.querySelectorAll('.agent-request-actions > button')].map((b) => b.textContent),
      ['Open session', 'Not separate work', 'Spawn a child']);

    // The SDK runtime off for work sessions: every spawn would be refused, so
    // the open cards say it before a click (review of #2012).
    const runtime = (work) => () => ({ config: JSON.stringify({ sdkRuntime: { enabled: true, byKind: { work } } }) });
    const offNote = () => T.$('#board .inbox-card[data-offer="' + PR + '"] .inbox-offer-sdk-off');
    check('no SDK note before the config is known', !offNote());
    T.server['get-config'] = runtime('terminal');
    await T.loadUIConfig();
    await settle();
    check('the runtime off for work sessions: the card says so, up front',
      !!offNote() && /SDK runtime, which is off for work sessions/.test(offNote().textContent));
    const opens = [];
    T.setOpenSettings((tab) => opens.push(tab));
    T.click(T.$('#board .inbox-card[data-offer="' + PR + '"] .inbox-offer-settings'));
    eq('…and opens the setting', opens, ['experimental']);
    T.server['get-config'] = runtime('sdk');
    await T.loadUIConfig();
    await settle();
    check('turned on, the note and its button go', !offNote() && !T.$('#board .inbox-offer-settings'));

    // Spawn a child: spawn-child with the session as parent and the PR.
    const alerts = [];
    T.setAlert((body, opts) => alerts.push({ body, title: opts && opts.title }));
    let release;
    T.server['spawn-child'] = (p) => new Promise((r) => { release = () => r({ session_id: 'child', pr_url: p.pr_url }); });
    T.click(T.button(T.$('#board .inbox-card[data-offer="' + PR + '"]'), 'Spawn a child'));
    await settle();
    eq('Spawn a child sends spawn-child with the parent and the PR, asking crowd to tell the parent',
      T.called('spawn-child').map((c) => c.params), [{ parent_session_id: 'P', pr_url: PR, notify_takeover: true }]);
    const busy = T.$('#board .inbox-card[data-offer="' + PR + '"]');
    check('while it goes, its buttons are off',
      [...busy.querySelectorAll('.inbox-offer-dismiss, .inbox-offer-spawn')].every((b) => b.disabled));
    check('…and it says so', /Starting a child/.test(busy.textContent));
    release();
    await settle();
    eq('spawned, it leaves at once', T.$$('#board .inbox-card-offer').map((c) => c.dataset.offer), [PR2]);
    eq('a clean spawn shows no dialog', alerts, []);
    await T.land(rows());
    eq('…and stays gone while crowd still lists it', T.$$('#board .inbox-card-offer').map((c) => c.dataset.offer), [PR2]);

    // Not separate work that fails: the reason shows and the card stays.
    T.server['pr-offer-dismiss'] = () => { throw new Error('Session not found'); };
    T.click(T.button(T.$('#board .inbox-card[data-offer="' + PR2 + '"]'), 'Not separate work'));
    await settle();
    eq('Not separate work sends pr-offer-dismiss', T.called('pr-offer-dismiss').map((c) => c.params),
      [{ session_id: 'P', url: PR2 }]);
    const kept = T.$('#board .inbox-card[data-offer="' + PR2 + '"]');
    check('a failed dismiss keeps the card', !!kept);
    eq('…under the reason', kept.querySelector('.agent-request-error').textContent,
      'Couldn\u2019t dismiss: Session not found');
    T.server['pr-offer-dismiss'] = (p) => ({ dismissed: true, session_id: p.session_id, url: p.url });
    T.click(T.button(kept, 'Not separate work'));
    await settle();
    eq('dismissed, it leaves', T.$$('#board .inbox-card-offer').length, 0);

    // crowd drops both offers: nothing is held back for later.
    await T.land([PRIMARY, PARENT]);
    eq('no offers left, nothing waits', T.inboxCount(), 0);
    await T.land(rows());
    eq('an offer listed again after it went is shown again', T.inboxCount(), 1);
    eq('…each with its card', T.$$('#board .inbox-card-offer').length, 2);

    // A failed spawn keeps the card under the reason.
    T.server['spawn-child'] = () => { throw new Error('PR #42 is held by session other'); };
    T.click(T.button(T.$('#board .inbox-card[data-offer="' + PR + '"]'), 'Spawn a child'));
    await settle();
    eq('a failed spawn keeps the card, under the reason',
      T.$('#board .inbox-card[data-offer="' + PR + '"] .agent-request-error').textContent,
      'Couldn\u2019t spawn a child: PR #42 is held by session other');

    // Open session goes to the parent.
    T.click(T.button(T.$('#board .inbox-card[data-offer="' + PR + '"]'), 'Open session'));
    eq('Open session opens the parent', T.opened, ['P']);
  }

  // -------------------------------------------------------------------------
  console.log('\nSecond PRs: what a spawn leaves the operator to know (crow#1833)');
  {
    const T = load();
    const PARENT = sdk('P', 'app-work', { agent_runtime: 'terminal', pending_request: null });
    const offer = (n) => ({
      url: 'https://github.com/acme/infra/pull/' + n, number: n, repo: 'acme/infra', branch: 'b' + n,
      reasons: ['worktree'], since: ago(n), headline: '',
    });
    T.sessionsLoaded = true;
    await T.land([PRIMARY, Object.assign({}, PARENT, { pr_offers: [offer(1), offer(2), offer(3), offer(4)] })]);
    T.selectBoard('inbox');
    await settle();
    const alerts = [];
    T.setAlert((body, opts) => alerts.push({ body, title: opts && opts.title }));
    const TAKEOVER = 'Session app-work handed its worktree /dev/Corveil/infra-side and branch b1 to infra-pr-1, '
      + 'which owns them from now on. Stop working there: don\'t edit, commit or push in that worktree from app-work.';
    const answers = {
      1: { session_id: 'c1', took_over_worktree: true, parent_notice: 'sent', warning: TAKEOVER },
      2: { session_id: 'c2', took_over_worktree: true, parent_notice: 'not_sent', warning: TAKEOVER },
      3: { session_id: 'c3', agent_started: false,
        warning: 'The session was created, but its agent didn\'t start: boom. Start it with: crow start-agent --session c3' },
      4: { session_id: 'c4', took_over_worktree: true, parent_notice: 'queued', warning: TAKEOVER },
    };
    T.server['spawn-child'] = (p) => answers[Number(p.pr_url.split('/').pop())];
    for (const n of [1, 2, 3, 4]) {
      T.click(T.button(T.$('#board .inbox-card[data-offer="' + offer(n).url + '"]'), 'Spawn a child'));
      await settle();
    }
    eq('every spawn asks crowd to tell the parent',
      T.called('spawn-child').map((c) => c.params.notify_takeover), [true, true, true, true]);
    eq('each warning is a dialog', alerts.map((a) => a.title),
      ['Child session started', 'Child session started', 'Child session started', 'Child session started']);
    check('a takeover crowd told the parent about says so',
      alerts[0].body.startsWith(TAKEOVER) && /Crow told the parent session\u2019s agent\./.test(alerts[0].body));
    check('a takeover it couldn\'t tell the parent about asks the operator to',
      alerts[1].body.startsWith(TAKEOVER)
      && /couldn\u2019t tell the parent session\u2019s agent/.test(alerts[1].body)
      && /tell it before it works there again/.test(alerts[1].body));
    eq('an agent that didn\'t start shows the retry as it came', alerts[2].body, answers[3].warning);
    check('a notice held for an SDK agent says it is on its way, not lost',
      alerts[3].body.startsWith(TAKEOVER) && /queued the notice/.test(alerts[3].body)
      && /gets it as soon as it can/.test(alerts[3].body) && !/tell it before/.test(alerts[3].body));
    eq('all four cards leave', T.$$('#board .inbox-card-offer').length, 0);
  }

  // -------------------------------------------------------------------------
  console.log('\nApproved PRs set to Ask me: merge_ask on list-sessions rows (crow#1977)');
  {
    const T = load();
    const PR = 'https://github.com/acme/app/pull/7';
    const WORK = sdk('W', 'app-work', { agent_runtime: 'terminal', pending_request: null, autonomy: 'ask' });
    const asks = () => Object.assign({}, WORK, { merge_ask: {
      message: 'PR #7 is approved. <b>Ship</b> it?', since: ago(12), pr_url: PR, pr_number: 7,
    } });
    T.sessionsLoaded = true;
    await T.land([PRIMARY, WORK]);
    eq('an Ask me PR nobody approved asks nothing', T.inboxCount(), 0);

    await T.land([PRIMARY, asks()]);
    eq('an approved one waits', T.inboxCount(), 1);
    T.renderSidebar();
    check('the Inbox pill shows with no SDK session', !!T.pillBadge());
    check('…without calling it a question', /1 thing waits on you/.test(T.pillBadge().title));
    T.selectBoard('inbox');
    await settle();
    const card = T.$('#board .inbox-card-ask');
    eq('the card says Approved PR', card.querySelector('.inbox-kind').textContent, 'Approved PR');
    eq('…names the session', card.querySelector('.inbox-session').textContent, 'app-work');
    eq('…asks, as text', card.querySelector('.inbox-offer-text').textContent, 'PR #7 is approved. <b>Ship</b> it?');
    eq('…links the PR', card.querySelector('.inbox-offer-link').getAttribute('href'), PR);
    eq('it has Open session, Hold and Ship',
      [...card.querySelectorAll('.agent-request-actions > button')].map((b) => b.textContent),
      ['Open session', 'Hold', 'Ship']);

    let release;
    T.server['set-autonomy'] = () => new Promise((resolve) => { release = () => resolve({ ok: true, autonomy: 'ship' }); });
    T.click(T.button(card, 'Ship'));
    await settle();
    eq('Ship calls set-autonomy', T.called('set-autonomy').map((c) => c.params), [{ session_id: 'W', autonomy: 'ship' }]);
    check('it leaves at once', !T.$('#board .inbox-card-ask'));
    await T.land([PRIMARY, asks()]);
    check('…and a poll before crowd answered keeps it gone', !T.$('#board .inbox-card-ask'));
    release();
    await settle();

    T.server['set-autonomy'] = () => { throw new Error('not signed in'); };
    await T.land([PRIMARY, asks()]);
    T.click(T.button(T.$('#board .inbox-card-ask'), 'Hold'));
    await settle();
    check('a failed answer brings the card back', !!T.$('#board .inbox-card-ask'));
  }

  // -------------------------------------------------------------------------
  console.log('\nFailing jobs: list-sessions failing_jobs (crow#1980)');
  {
    const T = load();
    const JOB = '11111111-2222-3333-4444-555555555555';
    const JOB2 = '66666666-7777-8888-9999-000000000000';
    const opened = [];
    T.window.openJobSettings = (id) => { opened.push(id); };
    T.sessionsLoaded = true;

    await T.land([PRIMARY]);
    eq('a crowd that lists none: nothing waits', T.inboxCount(), 0);

    T.server.failing_jobs = [
      { job_id: JOB, name: 'Backlog brief', shared: false, failures: 14, since: ago(20160), retrying: false,
        session_id: '9C3A0000-0000-0000-0000-000000000000',
        error: 'The Manager session no longer exists. <img src=x onerror="window.__pwned=1">' },
      { job_id: JOB2, name: 'Nightly triage', shared: true, failures: 2, since: ago(60), retrying: true,
        session_id: PRIMARY.id, error: null },
    ];
    await T.land([PRIMARY]);
    eq('each failing job waits', T.inboxCount(), 2);
    T.renderSidebar();
    check('the Inbox pill shows with no SDK session', !!T.pillBadge());
    eq('…counting them', T.pillBadge().textContent, '2');
    check('…without calling them questions', /2 things wait on you/.test(T.pillBadge().title));

    T.selectBoard('inbox');
    await settle();
    const cards = T.$$('#board .inbox-card-job');
    eq('a card each, oldest failure first', cards.map((c) => c.dataset.job), [JOB, JOB2]);
    eq('it says what it is', cards[0].querySelector('.inbox-kind').textContent, 'Job failed');
    eq('…which job', cards[0].querySelector('.inbox-session').textContent, 'Backlog brief');
    const error = cards[0].querySelector('.inbox-job-error');
    check('…its error, as text', /no longer exists\. <img/.test(error.textContent)
      && !error.querySelector('img') && !T.window.__pwned);
    check('…how often, and since when', /^Failed 14 times in a row since /.test(cards[0].querySelector('.inbox-job-streak').textContent));
    check('a job retried every tick gives no count', /^Keeps failing since /.test(cards[1].querySelector('.inbox-job-streak').textContent));
    eq('a failure with no reason says so', cards[1].querySelector('.inbox-job-error').textContent, 'It gave no reason.');
    check('no Open session for one that is gone', !T.button(cards[0], 'Open session'));
    T.click(T.button(cards[1], 'Open session'));
    eq('Open session opens the one it failed in', T.opened, [PRIMARY.id]);
    T.click(T.button(cards[0], 'Open job'));
    T.click(cards[1].querySelector('.inbox-session'));
    eq('Open job, and its name, open the job', opened, [JOB, JOB2]);

    T.server.failing_jobs = T.server.failing_jobs.slice(1);
    await T.land([PRIMARY]);
    eq('a job that succeeded leaves', T.$$('#board .inbox-card-job').map((c) => c.dataset.job), [JOB2]);
    T.server.failing_jobs = [];
    await T.land([PRIMARY]);
    eq('…and so does the last one', T.$$('#board .inbox-card').length, 0);
    T.renderSidebar();
    check('…and the badge', T.pillBadge() === null);
  }

  // -------------------------------------------------------------------------
  console.log('\nMerge alerts: list-sessions merge_alerts (crow#1982)');
  {
    const T = load();
    T.sessionsLoaded = true;
    const repo = (name, minutes, ...lines) => ({ repo: name, since: ago(minutes),
      alerts: lines.map((text) => ({ metric: 'suites_per_merged_pr', text })) });

    await T.land([PRIMARY]);
    eq('a crowd that lists none: nothing waits', T.inboxCount(), 0);

    T.server.merge_alerts = [
      repo('acme/api', 60, '4.1 full suites per merged PR. Normal here is 2.', 'A second line <img src=x>'),
      repo('acme/site', 300, 'PR #7 is held, and a branch update started a full suite on it.'),
    ];
    await T.land([PRIMARY]);
    T.renderSidebar();
    eq('one item per repo, however many numbers', T.pillBadge().textContent, '2');
    check('…not called questions', /2 things wait on you/.test(T.pillBadge().title));

    T.selectBoard('inbox');
    await settle();
    const cards = T.$$('#board .inbox-card-merges');
    eq('oldest first', cards.map((c) => c.dataset.repo), ['acme/site', 'acme/api']);
    eq('a line per number, as text', [...cards[1].querySelectorAll('.inbox-merge-line')].map((n) => n.textContent),
      ['4.1 full suites per merged PR. Normal here is 2.', 'A second line <img src=x>']);
    check('it says when it goes', /^Since .*stays here until it recovers or you dismiss it\.$/.test(cards[0].querySelector('.inbox-job-streak').textContent));
    eq('Dismiss, and the way to the numbers', [...cards[0].querySelectorAll('.agent-request-actions button')].map((b) => b.textContent),
      ['Dismiss', 'Open Scorecard']);

    await T.land([PRIMARY]);
    check('the same alert on the next poll is the same card', T.$$('#board .inbox-card-merges')[0] === cards[0]);

    T.server.merge_alerts = T.server.merge_alerts.slice(0, 1);
    await T.land([PRIMARY]);
    eq('a repo that recovered leaves', T.$$('#board .inbox-card-merges').map((c) => c.dataset.repo), ['acme/api']);
    T.click(T.button(T.$$('#board .inbox-card-merges')[0], 'Open Scorecard'));
    eq('Open Scorecard opens it', T.selectedBoard, 'scorecard');
    T.server.merge_alerts = undefined;
    await T.land([PRIMARY]);
    eq('…and so does the last one', T.inboxCount(), 0);
  }

  // -------------------------------------------------------------------------
  console.log('\nDismiss: cards with nothing to answer');
  {
    const T = load();
    T.sessionsLoaded = true;
    const alerts = [];
    T.setAlert((m) => alerts.push(m));
    const term = (id, extra) => Object.assign({ id, name: id, status: 'active', kind: 'work', agent_kind: 'claude-code',
      agent_runtime: 'terminal' }, extra);
    const need = (kind) => [{ kind, message: kind, since: ago(5) }];
    // `needs_you` as given: withNeeds would work it out again.
    const land = async (...rows) => {
      T.server.sessions = [];
      const get = T.server;
      T.setRpc(async (method, params) => {
        T.calls.push({ method, params });
        if (method === 'list-sessions') {
          return { sessions: [PRIMARY].concat(rows), flags: {}, failing_jobs: get.failing_jobs, merge_alerts: get.merge_alerts,
            releases: get.releases };
        }
        return typeof get[method] === 'function' ? get[method](params) : {};
      });
      await T.refreshSessions();
      await settle();
    };
    T.server.merge_alerts = [{ repo: 'acme/api', since: ago(60), alerts: [{ metric: 'suites_per_merged_pr', text: 'Up.' }] }];
    T.server.failing_jobs = [{ job_id: 'J1', name: 'Brief', failures: 3, since: ago(50), error: 'gone' }];
    T.server.releases = [{ id: 'acme/api@v1', unreadable: 'It is damaged.' }];
    await land();
    T.selectBoard('inbox');
    await settle();
    eq('three cards wait', T.inboxCount(), 3);

    T.server['inbox-dismiss'] = () => { throw new Error('no such verb'); };
    T.click(T.button(T.$('#board .inbox-card-merges'), 'Dismiss'));
    await settle();
    check('a failed dismissal says so', /no such verb/.test(alerts[0]));
    check('…and keeps the card, to press again', !T.button(T.$('#board .inbox-card-merges'), 'Dismiss').disabled);

    // crowd leaves out what was dismissed, and marks a release.
    T.server['inbox-dismiss'] = (p) => {
      if (p.kind === 'merge_alert') T.server.merge_alerts = [];
      if (p.kind === 'failing_job') T.server.failing_jobs = [];
      if (p.kind === 'release') T.server.releases = [Object.assign({ dismissed: true }, T.server.releases[0])];
      return { dismissed: true };
    };
    T.calls.length = 0;
    for (const card of ['merges', 'job', 'release']) {
      T.click(T.button(T.$('#board .inbox-card-' + card), 'Dismiss'));
      await settle();
      check('Dismiss takes the ' + card + ' card away', !T.$('#board .inbox-card-' + card));
    }
    eq('each through inbox-dismiss, by its id', T.called('inbox-dismiss').map((c) => [c.params.kind, c.params.id]),
      [['merge_alert', 'acme/api'], ['failing_job', 'J1'], ['release', 'acme/api@v1']]);
    eq('…and off the count', T.inboxCount(), 0);

    const dismissOf = (id) => T.button(T.$('#board .inbox-card[data-session-id="' + id + '"]'), 'Dismiss');
    T.server['snooze-session'] = (p) => ({ session_id: p.session_id, snoozed_until: '9999-12-31T00:00:00Z' });
    await land(term('W', { needs_you: need('agent_exited') }), term('P', { attention: 'permission_prompt', needs_you: need('approval') }),
      term('R', { kind: 'review', status: 'completed', needs_you: need('review_failed') }));
    eq('three sessions wait', T.inboxCount(), 3);
    check('none for an agent that waits for an approval', !dismissOf('P'));

    // crowd refuses to snooze a session with an open approval, also when that
    // is on a card of its own.
    const approve = approval('M', 3);
    T.server.snapshots.M = { session_id: 'M', open_requests: [approve], items: [], request_items: [] };
    T.server['get-agent-snapshot'] = (p) => T.server.snapshots[p.session_id];
    const both = need('approval').concat(need('merge_blocked'));
    const rest = [term('W', { needs_you: need('agent_exited') }),
      term('R', { kind: 'review', status: 'completed', needs_you: need('review_failed') })];
    const blocked = () => T.$('#board .inbox-card[data-need="merge_blocked"]');
    await land(sdk('M', 'M', { pending_request: pending(approve), needs_you: both }), ...rest);
    check('a blocked merge beside an open approval has a card of its own', !!T.card(approve.request_id) && !!blocked());
    check('…with no Dismiss', !T.button(blocked(), 'Dismiss'));
    await land(sdk('M', 'M', { pending_request: null, needs_you: need('merge_blocked') }), ...rest);
    check('…until the approval is answered', !!T.button(blocked(), 'Dismiss'));

    T.click(dismissOf('W'));
    await settle();
    eq('a session is snoozed until it needs you', T.called('snooze-session').map((c) => c.params),
      [{ session_id: 'W', indefinitely: true }]);
    check('…and its card goes', !T.$('#board .inbox-card[data-session-id="W"]'));
    T.click(dismissOf('R'));
    await settle();
    eq('a review with no verdict is finished', T.called('complete-session').map((c) => c.params.session_id), ['R']);
  }

  // -------------------------------------------------------------------------
  console.log('\nAWS sign-ins: list-sessions aws_waits (crow#2014)');
  {
    const T = load();
    T.sessionsLoaded = true;
    const LINK = 'https://device.sso.us-east-1.amazonaws.com/?user_code=WXYZ-TEST';
    const work = { id: 'W', name: 'release-run', status: 'active', kind: 'work', agent_runtime: 'terminal' };
    const since = [ago(9), ago(4)];
    const aws = (over) => Object.assign({
      profile: 'demo', state: 'signed_out', signed_in: false, expected_account: '111122223333', found_account: null,
      message: 'AWS profile demo is signed out.', since: since[0], signing_in: null, sign_in_error: null,
      sessions: [{ session_id: 'W', session_name: 'release-run', steps: ['read the logs', '<img src=x>'], since: since[0] },
        { session_id: 'gone', session_name: 'other-run', steps: ['roll out'], since: since[1] }],
    }, over || {});
    const card = () => T.$('#board .inbox-card-aws');
    const text = (sel) => (card().querySelector(sel) || {}).textContent;
    const buttons = () => [...card().querySelectorAll('.agent-request-actions button')].map((b) => b.textContent);
    const land = async (...waits) => { T.server.aws_waits = waits; await T.land([PRIMARY, work]); };

    await land(aws());
    T.renderSidebar();
    eq('one card per profile, with no SDK session', T.pillBadge().textContent, '1');
    check('…not called a question', /1 thing waits on you/.test(T.pillBadge().title));
    check('…and it has a row under Needs you, counted there too', /AWS sign-in/.test(T.$('#sidebar').textContent)
      && T.$('#sidebar .divider-needs .shelf-count').textContent === '1');
    T.selectBoard('inbox');
    await settle();
    eq('where the profile stands', text('.inbox-aws-state'), 'AWS profile demo is signed out.');
    eq('who waits, with which steps, as text', [...card().querySelectorAll('.inbox-aws-wait')].map((w) => w.textContent),
      ['release-run waits to:read the logs<img src=x>', 'other-run waits to:roll out']);
    eq('a remote browser offers only the phone', buttons(), ['Sign in from my phone']);
    T.click(T.button(card(), 'release-run'));
    eq('the session opens from its name', T.opened, ['W']);

    T.uiConfig.isLocal = true;
    T.renderBoard();
    eq('a local browser offers both', buttons(), ['Sign in on this Mac', 'Sign in from my phone']);

    // From a phone: the link and the code, once crowd has them.
    let answer = null;
    T.server['aws-login-start'] = () => new Promise((resolve) => { answer = resolve; });
    T.click(T.button(card(), 'Sign in from my phone'));
    await settle();
    eq('it asks for the device flow', T.called('aws-login-start').pop().params, { profile: 'demo', mode: 'device' });
    eq('nothing else can start meanwhile', buttons(), ['Cancel sign-in']);
    check('…nor be cancelled before it has an id', T.button(card(), 'Cancel sign-in').disabled);
    answer({ flow_id: 'f1', url: LINK, code: 'WXYZ-TEST' });
    await settle();
    eq('the link', card().querySelector('.inbox-aws-link').href, LINK);
    check('…opens elsewhere, without a referrer', card().querySelector('.inbox-aws-link').rel === 'noopener noreferrer'
      && card().querySelector('.inbox-aws-link').target === '_blank');
    eq('the code', text('.inbox-aws-code'), 'WXYZ-TEST');
    await land(aws());
    check('a list-sessions read before the sign-in started doesn\'t drop it', !!card().querySelector('.inbox-aws-code'));
    const running = { signing_in: { flow_id: 'f1', mode: 'device' } };
    await land(aws(running));
    const drawn = card();
    await land(aws(running));
    check('the next poll keeps the card', card() === drawn);

    // Cancelled here.
    T.click(T.button(card(), 'Cancel sign-in'));
    await settle();
    eq('Cancel names the sign-in', T.called('aws-login-cancel').pop().params, { flow_id: 'f1' });
    await land(aws({ sign_in_error: 'The sign-in was cancelled. Start it again when you\'re ready.' }));
    check('the link is gone', !card().querySelector('.inbox-aws-flow'));
    eq('…and the card says why', text('.agent-request-error'), 'The sign-in was cancelled. Start it again when you\'re ready.');

    // A sign-in another page started.
    await land(aws({ signing_in: { flow_id: 'f2', mode: 'browser' } }));
    check('no link here for it', !card().querySelector('.inbox-aws-link') && /is running/.test(text('.inbox-aws-flow')));
    eq('it can be cancelled or replaced', buttons(), ['Cancel sign-in', 'Sign in on this Mac', 'Sign in from my phone']);
    T.click(T.button(card(), 'Cancel sign-in'));
    await settle();
    eq('Cancel names that one', T.called('aws-login-cancel').pop().params, { flow_id: 'f2' });

    // On this Mac: no code. It ends: this page's panel goes.
    await land(aws());
    T.server['aws-login-start'] = () => ({ flow_id: 'f3', url: 'https://oidc.us-east-1.amazonaws.com/authorize?x=1', code: null });
    T.click(T.button(card(), 'Sign in on this Mac'));
    await settle();
    eq('it asks for the browser', T.called('aws-login-start').pop().params, { profile: 'demo', mode: 'browser' });
    check('no code to show', !card().querySelector('.inbox-aws-code') && !!card().querySelector('.inbox-aws-link'));
    await land(aws({ signing_in: { flow_id: 'f3', mode: 'browser' } }));
    await land(aws({ state: 'other_account', found_account: '444455556666',
      message: 'AWS profile demo is signed in to account 444455556666, not the expected 111122223333.' }));
    check('it ended', !card().querySelector('.inbox-aws-flow'));
    check('the account that was found', text('.inbox-aws-state').includes('444455556666'));
    eq('the number can be corrected', buttons(), ['Open Settings', 'Sign in on this Mac', 'Sign in from my phone']);

    // Links that aren't AWS's, and a start that failed.
    for (const url of ['https://amazonaws.com.evil.test/', 'http://device.sso.us-east-1.amazonaws.com/', 'javascript:alert(1)',
      'https://user:pw@device.sso.us-east-1.amazonaws.com/', null]) {
      T.server['aws-login-start'] = () => ({ flow_id: 'bad', url, code: null });
      T.click(T.button(card(), 'Sign in from my phone'));
      await settle();
      check('refused: ' + url, !card().querySelector('.inbox-aws-link') && /did not return/.test(text('.agent-request-error')));
      eq('…and its sign-in stopped', T.called('aws-login-cancel').pop().params, { flow_id: 'bad' });
    }
    T.server['aws-login-start'] = () => { throw new Error('AWS profile demo has no SSO sign-in set up.'); };
    T.click(T.button(card(), 'Sign in from my phone'));
    await settle();
    eq('a failed start says why', text('.agent-request-error'), 'AWS profile demo has no SSO sign-in set up.');

    // A profile the operator hasn't added.
    let opened = null;
    T.setOpenSettings((tab) => { opened = tab; });
    await land(aws({ profile: 'new-one', state: 'not_added', message: 'AWS profile new-one isn\'t added to Crow yet.' }));
    eq('no sign-in before it is added', buttons(), ['Open Settings']);
    T.click(T.button(card(), 'Open Settings'));
    eq('Open Settings goes to Integrations', opened, 'integrations');

    await land();
    T.renderSidebar();
    eq('signed in, or withdrawn: the card is gone', [T.inboxCount(), T.$$('#board .inbox-card-aws').length], [0, 0]);
    T.server.aws_waits = undefined;
    await T.land([PRIMARY, work]);
    eq('a crowd without it lists none', T.inboxCount(), 0);
  }

  // -------------------------------------------------------------------------
  console.log('\nLoading');
  {
    const index = fs.readFileSync(WEB + 'index.html', 'utf8');
    check('index.html loads inbox.js after agent-requests.js and boards.js, before app.js',
      index.indexOf('/agent-requests.js') < index.indexOf('/inbox.js')
      && index.indexOf('/boards.js') < index.indexOf('/inbox.js')
      && index.indexOf('/inbox.js') < index.indexOf('/app.js'));
    const assets = fs.readFileSync(require('path').join(__dirname, '../Sources/CrowDaemon/StaticAssets.swift'), 'utf8');
    check('crowd serves it', assets.includes('"inbox.js"'));
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
}

run().catch((e) => { console.error(e); process.exit(1); });
