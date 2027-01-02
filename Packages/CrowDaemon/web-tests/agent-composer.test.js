const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1631: the SDK session view's composer controls (agent-composer.js),
// run with the real client scripts under jsdom, a fake `subscribeAgentEvents`
// and a stubbed rpc and fetch. Checks:
//   - Stop → Stopping… (a timer; a repeat click within 500 ms does nothing) →
//     unresponsive at 20 s ("Agent not responding to Stop") → Force stop →
//     "Force stopping..."; the turn ends only when the runtime reports it;
//     crowd's `agent_runner.stop` alone shows the banner too;
//   - Send steers while a turn runs ("Steer message", "Click to steer,
//     ⌘-click to queue"); ⌘-click and ⌘+Enter queue; a pending request
//     makes Send queue; idle, Send starts a turn; every send has a command id;
//   - the queue from `agent_queue`: "Queued message N of M, not sent", Send
//     now, Edit in the composer (text and files back), Remove from queue,
//     "Queue paused" with Send next, nothing for an empty paused queue, and
//     none of it in a subagent's thread;
//   - pickers: the effort list follows the model, Auto hides for a model
//     without it, a change goes through set-agent-options, Default model and
//     Default effort send `default` (Claude Code's own `default` row is the
//     only Default when it has one), crowd's note on a dropped effort shows,
//     the options reload once Claude Code reports its model;
//   - the model switcher (agent-model-picker.js): its button's label, search,
//     Show more, keys, stars, another agent's handoff tab, Ultracode as
//     Claude Code reports it, and what closes it;
//   - dictation: the words, what waits for them, one microphone at a time, and
//     every way out of the box letting go of it at once;
//   - images: a pasted image uploads over /artifacts and shows a thumbnail
//     with a remove button; Send carries its name; the user bubble shows it;
//   - the context meter: "used / max", tones at 79 %, 80 % and 90 %, the
//     numbers on hover and tap;
//   - a live approval (agent-requests.js) owns Send: its label, decline
//     feedback even on ⌘-click, attachments refused through
//     `agentComposerAttachments`, and Steer back once it is answered;
//   - the `/` menu (agent-slash.js, crow#1684): it opens on a leading `/`
//     only, reads `list-chat-commands` once for the session, keeps only the
//     built-ins the SDK runs, filters, moves with ↑/↓, picks with Enter, Tab,
//     a click or a tap (inserting `/name ` and keeping what follows), closes
//     on Esc without the key going further, doesn't send on Enter while open,
//     stays closed when the list fails or isn't supported, in an approval,
//     and after a send; a session switch reads the new session's list;
//   - Stop on a parent whose children are working (crow#1831): the parent stops at once, then "Also stop
//     its N children?" with Stop all (the same interrupt again with
//     `with_children`) and Only this one (nothing more); no question
//     with no child working, on a repeat Stop, or for a session
//     that only records its parent (`notify_parent` null);
//   - typing (`warm-agent`): the second typed key says so, once a minute for
//     each session; a stray key, a draft, a paste, dictation, autofill, the
//     page's own edits, a `/` command being picked, an answer and a running
//     turn say nothing, and a failure shows nothing;
//   - isolation: agent-composer.js and agent-slash.js call none of chat.js's
//     functions.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  selectBoard: (key) => selectBoard(key),
  agentOpenThread: (id) => agentOpenThread(id),
  clearPageDataOnExpiry: () => clearPageDataOnExpiry(),
  agentDrafts, agentQuestionDrafts,
  agentQuestionStep: (n) => agentQuestionStep(n),
  inboxCard: (e) => inboxCard(e),
  dictationStart: (d) => dictationStart(d),
  newBoxRecordStart: (d) => newBoxRecordStart(d),
  held: (id) => agentComposerFor(id),
  get newDraft() { return quickSpawnDraft; },
  sendAgentMessage: (o) => sendAgentMessage(o),
  agentComposerRender: () => agentComposerRender(),
  agentPickerIcon: (kind) => agentPickerIcon(kind),
  agentComposerOnSessions: () => agentComposerOnSessions(),
  agentComposerTokens: (n) => agentComposerTokens(n),
  agentComposerMeterTone: (u, m) => agentComposerMeterTone(u, m),
  agentComposerStopPhase: (s, n) => agentComposerStopPhase(s, n),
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
  const media = { coarse: !!o.coarse };
  window.matchMedia = (q) => ({ matches: /coarse/.test(q) ? media.coarse : false, addListener() {}, addEventListener() {} });
  window.HTMLElement.prototype.scrollIntoView = function () {};
  Object.defineProperty(window.navigator, 'platform', { value: 'MacIntel', configurable: true });

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  T.setNow = (ms) => vm.runInContext('Date.now = () => ' + ms, ctx);
  T.setNow(BASE);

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
  T.uploads = [];
  window.fetch = async (url, init) => {
    // The page's own reads (skins) aren't uploads.
    if (!init || init.method !== 'POST') return { ok: false, status: 404, json: async () => ({}) };
    T.uploads.push({ url, init });
    const name = decodeURIComponent((init && init.headers && init.headers['X-Filename']) || 'file');
    return { ok: true, status: 200, json: async () => ({ name, path: '/tmp/crow/artifacts/' + SDK_ID + '/' + name, url: '/artifacts/' + SDK_ID + '/' + name }) };
  };
  T.sessions = T.server.sessions;
  T.sessionsLoaded = true;
  T.called = (m) => T.calls.filter((c) => c.method === m);
  T.row = () => T.sessions.find((s) => s.id === SDK_ID);
  T.$ = (id) => T.doc.getElementById(id);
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
function live(stream, e) {
  stream.awaiting = false;
  if (e.type === 'item.upserted') stream.items.set(e.payload.item_id, e.payload);
  stream.handlers.onEvent(e, stream);
}
let seq = 0;
const at = (ms) => new Date(BASE + ms).toISOString();
const started = (turn, ms) => ({ type: 'turn.started', session_seq: ++seq, at: at(ms || 0), payload: { turn_id: turn, status: 'running' } });
const completed = (turn, ms, status) => ({ type: 'turn.completed', session_seq: ++seq, at: at(ms || 0), payload: { turn_id: turn, status: status || 'completed' } });
const usage = (used, window) => ({ type: 'usage.updated', session_seq: ++seq, payload: { context: { used_tokens: used, window_tokens: window } } });

async function open(T, events) {
  await T.selectSession(SDK_ID);
  await settle();
  const stream = T.streams[T.streams.length - 1];
  replay(stream, events || []);
  T.flushFrames();
  await settle();
  return stream;
}
function type(T, text) {
  const input = T.$('agent-input');
  input.value = text;
  input.dispatchEvent(new T.window.Event('input'));
  return input;
}
function click(T, node, init) {
  node.dispatchEvent(new T.window.MouseEvent('click', Object.assign({ bubbles: true, cancelable: true }, init || {})));
}
const lastSend = (T) => { const s = T.called('send'); return s.length ? s[s.length - 1].params : null; };

(async () => {
  // -------------------------------------------------------------------------
  console.log('Stop, Stopping, unresponsive and Force stop:');
  {
    const T = load();
    const stream = await open(T, [started('turn:a', 0)]);
    const stop = T.$('agent-stop');
    const send = T.$('agent-send');
    check('a running turn shows Stop', !stop.hidden && stop.getAttribute('aria-label') === 'Stop' && !!stop.querySelector('svg') && !stop.textContent);
    check('and Stop stands where Send was while the box is empty', send.hidden);
    click(T, stop);
    await settle();
    eq('Stop interrupts', T.called('interrupt').length, 1);
    const first = T.called('interrupt')[0].params;
    check('with a command id, not forced', UUID.test(first.command_id) && !first.force && first.session_id === SDK_ID);
    check('Stop shows Stopping… with a seconds timer',
      T.$('agent-stop').textContent.startsWith('Stopping…') && !!T.$('agent-stop').querySelector('[data-since]'));
    click(T, T.$('agent-stop'));
    await settle();
    eq('a repeat click within 500 ms of the stop landing does nothing', T.called('interrupt').length, 1);
    T.setNow(BASE + 600);
    click(T, T.$('agent-stop'));
    await settle();
    eq('a click after that asks again', T.called('interrupt').length, 2);
    T.setNow(BASE + 10500);
    T.agentComposerRender();
    check('at 10 s (the runner closes the query) it is still Stopping…', T.$('agent-stop-banner').hidden
      && T.$('agent-stop').textContent.startsWith('Stopping…'));
    T.setNow(BASE + 20500);
    T.agentComposerRender();
    const banner = T.$('agent-stop-banner');
    check('at 20 s the Stop is unresponsive', !banner.hidden);
    check('"Agent not responding to Stop"', banner.textContent.includes('Agent not responding to Stop'));
    check('"It may be short on memory. Force stop kills its processes."',
      banner.textContent.includes('It may be short on memory. Force stop kills its processes.'));
    eq('with a Force stop button', T.$('agent-force-stop').textContent, 'Force stop');
    click(T, T.$('agent-force-stop'));
    await settle();
    const forced = T.called('interrupt').filter((c) => c.params.force);
    eq('Force stop goes as interrupt --force', forced.length, 1);
    check('with its own command id', UUID.test(forced[0].params.command_id) && forced[0].params.command_id !== first.command_id);
    eq('it reads Force stopping...', T.$('agent-force-stop').textContent, 'Force stopping...');
    check('and can\'t be pressed twice', T.$('agent-force-stop').disabled);
    click(T, T.$('agent-force-stop'));
    await settle();
    eq('a second press does nothing', T.called('interrupt').filter((c) => c.params.force).length, 1);
    check('the turn hasn\'t ended in the log: Stop is still up', !T.$('agent-stop').hidden);
    live(stream, completed('turn:a', 30000, 'interrupted'));
    T.flushFrames();
    check('the runtime ends the turn: the banner goes', T.$('agent-stop-banner').hidden);
    check('Stop goes', T.$('agent-stop').hidden);
    check('Send is back', !T.$('agent-send').hidden);
  }
  {
    const T = load({ row: { agent_runner: { state: 'running', connected: true, runner_id: 'r1', turn_state: 'running',
      pending_requests: [], stop: { phase: 'unresponsive', requested_at: at(-25000) } } } });
    await open(T, []);
    check('crowd\'s agent_runner.stop alone shows the banner (another browser stopped it)', !T.$('agent-stop-banner').hidden);
    check('and Stopping…', T.$('agent-stop').textContent.startsWith('Stopping…'));
    eq('the phase helper agrees with crowd: stopping', T.agentComposerStopPhase({ requested_at: at(0) }, BASE + 9999), 'stopping');
    eq('closing from 10 s', T.agentComposerStopPhase({ requested_at: at(0) }, BASE + 10000), 'closing');
    eq('unresponsive from 20 s', T.agentComposerStopPhase({ requested_at: at(0) }, BASE + 20000), 'unresponsive');
    eq('force_stopping once forced', T.agentComposerStopPhase({ requested_at: at(0), force_requested_at: at(1) }, BASE), 'force_stopping');
  }

  // -------------------------------------------------------------------------
  console.log('\nStop on a parent with working children (crow#1831):');
  {
    const child = (id, name, extra) => Object.assign({ id, name, status: 'active', kind: 'work',
      agent_kind: 'claude-code', agent_runtime: 'sdk', parent_session_id: SDK_ID, notify_parent: true,
      agent_runner: { state: 'running', connected: true, runner_id: 'r-' + id, turn_state: 'running', pending_requests: [] },
      agent_queue: { paused: false, pause_reason: null, entries: [] } }, extra || {});
    const family = () => [
      child('c1', 'api-retry-backoff'),
      child('c2', 'infra-terraform'),
      child('c3', 'idle-one', { agent_runner: { state: 'running', connected: true, runner_id: 'r3', turn_state: 'idle', pending_requests: [] } }),
      child('c4', 'done-one', { status: 'completed' }),
      child('c5', 'in-a-terminal', { agent_runtime: 'terminal', agent_runner: null }),
      child('c6', 'not-mine', { parent_session_id: 'someone-else' }),
      // A session that only records its parent: not a spawn-child child.
      child('c7', 'lineage-only', { notify_parent: null }),
      // A spawn-child child with notices off still counts.
      child('c8', 'quiet-child', { notify_parent: false }),
    ];
    const dialog = (T) => T.doc.querySelector('.modal-dialog-backdrop');
    const button = (T, label) => [...T.doc.querySelectorAll('.modal-dialog-backdrop button')]
      .find((b) => b.textContent === label);
    const setUp = async () => {
      const T = load();
      T.server.sessions.push(...family());
      await open(T, [started('turn:a', 0)]);
      click(T, T.$('agent-stop'));
      await settle();
      return T;
    };

    {
      const T = await setUp();
      eq('the parent stops at once, before any question', T.called('interrupt').length, 1);
      const first = T.called('interrupt')[0].params;
      check('as a plain Stop', first.session_id === SDK_ID && !first.with_children && !first.force);
      const d = dialog(T);
      check('then it asks', !!d);
      eq('"Also stop its 3 children?": the spawn-child SDK children whose turn runs, nobody else\'s',
        d && d.querySelector('.text-prompt-title').textContent, 'Also stop its 3 children?');
      check('naming them, and not a lineage-only session',
        !!d && d.textContent.includes('Still working: api-retry-backoff, infra-terraform, quiet-child.'));
      check('with Stop all and Only this one', !!button(T, 'Stop all') && !!button(T, 'Only this one'));
      T.server.interrupt = () => ({ outcome: 'interrupted', children: [
        { session_id: 'c1', name: 'api-retry-backoff', outcome: 'interrupted' },
        { session_id: 'c2', name: 'infra-terraform', outcome: 'error', error: 'the runner is gone' }] });
      click(T, button(T, 'Stop all'));
      await settle();
      eq('Stop all asks once more', T.called('interrupt').length, 2);
      const again = T.called('interrupt')[1].params;
      check('with with_children, for the parent, under the first stop\'s command id',
        again.with_children === true && again.session_id === SDK_ID && again.command_id === first.command_id);
      check('the dialog goes', !dialog(T));
      eq('a child that didn\'t stop is said', T.agentView && T.agentView.sendError,
        'Couldn’t stop infra-terraform: the runner is gone');
      T.setNow(BASE + 600);
      click(T, T.$('agent-stop'));
      await settle();
      check('a repeat Stop asks nothing', !dialog(T) && T.called('interrupt').length === 3
        && !T.called('interrupt')[2].params.with_children);
    }
    {
      const T = await setUp();
      click(T, button(T, 'Only this one'));
      await settle();
      eq('Only this one: the parent alone', T.called('interrupt').length, 1);
      check('and the dialog goes', !dialog(T));
    }
    {
      const T = load();
      T.server.sessions.push(child('c9', 'only-child'));
      await open(T, [started('turn:a', 0)]);
      click(T, T.$('agent-stop'));
      await settle();
      eq('one child: "Also stop its 1 child?"', dialog(T) && dialog(T).querySelector('.text-prompt-title').textContent,
        'Also stop its 1 child?');
    }
    {
      const T = load();
      T.server.sessions.push(child('c10', 'resting', { agent_runner: { state: 'stopped', connected: false, turn_state: 'idle', pending_requests: [] } }));
      await open(T, [started('turn:a', 0)]);
      click(T, T.$('agent-stop'));
      await settle();
      check('no child working: no question', !dialog(T) && T.called('interrupt').length === 1);
    }
    {
      const T = load();
      T.server.sessions.push(child('c11', 'started-by-start-work', { notify_parent: null }));
      await open(T, [started('turn:a', 0)]);
      click(T, T.$('agent-stop'));
      await settle();
      check('only a lineage-only session working: no question', !dialog(T) && T.called('interrupt').length === 1);
    }
  }

  // -------------------------------------------------------------------------
  console.log('\nSteer, or ⌘-click to queue:');
  {
    const T = load();
    const stream = await open(T, []);
    const send = T.$('agent-send');
    type(T, 'hello');
    eq('idle: Send message', send.getAttribute('aria-label'), 'Send message');
    click(T, send);
    await settle();
    check('idle: Send starts a turn (no mode)', lastSend(T).mode === undefined && lastSend(T).text === 'hello');
    check('with a command id', UUID.test(lastSend(T).command_id));

    live(stream, started('turn:b', 0));
    T.flushFrames();
    type(T, 'look at the tests too');
    eq('running: Steer message', send.getAttribute('aria-label'), 'Steer message');
    eq('labelled Steer', send.getAttribute('aria-label'), 'Steer message');
    eq('tooltip', send.title, 'Click to steer, ⌘-click to queue');
    check('Stop is still there beside it', !T.$('agent-stop').hidden && !send.hidden);
    click(T, send);
    await settle();
    eq('a click steers', lastSend(T).mode, 'steer');
    const steerID = lastSend(T).command_id;
    type(T, 'then the docs');
    click(T, send, { metaKey: true });
    await settle();
    eq('⌘-click queues', lastSend(T).mode, 'queue');
    check('each send has its own command id', lastSend(T).command_id !== steerID);
    type(T, 'and Ctrl-click');
    click(T, send, { ctrlKey: true });
    await settle();
    eq('Ctrl-click queues', lastSend(T).mode, 'queue');
    const input = type(T, 'and the changelog');
    const e = new T.window.KeyboardEvent('keydown', { key: 'Enter', metaKey: true, bubbles: true, cancelable: true });
    input.dispatchEvent(e);
    await settle();
    eq('⌘+Enter queues', lastSend(T).mode, 'queue');
    eq('and sends once', T.called('send').filter((c) => c.params.text === 'and the changelog').length, 1);

    live(stream, { type: 'request.opened', session_seq: ++seq, payload: { request_id: 'request:claude:a', kind: 'command', status: 'pending' } });
    T.flushFrames();
    type(T, 'can\'t steer now');
    eq('a pending request: Queue message', send.getAttribute('aria-label'), 'Queue message');
    click(T, send);
    await settle();
    eq('and a plain click queues', lastSend(T).mode, 'queue');
    T.server.send = () => ({ sent: true, route: 'sdk', mode: 'queue', queued: true, queue_id: 'q-new', position: 1 });
    type(T, 'shows at once');
    click(T, send);
    await settle();
    check('a queued send shows in the queue at once', [...T.doc.querySelectorAll('.agent-queue-text')]
      .some((n) => n.textContent === 'shows at once'));
  }

  // -------------------------------------------------------------------------
  console.log('\nThe queue:');
  {
    const T = load();
    T.row().agent_queue = { paused: false, pause_reason: null, entries: [
      { id: 'q1', position: 1, text: 'first queued', attachments: [], queued_at: at(0) },
      { id: 'q2', position: 2, text: 'second queued', attachments: ['a.png'], queued_at: at(1) },
    ] };
    T.server['queue-send-now'] = (p) => ({ session_id: SDK_ID, sent: true, sent_id: p.id || 'q1', mode: 'steer', paused: false,
      pause_reason: null, entries: [{ id: 'q1', position: 1, text: 'first queued', attachments: [], queued_at: at(0) }] });
    T.server['queue-remove'] = (p) => ({ session_id: SDK_ID, removed: true, paused: false, pause_reason: null, entries: [],
      entry: { id: p.id, text: p.id === 'q1' ? 'first queued' : 'x', attachments: p.id === 'q1' ? ['a.png'] : [] } });
    await open(T, [started('turn:c', 0)]);
    eq('each entry says where it is and that it isn\'t sent', [...T.doc.querySelectorAll('.agent-queue-label')].map((n) => n.textContent),
      ['Queued message 1 of 2, not sent', 'Queued message 2 of 2, not sent']);
    const entry = (id) => T.doc.querySelector('.agent-queue-entry[data-queue-id="' + id + '"]');
    eq('with Send now, Edit in the composer and Remove from queue',
      [...entry('q2').querySelectorAll('button')].map((b) => b.textContent),
      ['Send now', 'Edit in the composer', 'Remove from queue']);
    click(T, entry('q2').querySelector('.agent-queue-send-now'));
    await settle();
    const sendNow = T.called('queue-send-now')[0].params;
    check('Send now sends that entry', sendNow.id === 'q2' && sendNow.session_id === SDK_ID && UUID.test(sendNow.command_id));
    eq('the queue follows crowd\'s answer', [...T.doc.querySelectorAll('.agent-queue-label')].map((n) => n.textContent),
      ['Queued message 1 of 1, not sent']);
    type(T, '');
    click(T, entry('q1').querySelector('.agent-queue-edit'));
    await settle();
    eq('Edit takes it out of the queue', T.called('queue-remove')[0].params.id, 'q1');
    eq('and puts its text in the composer', T.$('agent-input').value, 'first queued');
    check('and its files in the tray', [...T.doc.querySelectorAll('.agent-attachment img')]
      .some((i) => i.getAttribute('src') === '/artifacts/sess-sdk/a.png'));
    check('the queue is empty and hidden', T.$('agent-queue').hidden);

    T.row().agent_queue = { paused: false, pause_reason: null, entries: [{ id: 'q3', position: 1, text: 'drop me', attachments: [], queued_at: at(2) }] };
    T.agentComposerRender();
    click(T, entry('q3').querySelector('.agent-queue-remove'));
    await settle();
    eq('Remove from queue removes it', T.called('queue-remove')[1].params.id, 'q3');
    eq('without touching the composer', T.$('agent-input').value, 'first queued');

    T.row().agent_queue = { paused: true, pause_reason: 'stopped', entries: [{ id: 'q4', position: 1, text: 'after the stop', attachments: [], queued_at: at(3) }] };
    T.agentComposerRender();
    const paused = T.doc.querySelector('.agent-queue-paused');
    check('after a Stop: Queue paused', !!paused && paused.textContent.includes('Queue paused'));
    const next = paused.querySelector('.agent-queue-send-next');
    eq('with Send next', next && next.textContent, 'Send next');
    click(T, next);
    await settle();
    const sendNext = T.called('queue-send-now')[1].params;
    check('Send next sends the head (no id)', sendNext.id === undefined && UUID.test(sendNext.command_id));
    T.row().agent_queue = { paused: true, pause_reason: 'stopped', entries: [] };
    T.agentComposerRender();
    check('a paused queue with nothing in it shows nothing', T.$('agent-queue').hidden
      && !T.doc.querySelector('.agent-queue-paused'));

    // A subagent's thread (crow#1629) has no composer: the queue is hidden
    // there, so Edit in the composer can't put text into a hidden box.
    T.row().agent_queue = { paused: false, pause_reason: null, entries: [{ id: 'q9', position: 1, text: 'later', attachments: [], queued_at: at(4) }] };
    T.agentComposerRender();
    const view = T.$('agent-view');
    const shown = (id) => T.window.getComputedStyle(T.$(id)).display !== 'none';
    check('in the main thread the queue shows', shown('agent-queue'));
    view.classList.add('thread-open');
    check('in a subagent\'s thread the queue is hidden', !shown('agent-queue'));
    // The others, shown as they would be (not [hidden]): hidden in a thread
    // only.
    const others = ['agent-stop-banner', 'agent-attachments', 'agent-pickers'];
    const was = others.map((id) => T.$(id).hidden);
    others.forEach((id) => { T.$(id).hidden = false; });
    check('and so are the stop banner, the tray and the pickers', others.every((id) => !shown(id)));
    view.classList.remove('thread-open');
    check('which show in the main thread', others.every((id) => shown(id)));
    others.forEach((id, i) => { T.$(id).hidden = was[i]; });
  }

  // -------------------------------------------------------------------------
  console.log('\nAgent icons:');
  {
    const T = load();
    const icon = (kind) => T.agentPickerIcon(kind);
    const kinds = fs.readFileSync(path.join(__dirname, '../../CrowCore/Sources/CrowCore/Agent/AgentKind.swift'), 'utf8')
      .match(/AgentKind\(rawValue: "[^"]+"\)/g).map((m) => /"([^"]+)"/.exec(m)[1]);
    const drawn = kinds.map((k) => (icon(k).querySelector('svg') || {}).innerHTML);
    check('every agent kind Crow knows has a drawing', kinds.length >= 7 && drawn.every(Boolean));
    eq('each its own', new Set(drawn).size, kinds.length);
    check('an unknown kind keeps its letter', !icon('zed').querySelector('svg') && icon('zed').textContent === 'Z');
  }

  // -------------------------------------------------------------------------
  console.log('\nTyping to a parked agent:');
  {
    // What a browser sends for a typed key, and for text put in another way.
    const edit = (T, text, inputType) => {
      const input = T.$('agent-input');
      input.value = text;
      input.dispatchEvent(new T.window.InputEvent('input', { bubbles: true, inputType }));
    };
    const keys = (T, text, inputType) => { for (const c of text) edit(T, T.$('agent-input').value + c, inputType || 'insertText'); };
    const said = (T) => T.called('warm-agent').length;

    let T = load();
    await open(T, []);
    eq('opening the view says nothing', said(T), 0);
    keys(T, 'h');
    eq('nor does one stray key', said(T), 0);
    edit(T, '', 'deleteContentBackward');
    keys(T, 'x');
    eq('nor a second one after the box was emptied', said(T), 0);
    keys(T, 'y');
    eq('the second typed key does', T.called('warm-agent').map((c) => c.params), [{ session_id: SDK_ID }]);
    keys(T, ' and more');
    eq('once', said(T), 1);
    T.setNow(BASE + 59000);
    keys(T, 'a');
    eq('not again within a minute', said(T), 1);
    T.setNow(BASE + 61000);
    keys(T, 'b');
    eq('typing on says it again after one', said(T), 2);
    eq('and sends nothing', T.called('send').length, 0);

    T = load();
    await open(T, []);
    keys(T, 'h  ');
    eq('spaces after one letter say nothing', said(T), 0);

    T = load();
    await open(T, []);
    keys(T, 'hi', 'insertCompositionText');
    eq('an input method\'s keys count', said(T), 1);

    for (const [name, inputType] of [['a paste', 'insertFromPaste'], ['a drop', 'insertFromDrop'],
      ['autofill', 'insertReplacementText'], ['the system\'s dictation', 'insertDictationResult'], ['undo', 'historyUndo'], ['text with no type', '']]) {
      T = load();
      await open(T, []);
      edit(T, 'fix', inputType);
      edit(T, 'fix i', inputType);
      edit(T, 'fix it', inputType);
      eq(name + ' says nothing', said(T), 0);
      keys(T, '!');
      eq('  nor with one key after it', said(T), 0);
      keys(T, '!');
      eq('  but with two', said(T), 1);
    }

    T = load();
    await open(T, []);
    edit(T, 'fix the', 'insertText');
    edit(T, 'fix the build', 'insertText');
    eq('whole words at once say nothing', said(T), 0);
    type(T, 'put here by the page');
    type(T, 'put here by the page.');
    eq('nor does an edit the page makes', said(T), 0);

    T = load();
    T.agentDrafts.set(SDK_ID, 'a draft from before');
    await open(T, []);
    eq('a restored draft fills the box', T.$('agent-input').value, 'a draft from before');
    eq('and says nothing', said(T), 0);
    keys(T, '.');
    eq('nor does one key added to it', said(T), 0);
    keys(T, '.');
    eq('two do', said(T), 1);

    T = load();
    await open(T, []);
    keys(T, '/compact');
    eq('a / command being picked says nothing', said(T), 0);
    keys(T, ' k');
    eq('its argument does', said(T), 1);

    T = load();
    const stream = await open(T, [started('turn:w', 0)]);
    keys(T, 'hello');
    eq('a running turn has its agent up: nothing is said', said(T), 0);
    live(stream, completed('turn:w', 10));
    keys(T, '!');
    eq('after it, the next key says it', said(T), 1);

    T = load();
    await open(T, []);
    T.agentView.composerMode = 'question';
    keys(T, 'hello');
    eq('an answer to a question says nothing', said(T), 0);

    T = load({ row: {} });
    T.server.sessions.push(Object.assign(sdkRow(), { id: 'sess-two', name: 'sdk-two' }));
    await open(T, []);
    keys(T, 'a');
    await T.selectSession('sess-two');
    await settle();
    keys(T, 'b');
    eq('one key in each of two sessions says nothing', said(T), 0);
    keys(T, 'c');
    eq('two in one say it for that one', T.called('warm-agent').map((c) => c.params.session_id), ['sess-two']);
    await T.selectSession(SDK_ID);
    await settle();
    keys(T, 'bc');
    eq('and each has its own minute', T.called('warm-agent').map((c) => c.params.session_id), ['sess-two', SDK_ID]);

    T = load();
    T.server['warm-agent'] = () => { throw new Error('unknown method'); };
    await open(T, []);
    const before = T.doc.body.textContent;
    keys(T, 'hi');
    await settle();
    eq('a crowd that doesn\'t know it is asked once', said(T), 1);
    check('and nothing shows', T.doc.body.textContent === before);
    T.sendAgentMessage();
    await settle();
    eq('and the message goes as it does without it', lastSend(T) && lastSend(T).text, 'hi');
    T.setNow(BASE + 70000);
    keys(T, 'n');
    eq('after a send, one key says nothing again', said(T), 1);
    keys(T, 'o');
    eq('two do', said(T), 2);
  }

  // -------------------------------------------------------------------------
  console.log('\nPickers:');
  // The model switcher's rows, by its old pickers' names.
  const LIST = { 'agent-model': '.agent-model-row', 'agent-effort': '.agent-effort-row' };
  const rowsOf = (T, id) => [...T.doc.querySelectorAll(LIST[id] || '#' + id + ' option')];
  const labelsOf = (T, id) => rowsOf(T, id).map((n) => (n.querySelector('.agent-model-name, span:not([aria-hidden])') || n).textContent);
  const valuesOf = (T, id) => rowsOf(T, id).map((n) => (LIST[id] ? n.dataset.value : n.value));
  const chosenOf = (T, id) => { const n = rowsOf(T, id).find((x) => x.getAttribute('aria-pressed') === 'true'); return n ? n.dataset.value : null; };
  const pick = async (T, id, value) => { click(T, rowsOf(T, id).find((n) => n.dataset.value === value)); await settle(); };
  const setMode = async (T, value) => {
    T.$('agent-mode').value = value;
    T.$('agent-mode').dispatchEvent(new T.window.Event('change'));
    await settle();
  };
  const openMenu = async (T) => { click(T, T.$('agent-options')); await settle(); };
  const labels3 = (T) => labelsOf(T, 'agent-model');
  {
    const T = load();
    const modes = [
      { value: 'default', label: 'Supervised', description: 'Ask before commands and file changes.' },
      { value: 'acceptEdits', label: 'Auto-accept edits', description: 'Auto-approve edits, ask before other actions.' },
      { value: 'auto', label: 'Auto', description: 'Approves routine actions automatically and asks before riskier ones.' },
    ];
    T.server['get-agent-options'] = () => ({
      session_id: SDK_ID, model: 'opus', model_display_name: 'Opus', effort: 'high',
      effort_levels: ['low', 'medium', 'high', 'max'], permission_mode: 'default', permission_mode_label: 'Supervised',
      permission_modes: modes, catalog: 'live', context_window: 1000000,
      models: [
        { value: 'opus', display_name: 'Opus', description: 'Most capable', supported_effort_levels: ['low', 'medium', 'high', 'max'], supports_auto_mode: true },
        { value: 'haiku', display_name: 'Haiku', description: 'Fastest', supported_effort_levels: [], supports_auto_mode: false },
      ],
    });
    // What crowd keeps: `default` is none, and a new model without the
    // effort drops it, with a note.
    const kept = { model: 'opus', effort: 'high' };
    const dropped = 'Effort is back to the default: Haiku takes no effort level.';
    T.server['set-agent-options'] = (p) => {
      let note;
      if (p.model) {
        kept.model = p.model === 'default' ? null : p.model;
        if (kept.model === 'haiku' && kept.effort) { kept.effort = null; note = dropped; }
      }
      if (p.effort) kept.effort = p.effort === 'default' ? null : p.effort;
      return Object.assign({ session_id: SDK_ID, model: kept.model, effort: kept.effort,
        permission_mode: p.permission_mode || 'default', applied: p.permission_mode ? 'after_turn' : 'now' },
      note ? { note } : {});
    };
    await open(T, []);
    check('opening the view starts no agent', T.called('warm-agent').length === 0);
    check('options come from get-agent-options', T.called('get-agent-options').length === 1);
    T.agentComposerOnSessions();
    await settle();
    check('an unchanged row reads nothing again', T.called('get-agent-options').length === 1);
    // Claude Code reports its model once it runs: crowd can read its list now.
    const runner = T.row().agent_runner;
    T.row().agent_runner = Object.assign({}, runner, { model: 'claude-opus-5-5' });
    T.agentComposerOnSessions();
    await settle();
    check('Claude Code starting reads the options again', T.called('get-agent-options').length === 2);
    T.row().agent_runner = runner;
    T.agentComposerOnSessions();
    await settle();
    const values = (id) => valuesOf(T, id);
    const labels = (id) => labelsOf(T, id);
    check('closed, the menu is hidden', T.$('agent-pickers').hidden);
    eq('and its button names the model and effort', T.$('agent-options').textContent, 'Opus High');
    await openMenu(T);
    eq('models by display name, after Default', labels('agent-model'), ['Default model', 'Opus', 'Haiku']);
    eq('the session\'s model chosen', chosenOf(T, 'agent-model'), 'opus');
    eq('effort: Default, then the model\'s levels only', values('agent-effort'), ['', 'low', 'medium', 'high', 'max']);
    eq('effort chosen', chosenOf(T, 'agent-effort'), 'high');
    eq('modes: Supervised, Auto-accept edits, Auto', labels('agent-mode'), ['Supervised', 'Auto-accept edits', 'Auto']);
    eq('the mode\'s description', T.$('agent-mode').title, 'Ask before commands and file changes.');

    await pick(T, 'agent-model', 'haiku');
    const set = T.called('set-agent-options')[0].params;
    check('a model change goes through set-agent-options', set.model === 'haiku' && UUID.test(set.command_id) && set.session_id === SDK_ID);
    check('a model without effort levels hides the effort picker', !rowsOf(T, 'agent-effort').length);
    eq('and one without Auto hides Auto', values('agent-mode'), ['default', 'acceptEdits']);
    check('crowd\'s note on the effort it dropped shows', (T.$('agent-pickers').textContent || '').includes(dropped));

    await setMode(T, 'acceptEdits');
    eq('a mode change', T.called('set-agent-options')[1].params.permission_mode, 'acceptEdits');
    check('applied after the turn: says so', (T.$('agent-pickers').textContent || '').includes('Applies when this turn ends.'));

    await pick(T, 'agent-model', 'opus');
    eq('back on a model with Auto, Auto is offered again', values('agent-mode'), ['default', 'acceptEdits', 'auto']);
    const unchecked = 'Saved without checking: this session\'s Claude Code isn\'t running, so the models, effort levels and modes it offers aren\'t known yet.';
    const plain = T.server['set-agent-options'];
    T.server['set-agent-options'] = (p) => Object.assign(plain(p), { checked: false, warning: unchecked });
    await pick(T, 'agent-effort', 'low');
    check('a change saved unchecked says so', (T.$('agent-pickers').textContent || '').includes(unchecked));
    T.server['set-agent-options'] = plain;
    check('and its effort levels', values('agent-effort').includes('max'));

    // Default puts each back: `default` goes to crowd.
    await pick(T, 'agent-effort', '');
    eq('Default effort sends effort default', T.called('set-agent-options').at(-1).params.effort, 'default');
    eq('and shows Default effort', chosenOf(T, 'agent-effort'), '');
    await pick(T, 'agent-model', '');
    eq('Default model sends model default', T.called('set-agent-options').at(-1).params.model, 'default');
    eq('and shows Default model', chosenOf(T, 'agent-model'), '');

    const optionsBtn = T.$('agent-options');
    check('the menu stayed open through every pick', T.$('agent-view').classList.contains('agent-sheet-open')
      && optionsBtn.getAttribute('aria-expanded') === 'true');
    click(T, T.doc.querySelector('.agent-sheet-done'));
    check('Done closes it', !T.$('agent-view').classList.contains('agent-sheet-open') && T.$('agent-pickers').hidden);

    // The mode Claude Code reports shows, even one the picker doesn't offer.
    T.server['get-agent-options'] = () => ({ session_id: SDK_ID, model: null, effort: null, effort_levels: [],
      permission_mode: 'plan', permission_mode_label: 'Plan', permission_modes: modes.slice(0, 2), models: [], catalog: 'none' });
    const T2 = load();
    T2.server['get-agent-options'] = T.server['get-agent-options'];
    await open(T2, []);
    await openMenu(T2);
    eq('a reported mode outside the list shows as chosen', T2.$('agent-mode').value, 'plan');
    check('without catalog the model picker is disabled', rowsOf(T2, 'agent-model')[0].disabled);

    // None chosen, and Claude Code's list names its default: that row is
    // Default, with no second one.
    const T3 = load();
    T3.server['get-agent-options'] = () => ({
      session_id: SDK_ID, model: 'default', model_display_name: 'Default (recommended)', model_default: true,
      effort: null, effort_default: true, effort_levels: ['low', 'high'], permission_mode: 'default',
      permission_modes: modes, catalog: 'live',
      models: [
        { value: 'default', display_name: 'Default (recommended)', supported_effort_levels: ['low', 'high'], supports_auto_mode: true },
        { value: 'opus', display_name: 'Opus', supported_effort_levels: ['low', 'high'], supports_auto_mode: true },
      ],
    });
    await open(T3, []);
    await openMenu(T3);
    eq('Claude Code\'s default row is the only Default', labels3(T3), ['Default (recommended)', 'Opus']);
    eq('and is chosen', chosenOf(T3, 'agent-model'), 'default');
    eq('the default effort is chosen', chosenOf(T3, 'agent-effort'), '');

    // What the default is: crowd names the model and effort in effect.
    const inEffect = (over) => Object.assign({
      session_id: SDK_ID, model: 'claude-opus-5-6', model_display_name: 'Default (recommended)', model_default: true,
      effort: 'high', effort_default: true, effort_levels: ['low', 'high', 'xhigh'], permission_mode: 'default',
      permission_modes: modes, catalog: 'live',
      models: [
        { value: 'default', display_name: 'Default (recommended)', description: 'Opus 5.6 · For complex work', resolved_model: 'claude-opus-5-6', supported_effort_levels: ['low', 'high', 'xhigh'], supports_auto_mode: true },
        { value: 'sonnet', display_name: 'Sonnet', resolved_model: 'claude-sonnet-5-6', supported_effort_levels: ['low', 'high'], supports_auto_mode: true },
      ],
    }, over);
    const T5 = load();
    let answer5 = inEffect();
    T5.server['get-agent-options'] = () => answer5;
    T5.server['set-agent-options'] = (p) => ({ session_id: SDK_ID, model: p.model && p.model !== 'default' ? p.model : null,
      effort: null, permission_mode: 'default', applied: 'after_turn' });
    await open(T5, []);
    await openMenu(T5);
    eq('Default says which model it is', labelsOf(T5, 'agent-model'), ['Default (Opus 5.6)', 'Claude Sonnet 5.6']);
    eq('and stays the choice', chosenOf(T5, 'agent-model'), 'default');
    eq('Default says which effort it is', labelsOf(T5, 'agent-effort'), ['Default (High)', 'Low', 'High', 'Extra High']);
    eq('and stays the choice', chosenOf(T5, 'agent-effort'), '');
    await setMode(T5, 'acceptEdits');
    eq('a mode change keeps the default effort\'s name', labelsOf(T5, 'agent-effort')[0], 'Default (High)');
    await pick(T5, 'agent-model', 'sonnet');
    eq('with another model chosen, Default names none', labelsOf(T5, 'agent-model'), ['Default (recommended)', 'Claude Sonnet 5.6']);
    eq('the old model\'s default effort isn\'t taken for the new one\'s', labelsOf(T5, 'agent-effort')[0], 'Default');
    // Back to the default mid-turn: crowd can't name it until the turn ends.
    await pick(T5, 'agent-model', 'default');
    answer5 = inEffect({ model: null, effort: null });
    T5.row().agent_runner.turn_state = 'running';
    T5.agentComposerOnSessions();
    await settle();
    eq('a default not in effect yet is unnamed', labelsOf(T5, 'agent-model')[0], 'Default (recommended)');
    eq('and keeps its effort picker', labelsOf(T5, 'agent-effort'), ['Default', 'Low', 'High', 'Extra High']);
    answer5 = inEffect();
    T5.row().agent_runner.turn_state = 'idle';
    T5.agentComposerOnSessions();
    await settle();
    eq('the turn\'s end asks again and names it', [labelsOf(T5, 'agent-model')[0], labelsOf(T5, 'agent-effort')[0]],
      ['Default (Opus 5.6)', 'Default (High)']);
    const asked5 = T5.called('get-agent-options').length;
    T5.row().agent_runner.turn_state = 'running';
    T5.agentComposerOnSessions();
    await settle();
    eq('a named default isn\'t asked for on every turn', T5.called('get-agent-options').length, asked5);

    // The operator's settings name another model than the list's default row.
    const T6 = load();
    T6.server['get-agent-options'] = () => inEffect({ model: 'claude-haiku-4-5-20251001[1m]' });
    await open(T6, []);
    await openMenu(T6);
    eq('the model in effect, not the default row\'s', labelsOf(T6, 'agent-model')[0], 'Default (Haiku 4.5 (1M))');
    eq('nor its description', rowsOf(T6, 'agent-model')[0].title, '');

    // Codex: no list of models, but the model and effort it loaded.
    const T7 = load();
    T7.server['get-agent-options'] = () => inEffect({ model: 'gpt-5.5', model_display_name: null, effort: 'medium',
      effort_levels: ['low', 'medium'], models: [], auto_per_model: false });
    await open(T7, []);
    await openMenu(T7);
    eq('Codex: Default says which model it is', labelsOf(T7, 'agent-model'), ['Default (gpt-5.5)']);
    eq('Codex: and which effort', labelsOf(T7, 'agent-effort')[0], 'Default (Medium)');

    // Codex's Auto is its own reviewer (crow#1872): crowd says it doesn't
    // follow the model, so a model without supports_auto_mode keeps it.
    const T4 = load();
    T4.server['get-agent-options'] = () => ({
      session_id: SDK_ID, model: 'gpt-5.5', model_display_name: 'GPT-5.5', effort: null, effort_default: true,
      effort_levels: ['low', 'high'], permission_mode: 'default', permission_mode_label: 'Supervised',
      permission_modes: modes, auto_per_model: false, catalog: 'live',
      models: [
        { value: 'gpt-5.5', display_name: 'GPT-5.5', supported_effort_levels: ['low', 'high'], supports_auto_mode: false },
        { value: 'gpt-5.5-mini', display_name: 'GPT-5.5 mini', supported_effort_levels: ['low'], supports_auto_mode: false },
      ],
    });
    T4.server['set-agent-options'] = (p) => ({ session_id: SDK_ID, model: p.model || 'gpt-5.5', effort: null,
      permission_mode: p.permission_mode || 'default', applied: 'now' });
    await open(T4, []);
    await openMenu(T4);
    const modes4 = () => [...(T4.$('agent-mode') ? T4.$('agent-mode').options : [])].map((o) => o.value);
    eq('Codex: Auto is offered on a model without supports_auto_mode', modes4(), ['default', 'acceptEdits', 'auto']);
    await pick(T4, 'agent-model', 'gpt-5.5-mini');
    eq('Codex: a new model keeps Auto', modes4(), ['default', 'acceptEdits', 'auto']);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe model switcher\'s menu:');
  {
    const T = load();
    const levels = ['low', 'medium', 'high', 'xhigh', 'max'];
    const model = (value, name, resolved) => ({ value, display_name: name, resolved_model: resolved, supported_effort_levels: levels, supports_auto_mode: true });
    const options = {
      session_id: SDK_ID, model: 'opus', model_default: false, effort: 'medium', effort_default: false, effort_levels: levels,
      permission_mode: 'default', permission_modes: [{ value: 'default', label: 'Supervised' }], catalog: 'live', ultracode: false,
      models: [model('default', 'Default (recommended)', 'claude-opus-5-6'), model('opus', 'Opus', 'claude-opus-5-6'),
        model('sonnet', 'Sonnet', 'claude-sonnet-5-6'), model('haiku', 'Haiku', 'claude-haiku-5-5')]
        .concat([1, 2, 3, 4, 5, 6].map((n) => model('m' + n, 'Old ' + n, ''))),
    };
    T.server['get-agent-options'] = () => Object.assign({}, options);
    T.server['set-agent-options'] = (p) => {
      if (p.model) options.model = p.model;
      return { session_id: SDK_ID, model: options.model, effort: 'medium', permission_mode: 'default', applied: 'now' };
    };
    T.server['list-agents'] = () => ({ agents: [{ kind: 'claude-code', name: 'Claude Code', available: true },
      { kind: 'codex', name: 'OpenAI Codex', available: true }, { kind: 'grok', name: 'Grok', available: false }] });
    T.server['handoff-agent'] = () => ({});
    await open(T, []);
    const q = (sel) => T.doc.querySelector('#agent-pickers ' + sel);
    const key = (node, init) => {
      const e = new T.window.KeyboardEvent('keydown', Object.assign({ bubbles: true, cancelable: true }, init));
      node.dispatchEvent(e);
      return e;
    };
    const type = (text) => { const s = T.$('agent-model-search'); s.value = text; s.dispatchEvent(new T.window.Event('input', { bubbles: true })); };
    eq('the button names an alias by its version', T.$('agent-options').textContent, 'Opus 5.6 Medium');
    await openMenu(T);
    check('the search box has the focus', T.doc.activeElement === T.$('agent-model-search'));
    eq('seven models, then Show more', [rowsOf(T, 'agent-model').length, !!q('.agent-model-more')], [7, true]);
    click(T, q('.agent-model-more'));
    eq('which lists the rest', [rowsOf(T, 'agent-model').length, !!q('.agent-model-more')], [10, false]);
    type('son');
    eq('typing filters', labelsOf(T, 'agent-model'), ['Claude Sonnet 5.6']);
    const enter = key(T.$('agent-model-search'), { key: 'Enter' });
    await settle();
    eq('Enter picks the first match', T.called('set-agent-options').at(-1).params.model, 'sonnet');
    check('and sends no message', enter.defaultPrevented && !T.called('send').length);
    type('zzz');
    check('no match says so', q('.agent-model-list').textContent === 'No models match.');
    type('');
    key(T.$('agent-model-search'), { key: '4', code: 'Digit4', metaKey: true });
    await settle();
    eq('⌘4 picks the fourth', T.called('set-agent-options').at(-1).params.model, 'haiku');

    click(T, q('[data-fk="star:sonnet"]'));
    click(T, q('[data-fk="tab:star"]'));
    eq('a starred model is in the first tab', labelsOf(T, 'agent-model'), ['Claude Sonnet 5.6']);
    click(T, q('[data-fk="star:sonnet"]'));
    check('unstarred, it is gone', /Star a model/.test(q('.agent-model-list').textContent));

    check('an agent that isn\'t installed can\'t be picked', q('[data-fk="tab:grok"]').disabled);
    click(T, q('[data-fk="tab:codex"]'));
    check('another agent\'s tab changes nothing by itself', !T.called('handoff-agent').length && !rowsOf(T, 'agent-model').length);
    check('and says the conversation stays behind', /doesn’t get this conversation/.test(q('.agent-handoff-pane').textContent));

    click(T, q('[data-fk="tab:claude-code"]'));
    const asked = T.called('get-agent-options').length;
    click(T, T.$('agent-ultracode'));
    await settle();
    eq('Ultracode is asked for', T.called('set-agent-options').at(-1).params.ultracode, true);
    check('then read back', T.called('get-agent-options').length > asked);
    check('Claude Code left it off: it shows off, and says why', T.$('agent-ultracode').getAttribute('aria-pressed') === 'false'
      && /has Ultracode off/.test(q('.agent-picker-note').textContent));

    click(T, q('[data-fk="tab:codex"]'));
    click(T, q('.agent-handoff-go'));
    await settle();
    eq('its button hands off', T.called('handoff-agent').map((c) => c.params), [{ session_id: SDK_ID, agent_kind: 'codex' }]);
    check('and closes the menu', T.$('agent-pickers').hidden);

    await openMenu(T);
    key(T.$('agent-model-search'), { key: 'Escape' });
    check('Esc closes it, back on the button', T.$('agent-pickers').hidden && T.doc.activeElement === T.$('agent-options'));
    await openMenu(T);
    T.$('agent-log').dispatchEvent(new T.window.Event('pointerdown', { bubbles: true }));
    check('so does a press outside', T.$('agent-pickers').hidden);
    options.ultracode = null;
    await openMenu(T);
    check('no Ultracode where Claude Code doesn\'t report it', !T.$('agent-ultracode'));
  }

  // -------------------------------------------------------------------------
  console.log('\nImages:');
  {
    const T = load();
    const stream = await open(T, []);
    const input = T.$('agent-input');
    const file = new T.window.File([new Uint8Array([0x89, 0x50, 0x4e, 0x47])], 'shot.png', { type: 'image/png' });
    const paste = new T.window.Event('paste', { bubbles: true, cancelable: true });
    Object.defineProperty(paste, 'clipboardData', { value: { files: [file], items: [] } });
    input.dispatchEvent(paste);
    await settle();
    check('a pasted file is taken from the paste', paste.defaultPrevented);
    eq('it uploads over /artifacts/<session>, never /rpc', T.uploads.map((u) => u.url), ['/artifacts/sess-sdk']);
    eq('named in X-Filename', T.uploads[0].init.headers['X-Filename'], 'shot.png');
    check('nothing went over rpc for it', T.calls.every((c) => c.method !== 'upload'));
    const thumb = T.doc.querySelector('#agent-attachments .agent-attachment img');
    check('it shows as a thumbnail', !!thumb && thumb.getAttribute('src') === '/artifacts/sess-sdk/shot.png');
    check('with a remove button', !!T.doc.querySelector('#agent-attachments [aria-label="Remove shot.png"]'));
    check('the tray is shown', !T.$('agent-attachments').hidden);
    click(T, T.$('agent-send'));
    await settle();
    const sent = lastSend(T);
    check('Send carries the uploaded name, even with no text', !!sent && JSON.stringify(sent.attachments) === '["shot.png"]' && sent.text === '');
    check('the tray empties once sent', T.$('agent-attachments').hidden);

    const paste2 = new T.window.Event('paste', { bubbles: true, cancelable: true });
    Object.defineProperty(paste2, 'clipboardData', { value: { files: [file], items: [] } });
    input.dispatchEvent(paste2);
    await settle();
    click(T, T.doc.querySelector('#agent-attachments .agent-attachment-remove'));
    check('remove takes it out of the tray', T.$('agent-attachments').hidden);
    type(T, '');
    click(T, T.$('agent-send'));
    await settle();
    eq('and an empty composer sends nothing', T.called('send').length, 1);

    // A drop on the view uploads; in a subagent's thread (crow#1629, no
    // composer) it is ignored.
    const drop = (thread) => {
      T.agentView.thread = thread;
      const e = new T.window.Event('drop', { bubbles: true, cancelable: true });
      Object.defineProperty(e, 'dataTransfer', { value: { files: [file], types: ['Files'] } });
      T.$('agent-view').dispatchEvent(e);
      T.agentView.thread = null;
      return e;
    };
    const uploadsBefore = T.uploads.length;
    check('a drop in a subagent\'s thread is ignored', !drop('item:task').defaultPrevented);
    await settle();
    eq('and uploads nothing', T.uploads.length, uploadsBefore);
    check('a drop in the main thread is taken', drop(null).defaultPrevented);
    await settle();
    eq('and uploads', T.uploads.length, uploadsBefore + 1);
    click(T, T.doc.querySelector('#agent-attachments .agent-attachment-remove'));

    live(stream, { type: 'item.upserted', session_seq: ++seq, payload: {
      item_id: 'u1', turn_id: 'turn:x', kind: 'user_message', status: 'completed', text: 'look', delivery: 'start',
      images: [{ media_type: 'image/png', name: 'shot.png' }, { media_type: 'image/jpeg' }],
    } });
    T.flushFrames();
    const bubble = T.doc.querySelector('.agent-user');
    const shown = bubble && bubble.querySelector('img.agent-msg-thumb');
    check('the user bubble shows the image', !!shown && shown.getAttribute('src') === '/artifacts/sess-sdk/shot.png');
    check('and counts one it can\'t show', !!bubble && bubble.textContent.includes('1 image'));
  }

  // -------------------------------------------------------------------------
  console.log('\nA live approval owns Send (agent-requests.js, crow#1630):');
  {
    const T = load();
    T.server.approve = () => ({ ok: true });
    const stream = await open(T, [started('turn:r', 0)]);
    const send = T.$('agent-send');
    live(stream, { type: 'request.opened', session_seq: ++seq, payload: {
      request_id: 'request:claude:live', kind: 'command', status: 'pending', tool_name: 'Bash',
      created_at: at(1), response_capability: { type: 'live' }, offered_decisions: ['accept', 'decline'],
    } });
    T.flushFrames();
    type(T, '');
    eq('Send keeps the approval\'s label, not Steer or Queue', send.getAttribute('aria-label'), 'Send feedback');
    check('without the steer tooltip', !/steer/i.test(send.title));
    check('and stays shown with an empty box', !send.hidden);
    check('Stop stays beside it', !T.$('agent-stop').hidden);

    const file = new T.window.File([new Uint8Array([0xff, 0xd8, 0xff])], 'cat.jpg', { type: 'image/jpeg' });
    const paste = new T.window.Event('paste', { bubbles: true, cancelable: true });
    Object.defineProperty(paste, 'clipboardData', { value: { files: [file], items: [] } });
    T.$('agent-input').dispatchEvent(paste);
    await settle();
    type(T, 'not that file');
    click(T, send);
    await settle();
    eq('an attachment refuses decline feedback (the agentComposerAttachments seam)',
      T.$('agent-send-error').textContent, 'Send approval feedback without attachments.');
    eq('nothing was answered', T.called('approve').length, 0);
    click(T, T.doc.querySelector('#agent-attachments .agent-attachment-remove'));
    click(T, send, { metaKey: true });
    await settle();
    const approve = T.called('approve');
    check('⌘-click declines with the feedback too: the request owns the composer',
      approve.length === 1 && approve[0].params.decision === 'decline' && approve[0].params.feedback === 'not that file');
    eq('nothing went through send', T.called('send').length, 0);
    T.flushFrames();
    type(T, 'carry on');
    eq('once answered, Send steers again', send.getAttribute('aria-label'), 'Steer message');
    eq('with its tooltip', send.title, 'Click to steer, ⌘-click to queue');
  }

  // -------------------------------------------------------------------------
  console.log('\nThe context meter:');
  {
    const T = load();
    const stream = await open(T, []);
    const meter = T.$('agent-meter');
    check('hidden until the runtime reports usage', meter.hidden);
    live(stream, usage(790000, 1000000));
    const label = () => (meter.querySelector('.agent-meter-label') || {}).textContent;
    check('shows once it does', !meter.hidden);
    eq('used / max', label(), '790k / 1M');
    check('79%: no tone', !meter.classList.contains('tone-warn') && !meter.classList.contains('tone-danger'));
    live(stream, usage(800000, 1000000));
    check('80%: amber', meter.classList.contains('tone-warn') && !meter.classList.contains('tone-danger'));
    live(stream, usage(900000, 1000000));
    check('90%: red', meter.classList.contains('tone-danger') && !meter.classList.contains('tone-warn'));
    check('the numbers on hover', meter.title.includes('900,000 of 1,000,000 tokens (90%)'));
    check('a ring', !!meter.querySelector('svg.agent-meter-ring circle.agent-meter-fill'));
    click(T, meter);
    const pop = meter.querySelector('.agent-meter-pop');
    check('and on a tap', !!pop && pop.textContent.includes('900,000 of 1,000,000 tokens'));
    live(stream, { type: 'usage.updated', session_seq: ++seq, payload: { context: { used_tokens: 84000 } } });
    eq('a report without the window keeps the one known', label(), '84k / 1M');
    eq('tokens: 84k', T.agentComposerTokens(84000), '84k');
    eq('tokens: 1M', T.agentComposerTokens(1000000), '1M');
    eq('tokens: 1.5k', T.agentComposerTokens(1500), '1.5k');
    eq('tokens: 200k', T.agentComposerTokens(200000), '200k');
    eq('tokens: 999', T.agentComposerTokens(999), '999');
    eq('tone at 79%', T.agentComposerMeterTone(79, 100), '');
    eq('tone at 80%', T.agentComposerMeterTone(80, 100), 'warn');
    eq('tone at 90%', T.agentComposerMeterTone(90, 100), 'danger');
    const T2 = load({ row: { agent_runner: { state: 'running', connected: true, runner_id: 'r1', turn_state: 'idle',
      pending_requests: [], context: { used_tokens: 150000, window_tokens: 200000 }, model: 'claude-sonnet-4' } } });
    await open(T2, []);
    eq('after a reload it reads agent_runner.context', (T2.$('agent-meter').querySelector('.agent-meter-label') || {}).textContent, '150k / 200k');
    check('and names the model', T2.$('agent-meter').title.includes('claude-sonnet-4'));
  }

  // -------------------------------------------------------------------------
  console.log('\nThe / menu (agent-slash.js, crow#1684):');
  {
    const COMMANDS = [
      { name: 'clear', description: 'Start a new conversation', kind: 'builtin', scope: 'builtin' },
      { name: 'compact', description: 'Summarize the conversation to free up context', kind: 'builtin', scope: 'builtin' },
      { name: 'context', description: 'Show what is using the context window', kind: 'builtin', scope: 'builtin' },
      // A built-in nobody checked on the SDK runtime: left out.
      { name: 'cost', description: 'Show what the session cost', kind: 'builtin', scope: 'builtin' },
      { name: 'crow-workspace', description: 'Set up a work session', kind: 'skill', scope: 'project' },
      { name: 'deploy', description: 'Ship it', kind: 'command', scope: 'user' },
      { name: 'stripe:docs', description: 'Read compact Stripe docs', kind: 'skill', scope: 'plugin' },
    ];
    const key = (T, k, init) => {
      const e = new T.window.KeyboardEvent('keydown', Object.assign({ key: k, bubbles: true, cancelable: true }, init || {}));
      T.$('agent-input').dispatchEvent(e);
      return e;
    };
    const menu = (T) => T.$('agent-slash-menu');
    const shown = (T) => !!menu(T) && !menu(T).hidden;
    const rows = (T) => [...menu(T).querySelectorAll('.agent-slash-item')].map((n) => n.dataset.name);
    const active = (T) => { const n = menu(T).querySelector('.agent-slash-item.active'); return n && n.dataset.name; };

    const T = load();
    T.server['list-chat-commands'] = () => ({ supported: true, commands: COMMANDS });
    await open(T, []);
    const input = T.$('agent-input');
    check('the menu sits in the composer, closed', !!menu(T) && menu(T).parentNode === T.$('agent-composer') && !shown(T));
    eq('the box names it as its list', [input.getAttribute('aria-controls'), menu(T).getAttribute('role')], ['agent-slash-menu', 'listbox']);

    type(T, 'hi /co');
    await settle();
    check('a / later in the message opens nothing', !shown(T));
    eq('and reads no list', T.called('list-chat-commands').length, 0);
    type(T, ' /co');
    await settle();
    check('nor does one after a leading space', !shown(T));

    type(T, '/');
    await settle();
    check('a leading / opens it', shown(T));
    eq('read once, for this session', T.called('list-chat-commands').map((c) => c.params), [{ session_id: SDK_ID }]);
    eq('every skill and command, and only the built-ins the SDK runs',
      rows(T), ['clear', 'compact', 'context', 'crow-workspace', 'deploy', 'stripe:docs']);
    eq('the first row is active', active(T), 'clear');
    check('aria: expanded, with the active row', input.getAttribute('aria-expanded') === 'true'
      && input.getAttribute('aria-activedescendant') === 'agent-slash-opt-0');
    const first = menu(T).querySelector('.agent-slash-item');
    eq('a row reads /name and its kind', [first.querySelector('.agent-slash-name').textContent,
      first.querySelector('.agent-slash-kind').textContent], ['/clear', 'built-in']);
    eq('kinds name their scope', [...menu(T).querySelectorAll('.agent-slash-kind')].map((n) => n.textContent),
      ['built-in', 'built-in', 'built-in', 'project skill', 'user command', 'plugin skill']);

    type(T, '/comp');
    await settle();
    eq('typing narrows it: name prefixes first, then descriptions', rows(T), ['compact', 'stripe:docs']);
    type(T, '/space');
    eq('a name that holds the text matches too', rows(T), ['crow-workspace']);
    type(T, '/zzz');
    check('no match says so', shown(T) && rows(T).length === 0
      && menu(T).textContent.includes('No matching skills or commands'));
    key(T, 'Enter');
    await settle();
    eq('and Enter there sends what was typed', (lastSend(T) || {}).text, '/zzz');
    check('which closes it', !shown(T));
    eq('the list was read once for all of that', T.called('list-chat-commands').length, 1);

    type(T, '/co');
    eq('/co: prefixes, then descriptions that hold it', rows(T), ['compact', 'context', 'clear', 'stripe:docs']);
    let e = key(T, 'ArrowDown');
    eq('↓ moves down', active(T), 'context');
    check('and is the menu\'s', e.defaultPrevented);
    key(T, 'ArrowDown');
    key(T, 'ArrowDown');
    key(T, 'ArrowDown');
    eq('↓ wraps to the top', active(T), 'compact');
    key(T, 'ArrowUp');
    eq('↑ wraps to the bottom', active(T), 'stripe:docs');
    key(T, 'ArrowUp');
    key(T, 'ArrowUp');
    eq('↑ moves up', active(T), 'context');
    check('the active row is the box\'s active descendant',
      T.$('agent-input').getAttribute('aria-activedescendant') === 'agent-slash-opt-1');
    const sends = T.called('send').length;
    e = key(T, 'Enter');
    await settle();
    eq('Enter picks: /name and a space', input.value, '/context ');
    eq('without sending', T.called('send').length, sends);
    check('and closes the menu', !shown(T) && input.getAttribute('aria-expanded') === 'false' && e.defaultPrevented);
    eq('the caret sits after it', input.selectionStart, '/context '.length);
    key(T, 'Enter');
    await settle();
    eq('the next Enter sends it', (lastSend(T) || {}).text, '/context ');

    type(T, '/dep and then some');
    input.setSelectionRange(3, 3);
    input.dispatchEvent(new T.window.MouseEvent('click', { bubbles: true }));
    check('the caret back inside the /token opens it again', shown(T) && rows(T)[0] === 'deploy');
    key(T, 'Tab');
    eq('Tab picks, keeping what follows', input.value, '/deploy and then some');
    check('closed', !shown(T));

    type(T, '/c');
    const seen = [];
    T.doc.addEventListener('keydown', (ev) => seen.push(ev.key));
    e = key(T, 'Escape');
    check('Esc closes it', !shown(T) && e.defaultPrevented);
    eq('and goes no further', seen, []);
    eq('the text stays', input.value, '/c');
    type(T, '/c');
    click(T, menu(T).querySelector('.agent-slash-item[data-name="stripe:docs"]'));
    eq('a click picks', input.value, '/stripe:docs ');
    check('closed after the click', !shown(T));

    type(T, '/compact');
    check('open on an exact name', shown(T));
    click(T, T.$('agent-send'));
    await settle();
    eq('Send sends the text as typed', (lastSend(T) || {}).text, '/compact');
    check('and the emptied box closes the menu', !shown(T));
    type(T, '/compact');
    key(T, 'Enter', { metaKey: true });
    await settle();
    eq('⌘+Enter isn\'t the menu\'s: it sends what is typed', (lastSend(T) || {}).text, '/compact');
    check('closed after it', !shown(T));
  }
  {
    // A phone: a tap picks.
    const T = load({ coarse: true });
    T.server['list-chat-commands'] = () => ({ supported: true, commands: [
      { name: 'crow-workspace', description: 'Set up a work session', kind: 'skill', scope: 'project' },
    ] });
    await open(T, []);
    type(T, '/cr');
    await settle();
    const item = T.doc.querySelector('#agent-slash-menu .agent-slash-item');
    const down = new T.window.Event('pointerdown', { bubbles: true, cancelable: true });
    item.dispatchEvent(down);
    check('phone: the press keeps the box focused', down.defaultPrevented);
    click(T, item);
    eq('phone: a tap picks', T.$('agent-input').value, '/crow-workspace ');
  }
  {
    // crowd can't read the list: the menu stays closed, and it tries again later.
    const T = load();
    let calls = 0;
    T.server['list-chat-commands'] = () => { calls++; throw new Error('boom'); };
    await open(T, []);
    type(T, '/');
    await settle();
    check('a failed read leaves it closed', T.$('agent-slash-menu').hidden);
    type(T, '/c');
    await settle();
    eq('and isn\'t retried at once', calls, 1);
    T.setNow(BASE + 31000);
    T.server['list-chat-commands'] = () => { calls++; return { supported: true, commands: [
      { name: 'compact', description: '', kind: 'builtin', scope: 'builtin' }] }; };
    type(T, '/co');
    await settle();
    check('30 s on, the next / reads it again and opens', calls === 2 && !T.$('agent-slash-menu').hidden);
  }
  {
    const T = load();
    T.server['list-chat-commands'] = () => ({ supported: false, commands: [] });
    await open(T, []);
    type(T, '/');
    await settle();
    check('supported: false leaves it closed', T.$('agent-slash-menu').hidden);
    type(T, '/c');
    await settle();
    eq('and isn\'t asked again', T.called('list-chat-commands').length, 1);
  }
  {
    // An approval owns the composer: its text is decline feedback.
    const T = load();
    T.server['list-chat-commands'] = () => ({ supported: true, commands: [
      { name: 'compact', description: '', kind: 'builtin', scope: 'builtin' }] });
    const stream = await open(T, [started('turn:s', 0)]);
    live(stream, { type: 'request.opened', session_seq: ++seq, payload: {
      request_id: 'request:claude:slash', kind: 'command', status: 'pending', tool_name: 'Bash',
      created_at: at(1), response_capability: { type: 'live' }, offered_decisions: ['accept', 'decline'],
    } });
    T.flushFrames();
    type(T, '/co');
    await settle();
    check('no menu in an approval\'s feedback', T.$('agent-slash-menu').hidden);
    eq('and no list read', T.called('list-chat-commands').length, 0);
  }
  {
    // Another session: the menu closes and that session's list is read.
    const T = load();
    T.server.sessions.push(Object.assign(sdkRow(), { id: 'sess-sdk-2', name: 'sdk-two', worktree_path: '/wt/b' }));
    T.server['list-chat-commands'] = (p) => ({ supported: true, commands: [
      { name: p.session_id === SDK_ID ? 'first-skill' : 'second-skill', description: '', kind: 'skill', scope: 'project' }] });
    await open(T, []);
    type(T, '/');
    await settle();
    check('open in the first session', !T.$('agent-slash-menu').hidden);
    await T.selectSession('sess-sdk-2');
    await settle();
    T.streams[T.streams.length - 1].handlers.onSync(T.streams[T.streams.length - 1]);
    T.flushFrames();
    check('switching sessions closes it', T.$('agent-slash-menu').hidden);
    type(T, '/');
    await settle();
    eq('the new session reads its own list', T.called('list-chat-commands').map((c) => c.params.session_id), [SDK_ID, 'sess-sdk-2']);
    eq('and shows it', [...T.doc.querySelectorAll('#agent-slash-menu .agent-slash-item')].map((n) => n.dataset.name), ['second-skill']);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe one message box: dictation and a recording (dictation.js, new-box-record.js):');
  {
    const T = load();
    const w = T.window;
    let words = 'cap it at thirty seconds';
    let track = null;
    let recorder = null;
    const stream = (kind) => { track = new w.EventTarget(); track.kind = kind; track.stop = () => { track.off = true; }; const t = track;
      return { getTracks: () => [t], getAudioTracks: () => [t] }; };
    Object.defineProperty(w.navigator, 'mediaDevices', { configurable: true,
      value: { getUserMedia: async () => stream('audio'), getDisplayMedia: async () => stream('video') } });
    w.MediaStream = function () {};
    w.MediaRecorder = function (s, o) {
      recorder = this; this.state = 'inactive'; this.mimeType = (o && o.mimeType) || 'audio/webm';
      this.start = () => { this.state = 'recording'; };
      this.stop = () => { this.state = 'inactive'; this.ondataavailable({ data: new w.Blob(['x']) }); this.onstop(); };
    };
    w.MediaRecorder.isTypeSupported = (t) => /mp4/.test(t);
    w.Blob.prototype.arrayBuffer = async () => new ArrayBuffer(1);
    w.OfflineAudioContext = function () { this.decodeAudioData = async () => ({ length: 1, numberOfChannels: 1, getChannelData: () => Float32Array.of(0.5) }); };
    // No stills: this browser can't play the video.
    Object.defineProperty(w.HTMLVideoElement.prototype, 'src', { configurable: true, set() { setImmediate(() => this.dispatchEvent(new w.Event('error'))); } });
    w.HTMLMediaElement.prototype.load = () => {};
    w.URL.createObjectURL = () => 'blob:x';
    w.URL.revokeObjectURL = () => {};
    const uploads = w.fetch;
    const posts = [];
    w.fetch = async (url, init) => {
      if (/^\/dictation/.test(url)) return { ok: true, status: 200, json: async () => (init.method ? { text: words } : { available: true }) };
      if (init && init.method) posts.push(url);
      if (/\/transcript\?/.test(url)) return { ok: true, status: 200, json: async () => ({ name: 'talk.txt' }) };
      return uploads(url, init);
    };
    await open(T);
    const box = T.doc.querySelector('#agent-composer .compose-box');
    const mic = box.querySelector('.nb-mic');
    const send = T.$('agent-send');
    const order = [...box.querySelectorAll('.compose-bar button')].map((b) => b.id || b.className.split(' ')[1]);
    eq('attach, dictate and record at the left; the meter, the model, send and Stop at the right', order.filter((n) => n !== 'agent-prev'),
      ['agent-attach', 'nb-mic', 'nb-record', 'agent-meter', 'agent-options', 'agent-send', 'agent-stop']);
    check('the microphone shows where crowd can transcribe', !mic.hidden);
    type(T, 'Also');
    click(T, mic); await settle();
    check('it listens, and sending waits', mic.classList.contains('nb-mic-on') && send.disabled && /dictation/.test(send.title));
    T.sendAgentMessage(); await settle();
    check('Enter waits too', !lastSend(T));
    click(T, mic); await settle();
    eq('the words go in the box', T.$('agent-input').value, 'Also cap it at thirty seconds');
    check('the microphone is off, and Send is back', track.off && !mic.classList.contains('nb-mic-on') && !send.disabled);

    click(T, mic); await settle();
    T.doc.dispatchEvent(new w.KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true })); await settle();
    check('Esc stops it, and keeps the words', T.$('agent-input').value.endsWith('seconds cap it at thirty seconds'));
    type(T, 'Look at this');

    click(T, box.querySelector('.nb-record')); await settle();
    check('a recording is a chip, and sending and the microphone wait for it',
      !!T.doc.querySelector('#agent-attachments .recording') && send.disabled && mic.disabled && /recording/.test(send.title));
    click(T, T.doc.querySelector('#record-bar .record-stop'));
    for (let i = 0; i < 6; i++) await settle();
    check('it goes to the session\'s own folder', posts.length === 2 && posts.every((u) => u.startsWith('/artifacts/' + SDK_ID)));
    check('what it lacks is said', /^No stills\./.test(box.querySelector('.nb-video-note').textContent));
    click(T, send); await settle();
    eq('the message has the video and its transcript', lastSend(T).attachments, ['screen-recording.mp4', 'talk.txt']);
    check('and the tray empties', T.$('agent-attachments').hidden);
  }

  console.log('\nOne microphone at a time, and leaving the box lets go of it:');
  {
    const OTHER = 'sess-two';
    const T = load();
    const w = T.window;
    T.sessions.push(Object.assign(sdkRow(), { id: OTHER, name: 'sdk-two' }));
    const mics = [];
    const on = () => mics.filter((m) => m.on).length;
    let most = 0;
    let ask = async () => {};
    Object.defineProperty(w.navigator, 'mediaDevices', { configurable: true, value: {
      getUserMedia: async () => {
        await ask();
        const t = { on: true, stop() { this.on = false; } };
        mics.push(t);
        most = Math.max(most, on());
        return { getTracks: () => [t], getAudioTracks: () => [t] };
      },
      getDisplayMedia: async () => { throw Object.assign(new Error('closed'), { name: 'NotAllowedError' }); },
    } });
    // What it heard comes a moment after stop, as in a browser.
    w.MediaRecorder = function () {
      this.state = 'inactive';
      this.start = () => { this.state = 'recording'; };
      this.stop = () => { this.state = 'inactive'; setImmediate(() => { this.ondataavailable({ data: new w.Blob(['x']) }); this.onstop(); }); };
    };
    w.Blob.prototype.arrayBuffer = async () => new ArrayBuffer(1);
    w.OfflineAudioContext = function () { this.decodeAudioData = async () => ({ length: 1, numberOfChannels: 1, getChannelData: () => Float32Array.of(0.5) }); };
    const uploads = w.fetch;
    w.fetch = async (url, init) => (/^\/dictation/.test(url)
      ? { ok: true, status: 200, json: async () => (init.method ? { text: 'said' } : { available: true }) } : uploads(url, init));
    await open(T);
    const mic = () => T.doc.querySelector('#agent-composer .nb-mic');
    const input = () => T.$('agent-input');
    const listen = async (text, caret) => {
      type(T, text);
      input().setSelectionRange(caret, caret);
      click(T, mic()); await settle();
      if (on() !== 1) check('it listens', false);
    };

    // No clock runs here (setInterval does nothing): only leaving can stop it.
    await listen('one two', 3);
    const heard = () => T.doc.querySelector('#agent-composer .compose-box .nb-mic-heard');
    T.held(SDK_ID).dictation.heard = 'sa';
    T.held(SDK_ID).place.changed();
    check('the words so far show under the text, outside it', !heard().hidden && heard().textContent === 'sa' && input().value === 'one two');
    T.selectSession(OTHER);
    check('and not in another session\'s box', heard().hidden);
    check('another session: off at once', on() === 0);
    click(T, mic()); await settle();
    check('its box can listen right away', on() === 1 && mic().classList.contains('nb-mic-on'));
    eq('the words are in the draft they were said into, at its caret', T.agentDrafts.get(SDK_ID), 'one said two');
    eq('and not in the box you went to', input().value, '');
    T.selectBoard('tickets');
    check('a board: off at once', on() === 0);
    await settle();
    await T.selectSession(SDK_ID); await settle();
    eq('back, the box has them', input().value, 'one said two');

    await listen('ab', 1);
    T.agentOpenThread('task-1');
    check('a subagent\'s thread: off at once', on() === 0);
    await settle();
    T.agentOpenThread(null); await settle();
    eq('and the words are in the box behind it', input().value, 'a said b');

    let allow;
    ask = () => new Promise((r) => { allow = r; });
    type(T, '');
    click(T, mic()); await settle();
    T.selectSession(OTHER); await settle();
    allow(); await settle();
    check('left while the browser asks: a late yes is let go', on() === 0 && !T.held(SDK_ID).dictation);
    ask = async () => {};

    await listen('', 0);
    T.dictationStart(T.newDraft); await settle();
    check('a second box listening stops the first', on() === 1 && !T.held(OTHER).dictation && T.newDraft.dictation.state === 'listening');
    eq('which keeps its words', input().value, 'said');
    T.newBoxRecordStart(T.held(OTHER));
    check('so does a screen recording', on() === 0);
    await settle();
    eq('and New has what it heard', T.newDraft.text, 'said');
    check('there were never two at once', most === 1);

    // A question takes the box: its answer and the message each keep their own words.
    await T.selectSession(SDK_ID); await settle();
    const stream = () => T.streams[T.streams.length - 1];
    const ask2 = { request_id: 'request:claude:q', kind: 'user_input', status: 'pending', tool_name: 'AskUserQuestion',
      response_capability: { type: 'live', supports_feedback: false }, created_at: at(0), questions: [
        { id: 'q1', question: 'Which color?', multi_select: false, options: [] },
        { id: 'q2', question: 'Which size?', multi_select: false, options: [] }] };
    const opened = { type: 'request.opened', session_seq: ++seq, payload: ask2 };
    const typed = () => T.agentQuestionDrafts.get(ask2.request_id).typed;
    replay(stream(), []); await settle();

    await listen('my message', 2);
    live(stream(), opened); T.flushFrames(); await settle();
    eq('a question opens while you dictate a message: the box is its answer', input().value, '');
    click(T, mic()); await settle();
    eq('the words stay out of the answer', [input().value, typed().q1 || ''], ['', '']);
    eq('and are in the message, at its caret', T.agentDrafts.get(SDK_ID), 'my said message');

    await listen('dark blue', 4);
    T.selectSession(OTHER);
    check('leaving a question: off at once', on() === 0);
    await settle();
    eq('the words are in that question\'s answer, at its caret', typed().q1, 'dark said blue');
    eq('and not in the message', T.agentDrafts.get(SDK_ID), 'my said message');
    await T.selectSession(SDK_ID); replay(stream(), [opened]); T.flushFrames(); await settle();
    eq('back, the box has the answer', input().value, 'dark said blue');

    type(T, 'red');
    await T.agentQuestionStep(1);
    await listen('large', 5);
    await T.agentQuestionStep(-1);
    click(T, mic()); await settle();
    eq('on to another question: each keeps its own', [input().value, typed().q1, typed().q2], ['red', 'red', 'large said']);

    await listen('green', 5);
    T.selectBoard('inbox');
    const card = T.inboxCard({ session: T.row(), request: ask2, item: null });
    T.doc.getElementById('board').replaceChildren(card);
    await settle();
    eq('the Inbox\'s field for that answer follows', card.querySelector('.inbox-other').value, 'green said');
    await T.selectSession(OTHER); await settle();
    type(T, '');

    await listen('secret', 6);
    T.clearPageDataOnExpiry(); await settle();
    check('signed out: off, and nothing is written down', on() === 0 && !T.held(OTHER).dictation && !/said/.test(T.agentDrafts.get(OTHER)));
  }

  console.log('\nPhone layout and isolation:');
  {
    const css = CSS;
    const phone = css.slice(css.indexOf('@media (max-width: 720px), (pointer: coarse)'));
    check('phone: Stop and Force stop are at least 44 px', /\.agent-force-stop \{ min-height: 44px; min-width: 44px/.test(phone)
      && /\.compose-send \{ width: 44px; height: 44px/.test(fs.readFileSync(path.join(WEB, 'app.css'), 'utf8')));
    check('phone: the pickers sit in a bottom sheet',
      phone.includes('#agent-view.agent-sheet-open .agent-pickers'));
    check('phone: the meter is the ring alone', /\.agent-meter-label \{ display: none; \}/.test(phone));
    check('composer text is 16 px', /\.compose-box > textarea \{ font-size: 16px/.test(fs.readFileSync(path.join(WEB, 'app.css'), 'utf8')));
    check('a subagent\'s thread hides the queue, the stop banner, the tray and the pickers (crow#1629)',
      ['.agent-queue', '.agent-stop-banner', '.agent-attachments', '.agent-pickers']
        .every((c) => css.includes('#agent-view.thread-open ' + c + ',') || css.includes('#agent-view.thread-open ' + c + ' {'))
      && css.includes('#agent-view.thread-open.agent-sheet-open .agent-pickers:not([hidden])'));
    const composer = fs.readFileSync(path.join(WEB, 'agent-composer.js'), 'utf8');
    const slash = fs.readFileSync(path.join(WEB, 'agent-slash.js'), 'utf8');
    const chat = fs.readFileSync(path.join(WEB, 'chat.js'), 'utf8');
    const chatFns = [...chat.matchAll(/^(?:async\s+)?function\s+([A-Za-z0-9_$]+)\s*\(/gm)].map((m) => m[1]);
    const calls = (src) => chatFns.filter((name) => new RegExp('\\b' + name.replace(/\$/g, '\\$') + '\\s*\\(').test(src));
    eq('agent-composer.js calls none of chat.js\'s functions', calls(composer), []);
    eq('agent-slash.js calls none of chat.js\'s functions', calls(slash), []);
    check('phone: the / menu\'s rows are at least 44 px', /\.agent-slash-item \{ min-height: 44px;/.test(phone));
    const index = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');
    check('index.html loads it after agent-view.js', index.indexOf('/agent-composer.js') > index.indexOf('/agent-view.js'));
    check('and agent-slash.js after agent-composer.js', index.indexOf('/agent-slash.js') > index.indexOf('/agent-composer.js'));
  }

  console.log(failed ? '\n' + failed + ' failed' : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
