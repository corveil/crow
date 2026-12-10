const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1638: components in the SDK session view (agent-components.js), run
// with the real client scripts under jsdom, a fake `subscribeAgentEvents` and
// a stubbed rpc. Checks:
//   - drawing: title, rows, status chips (with their words) and buttons, all
//     with textContent: `<img onerror>` in every text field shows as text;
//   - the `show_component` call that showed a component draws no row; a
//     refused call keeps its row with the reason;
//   - one per key: a newer component right after an older one replaces it in
//     place; with anything between, the older one is an "Updated below" line
//     whose jump brings the newer one into view;
//   - a finished turn keeps its components out of the "Worked for" fold;
//   - a click sends the button's message as the next message once, even on a
//     double tap, with a command id: idle it starts a turn, while a turn runs
//     it queues, ⌘-click steers, and with a request open ⌘-click still
//     queues. The button reads Sending…, then Sent (or Queued from crowd's
//     queue) and stays disabled, across redraws; a failed send gives it back;
//   - the bubble of a message a button sent reads "from {title}";
//   - the golden fixture (CrowCore's component.json) replayed into the view;
//   - phone layout: buttons 44 px, a row's buttons wrap under its text;
//   - isolation: agent-components.js calls none of chat.js's functions.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  onAgentViewSessions: () => onAgentViewSessions(),
  get agentView() { return agentView; },
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  uiConfig,
  stub() {
    ensureTerminal = function () {};
    fitTerminal = function () {};
    attachWindow = function () {};
    renderSidebar = function () {};
    renderStatusBar = function () {};
    refreshLive = async function () {};
    refreshArtifacts = async function () {};
    refreshBoard = async function () {};
    renderBoard = function () {};
    detectSessionSounds = function () {};
    persistSidebarCache = function () {};
    alertModal = function () {};
  },
  setRpc(fn) { rpc = fn; },
  setSubscribe(fn) { subscribeAgentEvents = fn; },
};
`;

const CSS = fs.readFileSync(path.join(WEB, 'agent-view.css'), 'utf8');
const MARKUP = `<!doctype html><html><head><style>${CSS}</style></head><body>
  <div id="app">
    <button id="back-to-sidebar"></button>
    <aside id="sidebar"></aside>
    <main id="detail">
      <header id="detail-header"></header>
      <div id="detail-artifacts"></div>
      <div id="detail-recordings"></div>
      <div id="tabbar"></div>
      <div id="terminal-wrap"><div id="terminal"></div></div>
      <div id="board"></div>
      <div id="detail-empty"><img class="empty-brand"><div class="empty-msg">Select a session</div></div>
    </main>
  </div>
  <div id="statusbar"></div>
  <div id="session-switcher" hidden></div>
</body></html>`;

const SDK_ID = 'sess-sdk';
const sdkRow = () => ({ id: SDK_ID, name: 'sdk-one', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: '/wt/a',
  agent_runner: { state: 'running', connected: true, runner_id: 'r1', turn_state: 'idle', pending_requests: [], stop: null, context: null, model: null },
  agent_queue: { paused: false, pause_reason: null, entries: [] },
  agent_options: { model: null, effort: null, permission_mode: 'default' } });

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
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const BASE = Date.UTC(2026, 11, 8, 12, 0, 0);

function load(opts) {
  const o = opts || {};
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.clearInterval = () => {};
  window.setTimeout = () => 0;
  window.clearTimeout = () => {};
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  window.matchMedia = (q) => ({ matches: /coarse/.test(q) ? !!o.coarse : false, addListener() {}, addEventListener() {} });
  const scrolled = [];
  window.HTMLElement.prototype.scrollIntoView = function () { scrolled.push(this); };
  Object.defineProperty(window.navigator, 'platform', { value: 'MacIntel', configurable: true });

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.scrolled = scrolled;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  vm.runInContext('Date.now = () => ' + BASE, ctx);

  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = { sessionId, handlers, items: new Map(), awaiting: true, closed: false, unsubscribe() { stream.closed = true; } };
    T.streams.push(stream);
    return stream;
  });
  T.calls = [];
  T.server = {
    sessions: [Object.assign(sdkRow(), o.row || {})],
    send: () => ({ sent: true, route: 'sdk' }),
  };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') return { sessions: T.server.sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'get-config') return { config: JSON.stringify({}) };
    if (typeof T.server[method] === 'function') return T.server[method](params);
    return {};
  });
  window.fetch = async () => ({ ok: false, status: 404, json: async () => ({}) });
  T.sessions = T.server.sessions;
  T.sessionsLoaded = true;
  T.called = (m) => T.calls.filter((c) => c.method === m);
  T.row = () => T.sessions.find((s) => s.id === SDK_ID);
  T.$ = (id) => T.doc.getElementById(id);
  T.log = () => T.$('agent-log');
  return T;
}

function replay(stream, events) {
  stream.awaiting = true;
  for (const e of events) {
    if (e.type === 'item.upserted') stream.items.set(e.payload.item_id, e.payload);
    stream.handlers.onEvent(e, stream);
  }
  stream.awaiting = false;
  stream.handlers.onSync(stream);
}
function live(T, stream, events) {
  stream.awaiting = false;
  for (const e of [].concat(events)) {
    if (e.type === 'item.upserted') stream.items.set(e.payload.item_id, e.payload);
    stream.handlers.onEvent(e, stream);
  }
  T.flushFrames();
}
let seq = 0;
const at = (ms) => new Date(BASE + ms).toISOString();
const ev = (type, payload) => ({ type, session_seq: ++seq, at: at(seq), payload });
const started = (turn) => ev('turn.started', { turn_id: turn, status: 'running' });
const completed = (turn) => ev('turn.completed', { turn_id: turn, status: 'completed', duration_ms: 4000 });
const item = (p) => ev('item.upserted', Object.assign({ status: 'completed', started_at: at(seq), completed_at: at(seq) }, p));
const user = (id, turn, text, extra) => item(Object.assign({ item_id: 'item:claude:' + id, turn_id: turn, kind: 'user_message', text }, extra || {}));
const reply = (id, turn, text) => item({ item_id: 'item:claude:' + id + '#0', turn_id: turn, kind: 'assistant_message', text });
const showCall = (id, turn, status, extra) => item(Object.assign({ item_id: 'item:claude:' + id, turn_id: turn,
  kind: 'tool_call', tool_name: 'mcp__crow_session_view__show_component', tool_kind: 'mcp', status }, extra || {}));
const component = (id, turn, spec) => item({ item_id: 'item:claude:' + id + '#component', turn_id: turn, kind: 'component', component: spec });
const bash = (id, turn) => item({ item_id: 'item:claude:' + id, turn_id: turn, kind: 'tool_call', tool_name: 'Bash',
  tool_kind: 'command', input: { command: 'gh pr list' }, output_text: '201\n203', status: 'completed' });

const queueSpec = (extra) => Object.assign({
  key: 'ci-queue:acme/api', title: 'CI queue: acme/api',
  rows: [
    { id: 'pr-201', text: '#201 suite running', status: 'running', buttons: [{ label: 'Hold', message: 'Hold PR #201 in the CI queue.' }] },
    { id: 'pr-203', text: '#203 ready', status: 'ok', buttons: [
      { label: 'Hold', message: 'Hold PR #203 in the CI queue.' },
      { label: 'Move first', message: 'Move PR #203 to the front of the CI queue.' }] },
    { id: 'pr-208', text: '#208 not approved yet', status: 'warn' },
  ],
  buttons: [{ label: 'Stop the queue', message: 'Stop the CI queue.' }],
}, extra || {});

async function open(T, events) {
  await T.selectSession(SDK_ID);
  await settle();
  const stream = T.streams[T.streams.length - 1];
  replay(stream, events || []);
  T.flushFrames();
  await settle();
  return stream;
}
function click(T, node, init) {
  node.dispatchEvent(new T.window.MouseEvent('click', Object.assign({ bubbles: true, cancelable: true }, init || {})));
}
const cards = (T) => [...T.log().querySelectorAll('.agent-component')];
const stubs = (T) => [...T.log().querySelectorAll('.agent-component-stub')];
const buttonsOf = (node) => [...node.querySelectorAll('.agent-component-btn')];
const buttonNamed = (node, label, n) => buttonsOf(node).filter((b) => b.textContent === label)[n || 0];
const sends = (T) => T.called('send').map((c) => c.params);
const topLevel = (T) => [...T.log().children];

(async () => {
  // -------------------------------------------------------------------------
  console.log('Drawing, as text only:');
  {
    const T = load();
    const evil = '<img src=x onerror="window.__xss=1">';
    await open(T, [
      user('u1', 'turn:a', 'Show the queue.'), started('turn:a'),
      showCall('toolu_1', 'turn:a', 'completed'),
      component('toolu_1', 'turn:a', {
        key: evil, title: evil,
        rows: [
          { id: evil, text: evil, status: 'blocked', buttons: [{ label: evil, message: evil }] },
          { id: 'b', text: 'plain row', status: 'running' },
          { id: 'c', text: 'no chip' },
        ],
        buttons: [{ label: 'Stop', message: 'Stop the CI queue.' }],
      }),
    ]);
    const card = cards(T)[0];
    check('a component draws as one card', cards(T).length === 1 && !!card);
    eq('its title is the literal text', card.querySelector('.agent-component-title').textContent, evil);
    eq('every row draws', card.querySelectorAll('.agent-component-row').length, 3);
    eq('a row\'s text is literal', card.querySelector('.agent-component-text').textContent, evil);
    eq('a status this build doesn\'t know shows as itself', card.querySelector('.agent-component-chip').textContent, 'blocked');
    const chips = [...card.querySelectorAll('.agent-component-chip')];
    check('a known status shows its word, coloured by class',
      chips[1].textContent === 'Running' && chips[1].classList.contains('status-running'));
    eq('a row without a status has no chip', card.querySelectorAll('.agent-component-row')[2].querySelector('.agent-component-chip'), null);
    const evilButton = buttonsOf(card)[0];
    eq('a button\'s label is literal', evilButton.textContent, evil);
    check('its message shows on hover, as text', evilButton.title.startsWith(evil));
    eq('the component\'s own buttons sit below the rows', [...card.querySelectorAll('.agent-component-foot .agent-component-btn')].map((b) => b.textContent), ['Stop']);
    eq('no element came from the agent\'s strings', T.log().querySelectorAll('img, script, [onerror]').length, 0);
    check('nothing ran', T.window.__xss === undefined);
    eq('the call that showed it draws no row', T.log().querySelector('[data-item-id="item:claude:toolu_1"]'), null);
    check('the card is the item\'s', card.dataset.itemId === 'item:claude:toolu_1#component');
    check('it is labelled by its title', card.getAttribute('aria-label') === evil);
  }

  // -------------------------------------------------------------------------
  console.log('\nA refused call, and one per key:');
  {
    const T = load();
    const stream = await open(T, [
      user('u1', 'turn:a', 'Show the queue.'), started('turn:a'),
      showCall('toolu_2', 'turn:a', 'failed', { is_error: true, output_text: 'The component was not shown: rows[0].color is not a field of this.' }),
      showCall('toolu_1', 'turn:a', 'completed'),
      component('toolu_1', 'turn:a', queueSpec()),
    ]);
    check('a refused call keeps its row', !!T.log().querySelector('[data-item-id="item:claude:toolu_2"]'));
    check('with the reason', T.log().textContent.includes('rows[0].color is not a field of this'));
    const first = cards(T)[0];

    // The same key, right after: the update replaces it in place.
    live(T, stream, [showCall('toolu_3', 'turn:a', 'running')]);
    eq('a running call draws no row either', T.log().querySelector('[data-item-id="item:claude:toolu_3"]'), null);
    live(T, stream, [showCall('toolu_3', 'turn:a', 'completed'),
      component('toolu_3', 'turn:a', queueSpec({ title: 'CI queue: acme/api (2)' }))]);
    eq('the newer component of the key replaces the older one', cards(T).map((c) => c.dataset.itemId), ['item:claude:toolu_3#component']);
    eq('in place: no "Updated below" line when it comes right after', stubs(T).length, 0);
    check('the older card is gone from the log', !first.isConnected);

    // Something between: the older one is an "Updated below" line.
    live(T, stream, [reply('msg_1', 'turn:a', 'Here it is.'), showCall('toolu_4', 'turn:a', 'completed'),
      component('toolu_4', 'turn:a', queueSpec({ title: 'CI queue: acme/api (3)' }))]);
    eq('one card per key', cards(T).map((c) => c.dataset.itemId), ['item:claude:toolu_4#component']);
    eq('the older one leaves one line', stubs(T).map((s) => s.dataset.itemId), ['item:claude:toolu_3#component']);
    const stub = stubs(T)[0];
    eq('naming it, with "Updated below"', [stub.querySelector('.agent-component-stub-title').textContent,
      stub.querySelector('.agent-component-jump').textContent], ['CI queue: acme/api (2)', 'Updated below']);
    eq('and no buttons: an old card can\'t send', stub.querySelectorAll('.agent-component-btn').length, 0);
    T.scrolled.length = 0;
    click(T, stub.querySelector('.agent-component-jump'));
    T.flushFrames();
    check('its jump brings the newer one into view', T.scrolled.includes(cards(T)[0]));
    live(T, stream, component('toolu_5', 'turn:a', queueSpec({ key: 'other', title: 'Another list' })));
    eq('another key is another card', cards(T).length, 2);
  }

  // -------------------------------------------------------------------------
  console.log('\nA finished turn keeps its components out of the fold:');
  {
    const T = load();
    await open(T, [
      user('u1', 'turn:a', 'Show the queue.'), started('turn:a'),
      bash('toolu_0', 'turn:a'),
      showCall('toolu_1', 'turn:a', 'completed'),
      component('toolu_1', 'turn:a', queueSpec()),
      reply('msg_1', 'turn:a', 'The queue is up.'),
      completed('turn:a'),
    ]);
    const rows = topLevel(T);
    const fold = T.log().querySelector('.agent-fold');
    check('the work folds', !!fold && fold.parentNode === T.log());
    check('the command is in the fold', !!fold.querySelector('[data-item-id="item:claude:toolu_0"]'));
    const card = cards(T)[0];
    check('the card is not', !!card && card.parentNode === T.log());
    check('it comes after the fold and before the reply', rows.indexOf(fold) < rows.indexOf(card)
      && rows.indexOf(card) < rows.findIndex((n) => n.classList.contains('agent-assistant')));
  }

  // -------------------------------------------------------------------------
  console.log('\nA click sends once:');
  {
    const T = load();
    const stream = await open(T, [
      user('u1', 'turn:a', 'Show the queue.'), started('turn:a'),
      showCall('toolu_1', 'turn:a', 'completed'), component('toolu_1', 'turn:a', queueSpec()),
      reply('msg_1', 'turn:a', 'The queue is up.'), completed('turn:a'),
    ]);
    let release;
    T.server.send = () => new Promise((r) => { release = () => r({ sent: true, route: 'sdk' }); });
    const hold = buttonNamed(cards(T)[0], 'Hold', 1);
    click(T, hold);
    click(T, hold);
    check('the button disables at once', hold.disabled && hold.textContent === 'Sending…');
    T.flushFrames();
    const redrawn = buttonNamed(cards(T)[0], 'Sending…');
    check('a redraw keeps it disabled', !!redrawn && redrawn.disabled);
    click(T, redrawn);
    await settle();
    eq('a double tap, and a tap on its redrawn node, send once', sends(T).length, 1);
    const p = sends(T)[0];
    check('the message goes as the next message, raw, with a command id',
      p.text === 'Hold PR #203 in the CI queue.' && p.raw === true && p.session_id === SDK_ID && UUID.test(p.command_id));
    check('idle, it starts a turn (no mode)', !('mode' in p));
    release();
    await settle();
    T.flushFrames();
    const sent = buttonsOf(cards(T)[0]).find((b) => b.dataset.slot === 'row:pr-203:0');
    check('then it reads Sent and stays disabled', sent.textContent === 'Sent' && sent.disabled);
    eq('its name keeps the label', sent.getAttribute('aria-label'), 'Hold: Sent');
    check('the other buttons are still live', !buttonNamed(cards(T)[0], 'Move first').disabled
      && !buttonNamed(cards(T)[0], 'Hold', 0).disabled);
    live(T, stream, [user('u2', 'turn:b', 'Hold PR #203 in the CI queue.'), started('turn:b')]);
    const bubble = [...T.log().querySelectorAll('.agent-user')].pop();
    eq('the bubble reads "from {title}"', bubble.querySelector('.agent-msg-from').textContent, 'from CI queue: acme/api');
    eq('a typed message has no tag', T.log().querySelector('.agent-user .agent-msg-from') === bubble.querySelector('.agent-msg-from'), true);
    const T2 = load();
    await open(T2, [
      user('u1', 'turn:a', 'Show the queue.'), started('turn:a'),
      showCall('toolu_1', 'turn:a', 'completed'), component('toolu_1', 'turn:a', queueSpec()), completed('turn:a'),
      user('u2', 'turn:b', 'Hold PR #203 in the CI queue.'), started('turn:b'),
    ]);
    const after = buttonsOf(cards(T2)[0]).find((b) => b.dataset.slot === 'row:pr-203:0');
    check('another browser, or a reload, reads Sent from the log', after.textContent === 'Sent' && after.disabled);
    eq('and tags the bubble too', T2.log().querySelector('.agent-msg-from').textContent, 'from CI queue: acme/api');
  }

  // -------------------------------------------------------------------------
  console.log('\nWhile the agent works:');
  {
    const T = load();
    const stream = await open(T, [
      user('u1', 'turn:a', 'Show the queue.'), started('turn:a'),
      showCall('toolu_1', 'turn:a', 'completed'), component('toolu_1', 'turn:a', queueSpec()),
    ]);
    const card = () => cards(T)[0];
    check('a button says it queues, and ⌘-click steers', buttonNamed(card(), 'Hold').title.includes('Queues until the agent is free; ⌘-click to steer'));
    T.server.send = () => ({ queued: true, queue_id: 'q-1', position: 1 });
    click(T, buttonNamed(card(), 'Hold'));
    await settle();
    T.flushFrames();
    eq('a click queues, the default', sends(T)[0].mode, 'queue');
    const queued = buttonsOf(card()).find((b) => b.dataset.slot === 'row:pr-201:0');
    check('the button reads Queued, from crowd\'s queue', queued.textContent === 'Queued' && queued.disabled);
    check('the queue under the composer shows it', T.$('agent-queue').textContent.includes('Hold PR #201 in the CI queue.'));
    // crowd's queue drops it (the operator removed it): the button is live again.
    T.row().agent_queue = { paused: false, pause_reason: null, entries: [] };
    T.onAgentViewSessions();
    T.flushFrames();
    const back = buttonsOf(card()).find((b) => b.dataset.slot === 'row:pr-201:0');
    check('removed from the queue, it can be pressed again', back.textContent === 'Hold' && !back.disabled);

    T.server.send = () => ({ sent: true, route: 'sdk' });
    click(T, buttonNamed(card(), 'Move first'), { metaKey: true });
    await settle();
    eq('⌘-click steers', sends(T)[1].mode, 'steer');
    T.row().agent_runner.pending_requests = [{ request_id: 'request:claude:toolu_9' }];
    T.flushFrames();
    live(T, stream, []);
    check('with a request open, the hint says it queues', buttonNamed(card(), 'Stop the queue').title.includes('the agent waits on a request'));
    click(T, buttonNamed(card(), 'Stop the queue'), { metaKey: true });
    await settle();
    eq('and ⌘-click queues too', sends(T)[2].mode, 'queue');
  }

  // -------------------------------------------------------------------------
  console.log('\nA failed send:');
  {
    const T = load();
    await open(T, [
      user('u1', 'turn:a', 'Show the queue.'), started('turn:a'),
      showCall('toolu_1', 'turn:a', 'completed'), component('toolu_1', 'turn:a', queueSpec()), completed('turn:a'),
    ]);
    T.server.send = () => { throw new Error('runner offline'); };
    click(T, buttonNamed(cards(T)[0], 'Hold'));
    await settle();
    T.flushFrames();
    const hold = buttonsOf(cards(T)[0]).find((b) => b.dataset.slot === 'row:pr-201:0');
    check('gives the button back', hold.textContent === 'Hold' && !hold.disabled);
    eq('and says why under the composer', T.$('agent-send-error').textContent, 'Couldn’t send: runner offline');
    T.server.send = () => ({ sent: true, route: 'sdk' });
    click(T, hold);
    await settle();
    eq('a second try sends', sends(T).length, 2);
    eq('and clears the error', T.$('agent-send-error').hidden, true);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe golden fixture, replayed:');
  {
    const T = load();
    const golden = JSON.parse(fs.readFileSync(path.join(__dirname,
      '../../CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/component.json'), 'utf8'));
    await open(T, golden.map((e, i) => Object.assign({}, e, { session_seq: i + 1 })));
    eq('one card: the newest of the key', cards(T).map((c) => c.dataset.itemId), ['item:claude:toolu_01ShowQueue3#component']);
    eq('the first is "Updated below"', stubs(T).map((s) => s.dataset.itemId), ['item:claude:toolu_01ShowQueue1#component']);
    eq('no row for a call that showed one', ['toolu_01ShowQueue1', 'toolu_01ShowQueue3']
      .map((id) => T.log().querySelector('[data-item-id="item:claude:' + id + '"]')), [null, null]);
    check('the refused call is in turn one\'s fold', !!T.log().querySelector('.agent-fold [data-item-id="item:claude:toolu_01ShowWeb2"]'));
    const bubbles = [...T.log().querySelectorAll('.agent-user')];
    eq('the second message came from the first card\'s Hold', bubbles.map((b) => {
      const tag = b.querySelector('.agent-msg-from');
      return tag ? tag.textContent : null;
    }), [null, 'from CI queue: acme/api']);
    const card = cards(T)[0];
    eq('the newer card\'s rows', [...card.querySelectorAll('.agent-component-row')].map((r) =>
      [r.querySelector('.agent-component-chip').textContent, buttonsOf(r).map((b) => b.textContent)]),
    [['Running', ['Hold']], ['Info', ['Release']], ['Warning', []]]);
    check('and its buttons are live: the Hold was sent before it', buttonsOf(card).every((b) => !b.disabled));
  }

  // -------------------------------------------------------------------------
  console.log('\nPhone layout and isolation:');
  {
    const both = CSS.slice(CSS.indexOf('/* ---- Components (crow#1638'));
    const touch = both.slice(both.indexOf('@media (max-width: 720px), (pointer: coarse)'));
    check('phone: a component\'s buttons are at least 44 px', /\.agent-component-btn \{ min-height: 44px;/.test(touch));
    const narrow = both.slice(both.indexOf('@media (max-width: 720px) {'));
    check('phone: a row\'s buttons wrap under its text', /\.agent-component-row-main \{ flex-basis: 100%; \}/.test(narrow));
    check('rows and buttons wrap', /\.agent-component-row \{[^}]*flex-wrap: wrap/.test(CSS)
      && /\.agent-component-actions \{[^}]*flex-wrap: wrap/.test(CSS));
    check('long text breaks instead of widening the log', /\.agent-component \{[^}]*overflow-wrap: anywhere/.test(CSS));
    const T = load({ coarse: true });
    await open(T, [
      user('u1', 'turn:a', 'Show the queue.'), started('turn:a'),
      showCall('toolu_1', 'turn:a', 'completed'), component('toolu_1', 'turn:a', queueSpec()), completed('turn:a'),
    ]);
    const stop = buttonNamed(cards(T)[0], 'Stop the queue');
    stop.dispatchEvent(new T.window.Event('click', { bubbles: true }));
    await settle();
    eq('a tap (a plain click event) sends', sends(T).map((p) => p.text), ['Stop the CI queue.']);
    const source = fs.readFileSync(path.join(WEB, 'agent-components.js'), 'utf8');
    check('agent-components.js never writes markup', !/innerHTML|outerHTML|insertAdjacentHTML|document\.write/.test(source));
    const chat = fs.readFileSync(path.join(WEB, 'chat.js'), 'utf8');
    const chatFns = [...chat.matchAll(/^(?:async\s+)?function\s+([A-Za-z0-9_$]+)\s*\(/gm)].map((m) => m[1]);
    const used = chatFns.filter((name) => new RegExp('\\b' + name.replace(/\$/g, '\\$') + '\\s*\\(').test(source));
    eq('agent-components.js calls none of chat.js\'s functions', used, []);
    const index = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');
    check('index.html loads it after agent-composer.js', index.indexOf('/agent-components.js') > index.indexOf('/agent-composer.js'));
  }

  console.log(failed ? '\n' + failed + ' failed' : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
