const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1630: approvals and questions in the SDK session view
// (agent-requests.js). Runs the real client scripts under jsdom with a fake
// `subscribeAgentEvents` and a stubbed rpc, replays the runtime contract's
// fixtures (crow#1613), and checks:
//   - an approval row titled by kind with the full request, "Waiting for
//     approval", and the bar above the composer repeating the oldest one
//     ("1 of N");
//   - the buttons: Decline and Approve (filled), and a "…" menu with "Always
//     allow this session" and Cancel, or only Cancel when the rule is
//     suppressed; the menu opens on tap and closes on a tap outside;
//   - each decision sent through `approve` with a fresh command id, buttons
//     disabled while it is in flight, a repeat click ignored;
//   - decline feedback sent from the composer, and refused with an image;
//   - a two-question flow: digit keys, Alt/Ctrl+digit in the composer,
//     auto-advance, a multi-select, a typed answer, Next/Previous/Submit;
//   - a resolved event (from anywhere) closing the row with its outcome;
//   - an approval that isn't live, disabled; a `message` question sent as an
//     ordinary message, or dismissed; an interrupted question closing;
//   - a plan (ExitPlanMode) rendered as markdown with Keep planning and
//     Approve;
//   - nothing from chat.js, and finger-sized controls on a phone.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  sendAgentMessage: () => sendAgentMessage(),
  closeAgentSession: () => closeAgentSession(),
  agentRequestTitle: (r) => agentRequestTitle(r),
  agentRequestOutcome: (r) => agentRequestOutcome(r),
  agentQuestionAnswers: (r, d) => agentQuestionAnswers(r, d),
  agentQuestionMessage: (r, d) => agentQuestionMessage(r, d),
  get agentView() { return agentView; },
  get agentDrafts() { return agentDrafts; },
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  setAttachments(list) { globalThis.agentComposerAttachments = () => list; },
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

// The contract's fixtures (crow#1613): the same events the runtime emits.
const FIXTURES = path.join(__dirname, '../../CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime');
const fixture = (name) => JSON.parse(fs.readFileSync(path.join(FIXTURES, name + '.json'), 'utf8'));
const SESSION = fixture('approval-always-allow')[0].session_id;

const SDK = { id: SESSION, name: 'sdk-one', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: '/wt/a' };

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

function load(opts) {
  const o = opts || {};
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  if (o.platform) Object.defineProperty(window.navigator, 'platform', { value: o.platform, configurable: true });
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  const intervals = [];
  window.setInterval = (fn, ms) => { intervals.push({ fn, ms }); return intervals.length; };
  window.clearInterval = () => {};
  // Timeouts run only when a test says so, so auto-advance is observable.
  const timers = [];
  window.setTimeout = (fn, ms) => { timers.push({ fn, ms }); return timers.length; };
  window.clearTimeout = (id) => { if (timers[id - 1]) timers[id - 1].fn = null; };
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  const media = { coarse: !!o.coarse };
  window.matchMedia = (q) => ({ matches: /coarse/.test(q) ? media.coarse : false, addListener() {}, addEventListener() {} });
  window.HTMLElement.prototype.scrollIntoView = function () {};

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };
  // Runs the timeouts due within `ms` (the 200 ms auto-advance).
  T.runTimers = (ms) => {
    for (const t of timers.splice(0)) {
      if (!t.fn) continue;
      if (t.ms <= ms) t.fn(); else timers.push(t);
    }
  };
  // The question panel's auto-advance: the one 200 ms timeout (other
  // scripts keep timers of their own).
  T.advanceTimers = () => timers.filter((t) => t.fn && t.ms === 200).length;

  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = { sessionId, handlers, items: new Map(), awaiting: true, closed: false,
      unsubscribe() { stream.closed = true; } };
    T.streams.push(stream);
    return stream;
  });

  T.calls = [];
  // Each method's answer; a function may return a promise the test holds.
  T.server = {
    sessions: [SDK],
    approve: (p) => ({ session_id: p.session_id, request_id: p.request_id, decision: p.decision }),
    'answer-question': (p) => ({ delivered: 'runtime', request_id: p.request_id }),
    send: () => ({ sent: true }),
  };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') return { sessions: T.server.sessions };
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'get-config') return { config: '{}' };
    if (typeof T.server[method] === 'function') return T.server[method](params);
    return {};
  });
  T.sessions = T.server.sessions.slice();
  T.sessionsLoaded = true;
  T.called = (m) => T.calls.filter((c) => c.method === m);
  T.stream = () => T.streams[T.streams.length - 1];
  T.$ = (sel) => T.doc.querySelector(sel);
  T.$$ = (sel) => [...T.doc.querySelectorAll(sel)];
  T.click = (node) => node.dispatchEvent(new window.MouseEvent('click', { bubbles: true, cancelable: true }));
  T.key = (target, init) => {
    const e = new window.KeyboardEvent('keydown', Object.assign({ bubbles: true, cancelable: true }, init));
    target.dispatchEvent(e);
    return e;
  };
  T.type = (text) => {
    const input = T.doc.getElementById('agent-input');
    input.value = text;
    input.dispatchEvent(new window.Event('input', { bubbles: true }));
  };
  return T;
}

// A subscribe's answer: catch-up, then sync.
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

async function open(T, events) {
  await T.selectSession(SDK.id);
  await settle();
  const stream = T.stream();
  replay(stream, events || []);
  T.flushFrames();
  return stream;
}

// Builders for events beyond the fixtures.
let seq = 1000;
const TURN = 'turn:claude:0a1b2c3d-5555-4a6b-8c7d-000000000006';
const at = (ms) => new Date(Date.UTC(2026, 11, 8, 19, 25, 0) + ms).toISOString();
const ev = (type, payload, ms) => ({ v: 1, session_id: SESSION, session_seq: ++seq, at: at(ms || 0), type, payload });
function tool(id, name, input, kind) {
  return { item_id: 'item:claude:' + id, turn_id: TURN, kind: 'tool_call', status: 'waiting',
    started_at: at(0), tool_name: name, tool_kind: kind || 'other', input };
}
function approval(id, name, extra) {
  return Object.assign({
    request_id: 'request:claude:' + id, item_id: 'item:claude:' + id, turn_id: TURN,
    kind: 'permission', status: 'pending', response_capability: { type: 'live', supports_feedback: true },
    created_at: at(0), tool_name: name, offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'],
  }, extra || {});
}
function opened(item, req, ms) {
  return [ev('item.upserted', item, ms), ev('request.opened', req, ms)];
}
const resolvedEv = (req, patch, ms) => ev('request.resolved',
  Object.assign({}, req, { status: 'resolved', resolved_at: at(ms || 9000) }, patch), ms || 9000);
const started = ev('turn.started', { turn_id: TURN, status: 'running' }, 0);

const QUESTIONS = [
  { id: 'q1', header: 'Color', question: 'Which color?', multi_select: false,
    options: [{ label: 'Red', description: 'warm' }, { label: 'Blue', description: 'cool' }, { label: 'Green' }] },
  { id: 'q2', header: 'Sizes', question: 'Which sizes?', multi_select: true,
    options: [{ label: 'S' }, { label: 'M' }, { label: 'L' }] },
];
function questionEvents(id, capability) {
  const item = tool(id, 'AskUserQuestion', { questions: QUESTIONS }, 'question');
  const req = { request_id: 'request:claude:' + id, item_id: item.item_id, turn_id: TURN, kind: 'user_input',
    status: 'pending', response_capability: capability || { type: 'live', supports_feedback: false },
    created_at: at(0), tool_name: 'AskUserQuestion', questions: QUESTIONS };
  return { item, req, events: opened(item, req) };
}

(async () => {
  // -------------------------------------------------------------------------
  console.log('Titles and outcomes:');
  {
    const T = load();
    const t = (kind, tool_name) => T.agentRequestTitle({ kind, tool_name });
    eq('command', t('command', 'Bash'), 'Command approval');
    eq('file change', ['Edit', 'MultiEdit', 'Write', 'NotebookEdit'].map((n) => t('file_change', n)), Array(4).fill('File change approval'));
    eq('file read', ['Read', 'Grep', 'Glob'].map((n) => t('file_read', n)), Array(3).fill('File read approval'));
    eq('by tool name when the kind is generic', t('permission', 'Write'), 'File change approval');
    eq('anything else', t('permission', 'mcp__linear__create_issue'), 'Tool approval');
    eq('a plan', t('permission', 'ExitPlanMode'), 'Plan approval');
    const o = (status, decision, extra) => T.agentRequestOutcome(Object.assign({ status, decision, kind: 'command' }, extra));
    eq('outcomes', [o('resolved', 'accept'), o('resolved', 'accept_for_session'), o('resolved', 'decline'),
      o('resolved', 'cancel'), o('cancelled'), o('expired'), o('resolved', 'accept', { kind: 'user_input' })],
    ['Approved', 'Always allowed', 'Declined', 'Cancelled', 'Cancelled', 'Expired', 'Answered']);
  }

  // -------------------------------------------------------------------------
  console.log('\nAn approval from the fixture: the row and the bar above the composer:');
  {
    const T = load();
    const events = fixture('approval-always-allow');
    const upto = events.findIndex((e) => e.type === 'request.opened');
    const stream = await open(T, events.slice(0, upto + 1));
    const card = T.$('#agent-log .agent-approval');
    check('the row is in the timeline', !!card);
    eq('titled by kind', card.querySelector('.agent-request-title').textContent, 'Command approval');
    eq('the command in full', card.querySelector('.agent-request-code').textContent, 'git status --short');
    eq('and its description', card.querySelector('.agent-request-desc').textContent, 'Show working tree status');
    eq('waiting for approval', card.querySelector('.agent-request-state').textContent, 'Waiting for approval');
    check('in place of the tool row', !T.$('#agent-log .agent-tool[data-item-id="item:claude:toolu_01ApproveGit1"]'));
    const bar = T.doc.getElementById('agent-request-bar');
    check('the bar is shown', !!bar && !bar.hidden);
    check('directly above the composer', bar.nextElementSibling && bar.nextElementSibling.nextElementSibling
      === T.doc.getElementById('agent-composer'));
    eq('the bar repeats the title', bar.querySelector('.agent-request-title').textContent, 'Command approval');
    eq('with a one-line summary', bar.querySelector('.agent-request-summary').textContent, 'git status --short');
    check('no count for one', !bar.querySelector('.agent-request-count'));
    const labels = [...bar.querySelectorAll('.agent-request-actions > .agent-request-btn')].map((b) => b.textContent);
    eq('Decline and Approve are the primary pair', labels, ['Decline', 'Approve']);
    check('Approve is filled', bar.querySelector('[data-decision="accept"]').classList.contains('primary'));
    eq('the composer asks for feedback', T.doc.getElementById('agent-input').placeholder, 'Send feedback to decline this request');

    // A second, newer approval: the bar keeps the oldest and counts.
    for (const e of opened(tool('toolu_2', 'Write', { file_path: '/wt/a/x.txt', content: 'hello' }, 'file_change'),
      approval('toolu_2', 'Write', { kind: 'file_change', created_at: at(5000), reason: 'Writes outside the plan' }), 5000)) live(stream, e);
    T.flushFrames();
    eq('"1 of 2"', bar.querySelector('.agent-request-count').textContent, '1 of 2');
    eq('still the oldest', bar.querySelector('.agent-request-title').textContent, 'Command approval');
    const write = T.$('#agent-log .agent-approval[data-request="request:claude:toolu_2"]');
    eq('a file change shows its path', write.querySelector('.agent-request-value').textContent, '/wt/a/x.txt');
    eq('and the proposed text', write.querySelector('.agent-request-code').textContent, 'hello');
    eq('and the reason', write.querySelector('.agent-request-reason').textContent, 'Writes outside the plan');

    // The fixture's own resolution (from another browser or crow approve).
    live(stream, events[upto + 1]);
    T.flushFrames();
    check('the row closes', !T.$('#agent-log .agent-approval[data-request="request:claude:toolu_01ApproveGit1"]'));
    const done = T.$('#agent-log .agent-request-done');
    eq('and shows the outcome', done && done.querySelector('.agent-chip-outcome').textContent, 'Always allowed');
    eq('the bar moves on to the next', bar.querySelector('.agent-request-title').textContent, 'File change approval');
    check('without a count', !bar.querySelector('.agent-request-count'));
    for (const e of events.slice(upto + 2)) live(stream, e);
    T.flushFrames();
    eq('the outcome stays once the call has run', T.$('#agent-log .agent-request-done .agent-chip-outcome').textContent, 'Always allowed');
  }

  // -------------------------------------------------------------------------
  console.log('\nThe "…" menu, with and without the suppressed rule:');
  {
    const T = load();
    await open(T, [started, ...opened(tool('a', 'Bash', { command: 'make' }, 'command'), approval('a', 'Bash', { kind: 'command' }))]);
    const bar = T.doc.getElementById('agent-request-bar');
    const toggle = bar.querySelector('.agent-request-more-btn');
    const menu = bar.querySelector('.agent-request-menu');
    eq('labelled', toggle.getAttribute('aria-label'), 'More approval options');
    check('closed at first', menu.hidden);
    eq('holds Always allow and Cancel', [...menu.querySelectorAll('button')].map((b) => b.textContent),
      ['Always allow this session', 'Cancel']);
    T.click(toggle);
    check('opens on tap', !menu.hidden && toggle.getAttribute('aria-expanded') === 'true');
    T.doc.body.dispatchEvent(new T.window.Event('pointerdown', { bubbles: true }));
    check('closes on a tap outside', menu.hidden && toggle.getAttribute('aria-expanded') === 'false');
    T.click(toggle);
    T.key(T.doc.body, { key: 'Escape' });
    check('and on Escape', menu.hidden);

    const S = load();
    await open(S, [started, ...opened(tool('b', 'Bash', { command: 'make' }, 'command'),
      approval('b', 'Bash', { kind: 'command', offered_decisions: ['accept', 'decline', 'cancel'] }))]);
    eq('suppressed: only Cancel', [...S.$$('#agent-request-bar .agent-request-menu button')].map((b) => b.textContent), ['Cancel']);
    const N = load();
    await open(N, [started, ...opened(tool('c', 'Bash', { command: 'make' }, 'command'),
      approval('c', 'Bash', { kind: 'command', offered_decisions: undefined }))]);
    check('nothing offered beyond the pair: no menu', !N.$('#agent-request-bar .agent-request-more-btn'));
  }

  // -------------------------------------------------------------------------
  console.log('\nEach decision goes through approve with a fresh command id:');
  {
    const T = load();
    const stream = await open(T, [started]);
    const decisions = [['accept', null], ['accept_for_session', 'Always allow this session'], ['decline', null], ['cancel', 'Cancel']];
    const ids = [];
    for (const [i, [decision, menuLabel]] of decisions.entries()) {
      const id = 'd' + i;
      for (const e of opened(tool(id, 'Bash', { command: 'echo ' + i }, 'command'), approval(id, 'Bash', { kind: 'command' }))) live(stream, e);
      T.flushFrames();
      const card = T.$('#agent-log .agent-approval[data-request="request:claude:' + id + '"]');
      let button;
      if (menuLabel) {
        T.click(card.querySelector('.agent-request-more-btn'));
        button = [...card.querySelectorAll('.agent-request-menu button')].find((b) => b.textContent === menuLabel);
      } else {
        button = card.querySelector('[data-decision="' + decision + '"]');
      }
      T.click(button);
      await settle();
      const call = T.called('approve').at(-1);
      eq(decision + ': the params', { ...call.params, command_id: undefined },
        { session_id: SESSION, request_id: 'request:claude:' + id, decision, command_id: undefined });
      check(decision + ': a UUID command id', UUID.test(call.params.command_id));
      ids.push(call.params.command_id);
      T.flushFrames();
      const outcome = T.$('#agent-log .agent-request-done[data-item-id="item:claude:' + id + '"] .agent-chip-outcome');
      eq(decision + ': the row shows the outcome at once', outcome && outcome.textContent,
        ['Approved', 'Always allowed', 'Declined', 'Cancelled'][i]);
    }
    eq('four clicks, four ids', new Set(ids).size, 4);

    // In flight: buttons disabled, a second click ignored.
    let release;
    T.server.approve = () => new Promise((r) => { release = r; });
    for (const e of opened(tool('slow', 'Bash', { command: 'sleep 1' }, 'command'), approval('slow', 'Bash', { kind: 'command' }))) live(stream, e);
    T.flushFrames();
    const card = T.$('#agent-log .agent-approval[data-request="request:claude:slow"]');
    const before = T.called('approve').length;
    T.click(card.querySelector('[data-decision="accept"]'));
    await settle();
    check('every button of it disabled while in flight',
      T.$$('[data-request-id="request:claude:slow"]').every((b) => b.disabled));
    eq('the row says so', card.querySelector('.agent-request-state').textContent, 'Sending…');
    T.click(T.$('#agent-request-bar [data-decision="accept"]'));
    await settle();
    eq('a second click sends nothing', T.called('approve').length, before + 1);
    release({});
    await settle();
    T.flushFrames();
    check('then it closes', !T.$('#agent-log .agent-approval[data-request="request:claude:slow"]'));

    // A refused answer re-enables the buttons and says why.
    T.server.approve = () => { throw new Error('Request isn\'t live'); };
    for (const e of opened(tool('no', 'Bash', { command: 'ls' }, 'command'), approval('no', 'Bash', { kind: 'command' }))) live(stream, e);
    T.flushFrames();
    T.click(T.$('#agent-log .agent-approval[data-request="request:claude:no"] [data-decision="accept"]'));
    await settle();
    const err = T.$('#agent-log .agent-approval[data-request="request:claude:no"] .agent-request-error');
    eq('the error shows', err.textContent, 'Couldn’t send: Request isn\'t live');
    check('and the buttons work again', !T.$('#agent-log .agent-approval[data-request="request:claude:no"] [data-decision="accept"]').disabled);
  }

  // -------------------------------------------------------------------------
  console.log('\nDecline feedback from the composer:');
  {
    const T = load();
    await open(T, [started, ...opened(tool('ls', 'Bash', { command: 'ls' }, 'command'), approval('ls', 'Bash', { kind: 'command' }))]);
    T.type('use ls -la instead');
    T.setAttachments([{ media_type: 'image/png' }]);
    await T.sendAgentMessage();
    eq('an image is refused', T.doc.getElementById('agent-send-error').textContent, 'Send approval feedback without attachments.');
    eq('nothing sent', T.called('approve').length + T.called('send').length, 0);
    eq('the draft is kept', T.doc.getElementById('agent-input').value, 'use ls -la instead');
    T.setAttachments([]);
    await T.sendAgentMessage();
    const call = T.called('approve')[0];
    eq('it declines the approval with the text as feedback', { ...call.params, command_id: undefined },
      { session_id: SESSION, request_id: 'request:claude:ls', decision: 'decline', command_id: undefined, feedback: 'use ls -la instead' });
    eq('not as a message', T.called('send').length, 0);
    eq('the composer is cleared', T.doc.getElementById('agent-input').value, '');
    check('the error is gone', T.doc.getElementById('agent-send-error').hidden);
    T.flushFrames();
    eq('the placeholder is back', T.doc.getElementById('agent-input').placeholder, 'Message the agent…');
  }

  // -------------------------------------------------------------------------
  console.log('\nA two-question flow:');
  {
    const T = load({ platform: 'MacIntel' });
    const q = questionEvents('ask');
    const stream = await open(T, [started]);
    T.type('an unsent message');
    for (const e of q.events) live(stream, e);
    T.flushFrames();
    const input = T.doc.getElementById('agent-input');
    const send = T.doc.getElementById('agent-send');
    const prev = T.doc.getElementById('agent-prev');
    const panel = T.doc.getElementById('agent-question');
    check('a panel above the composer', !panel.hidden && panel.nextElementSibling === T.doc.getElementById('agent-composer'));
    eq('"1/2"', panel.querySelector('.agent-question-progress').textContent, '1/2');
    eq('its header', panel.querySelector('.agent-question-header').textContent, 'Color');
    eq('its text', panel.querySelector('.agent-question-text').textContent, 'Which color?');
    eq('options with descriptions', [...panel.querySelectorAll('.agent-question-option')].map((b) => b.textContent),
      ['1Redwarm', '2Bluecool', '3Green']);
    check('no Dismiss for a live question', !panel.querySelector('.agent-question-dismiss'));
    eq('the placeholder', input.placeholder, 'Type your own answer, or leave this blank to use the selected option');
    eq('the composer holds this question\'s answer, not the draft', input.value, '');
    eq('the send button reads Next', send.textContent, 'Next');
    check('no Previous on the first', prev.hidden);

    // A bare digit outside a text field picks; the pick advances after 200 ms.
    T.key(T.doc.body, { key: '2', code: 'Digit2' });
    check('2 picks Blue', panel.querySelector('.agent-question-option.selected').textContent.includes('Blue'));
    eq('the advance waits 200 ms', T.advanceTimers(), 1);
    eq('still on 1/2', panel.querySelector('.agent-question-progress').textContent, '1/2');
    T.runTimers(200);
    eq('then 2/2', panel.querySelector('.agent-question-progress').textContent, '2/2');
    eq('the last reads Submit answers', send.textContent, 'Submit answers');
    check('Previous shows', !prev.hidden);

    // Multi-select: in the composer a bare digit and Option+digit type
    // (on macOS Option+1 is ¡); Ctrl+digit picks.
    const plain = T.key(input, { key: '1', code: 'Digit1' });
    check('a bare digit in the composer types', !plain.defaultPrevented && !panel.querySelector('.agent-question-option.selected'));
    const opt = T.key(input, { key: '¡', code: 'Digit1', altKey: true });
    check('Option+1 types ¡ on macOS', !opt.defaultPrevented && !panel.querySelector('.agent-question-option.selected'));
    T.key(input, { key: '1', code: 'Digit1', ctrlKey: true });
    T.key(input, { key: '3', code: 'Digit3', ctrlKey: true });
    eq('Ctrl+1 and Ctrl+3 toggle S and L', [...panel.querySelectorAll('.agent-question-option.selected')].map((b) => b.textContent), ['1S', '3L']);
    T.key(input, { key: '1', code: 'Digit1', ctrlKey: true });
    eq('toggling S off', [...panel.querySelectorAll('.agent-question-option.selected')].map((b) => b.textContent), ['3L']);
    eq('no auto-advance for a multi-select', T.advanceTimers(), 0);
    T.type('XL');

    // Previous keeps both answers.
    T.click(prev);
    eq('Previous goes back', panel.querySelector('.agent-question-progress').textContent, '1/2');
    check('with Blue still picked', panel.querySelector('.agent-question-option.selected').textContent.includes('Blue'));
    T.type('Purple');
    await T.sendAgentMessage();
    eq('Next', panel.querySelector('.agent-question-progress').textContent, '2/2');
    eq('the typed answer comes back', input.value, 'XL');

    await T.sendAgentMessage();
    const call = T.called('answer-question')[0];
    eq('Submit answers as data', { ...call.params, command_id: undefined }, {
      session_id: SESSION, request_id: q.req.request_id, command_id: undefined,
      answers: [{ selected: [], other: 'Purple' }, { selected: [2], other: 'XL' }],
    });
    check('with a fresh command id', UUID.test(call.params.command_id));
    T.flushFrames();
    check('the panel closes', panel.hidden);
    eq('the message draft comes back', input.value, 'an unsent message');
    // Back to the message composer: the turn still runs, so Send steers
    // (agent-composer.js, crow#1631).
    eq('the send button is the message composer\'s again', send.getAttribute('aria-label'), 'Steer message');
    // crowd's event carries the answers keyed by question id.
    live(stream, resolvedEv(q.req, { decision: 'accept', answers: { q1: ['Purple'], q2: ['L', 'XL'] } }));
    T.flushFrames();
    const done = T.$('#agent-log .agent-request-done[data-item-id="' + q.item.item_id + '"]');
    eq('the row says Answered', done.querySelector('.agent-chip-outcome').textContent, 'Answered');
    check('with the answers, multi-select joined', done.textContent.includes('L, XL'));

    // The answers as the runtime takes them, from the pure helper.
    eq('a pick, picks and typed text', T.agentQuestionAnswers({ questions: QUESTIONS },
      { picks: { q1: ['Green'], q2: ['S', 'M'] }, typed: {} }), [{ selected: [2] }, { selected: [0, 1] }]);
  }

  // -------------------------------------------------------------------------
  console.log('\nClosing the view mid-answer keeps both the draft and the answer:');
  {
    const T = load();
    const q = questionEvents('keep');
    const stream = await open(T, [started]);
    T.type('my draft');
    for (const e of q.events) live(stream, e);
    T.flushFrames();
    T.type('Teal');
    T.closeAgentSession();
    eq('the message draft is saved, not the answer', T.agentDrafts.get(SESSION), 'my draft');
    const again = await open(T, [started, ...q.events]);
    check('reopened on a new stream', again !== stream);
    eq('the typed answer comes back', T.doc.getElementById('agent-input').value, 'Teal');
  }

  // -------------------------------------------------------------------------
  console.log('\nAlt+digit picks in the composer off macOS:');
  {
    const T = load({ platform: 'Linux x86_64' });
    const q = questionEvents('alt');
    await open(T, [started, ...q.events]);
    const input = T.doc.getElementById('agent-input');
    const ctrl = T.key(input, { key: '2', code: 'Digit2', ctrlKey: true });
    check('Ctrl+2 is left alone', !ctrl.defaultPrevented && !T.$('#agent-question .agent-question-option.selected'));
    const alt = T.key(input, { key: '2', code: 'Digit2', altKey: true });
    check('Alt+2 picks Blue', alt.defaultPrevented
      && T.$('#agent-question .agent-question-option.selected').textContent.includes('Blue'));
  }

  // -------------------------------------------------------------------------
  console.log('\nOne question: Submit answer, and an unanswered Next is refused:');
  {
    const T = load();
    const one = {
      request_id: 'request:claude:one', item_id: 'item:claude:one', turn_id: TURN, kind: 'user_input', status: 'pending',
      response_capability: { type: 'live', supports_feedback: false }, created_at: at(0), tool_name: 'AskUserQuestion',
      questions: [QUESTIONS[0]],
    };
    await open(T, [started, ...opened(tool('one', 'AskUserQuestion', { questions: [] }, 'question'), one)]);
    eq('Submit answer', T.doc.getElementById('agent-send').textContent, 'Submit answer');
    await T.sendAgentMessage();
    eq('nothing picked: nothing sent', T.called('answer-question').length, 0);
    eq('and it says so', T.$('#agent-question .agent-request-error').textContent, 'Pick an option or type an answer.');
    T.key(T.doc.body, { key: '1', code: 'Digit1' });
    eq('a pick on the last question doesn\'t submit by itself', [T.advanceTimers(), T.called('answer-question').length], [0, 0]);
    // Enter on a desktop sends.
    T.key(T.doc.getElementById('agent-input'), { key: 'Enter' });
    await settle();
    eq('Enter submits', T.called('answer-question')[0].params.answers, [{ selected: [0] }]);
  }

  // -------------------------------------------------------------------------
  console.log('\nAn interrupted turn closes an open question as cancelled:');
  {
    const T = load();
    const q = questionEvents('cut');
    const stream = await open(T, [started, ...q.events]);
    check('the panel is open', !T.doc.getElementById('agent-question').hidden);
    live(stream, ev('request.resolved', Object.assign({}, q.req, { status: 'cancelled', decision: 'cancel', resolved_at: at(3000) }), 3000));
    live(stream, ev('turn.completed', { turn_id: TURN, status: 'interrupted' }, 3000));
    T.flushFrames();
    check('the panel closes', T.doc.getElementById('agent-question').hidden);
    eq('the composer is a composer again', T.doc.getElementById('agent-input').placeholder, 'Message the agent…');
    const chip = T.$('#agent-log .agent-request-done .agent-chip-outcome');
    eq('the row says Cancelled', chip && chip.textContent, 'Cancelled');
  }

  // -------------------------------------------------------------------------
  console.log('\nA request that isn\'t live:');
  {
    const T = load();
    await open(T, [started, ...opened(tool('old', 'Bash', { command: 'make' }, 'command'),
      approval('old', 'Bash', { kind: 'command', response_capability: { type: 'message' } }))]);
    const card = T.$('#agent-log .agent-approval');
    eq('says the agent process is gone', card.querySelector('.agent-request-state').textContent,
      'The agent process is gone. Stop or restart the run to respond.');
    check('every button disabled', T.$$('[data-request-id="request:claude:old"]').every((b) => b.disabled));
    T.click(card.querySelector('[data-decision="accept"]'));
    await settle();
    eq('a click sends nothing', T.called('approve').length, 0);
    eq('the composer sends messages as usual', T.doc.getElementById('agent-input').placeholder, 'Message the agent…');

    // The fixture's question after a restart: answer by message, or dismiss.
    const Q = load();
    const events = fixture('question-after-restart');
    const upto = events.findIndex((e) => e.type === 'request.opened' && e.payload.response_capability.type === 'message');
    await open(Q, events.slice(0, upto + 1));
    const panel = Q.doc.getElementById('agent-question');
    check('the panel shows its options', !panel.hidden && panel.querySelectorAll('.agent-question-option').length === 2);
    check('with a Dismiss button', !!panel.querySelector('.agent-question-dismiss'));
    Q.key(Q.doc.body, { key: '2', code: 'Digit2' });
    eq('Submit answer', Q.doc.getElementById('agent-send').textContent, 'Submit answer');
    await Q.sendAgentMessage();
    eq('no answer-question for it', Q.called('answer-question').length, 0);
    eq('sent as an ordinary message, "<header>: <answer>"', Q.called('send')[0].params,
      { session_id: SESSION, text: 'Web file: Keep both', raw: true });
    Q.flushFrames();
    check('the panel closes', panel.hidden);
    eq('the row says so', Q.$('#agent-log .agent-request-done .agent-chip-outcome').textContent, 'Answered by message');
    eq('one line per question', Q.agentQuestionMessage({ questions: QUESTIONS }, { picks: { q1: ['Red'], q2: ['S', 'L'] }, typed: {} }),
      'Color: Red\nSizes: S, L');

    const D = load();
    await open(D, events.slice(0, upto + 1));
    D.click(D.$('#agent-question .agent-question-dismiss'));
    D.flushFrames();
    check('Dismiss closes it', D.doc.getElementById('agent-question').hidden);
    eq('and sends nothing', D.called('send').length, 0);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe plan approval:');
  {
    const T = load();
    const plan = '# Plan\n\n1. Read the code\n2. Fix it';
    const item = tool('plan', 'ExitPlanMode', { plan }, 'other');
    const req = approval('plan', 'ExitPlanMode', { offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'] });
    await open(T, [started, ...opened(item, req)]);
    const card = T.$('#agent-log .agent-plan');
    eq('titled Plan approval', card.querySelector('.agent-request-title').textContent, 'Plan approval');
    const body = card.querySelector('.agent-request-plan');
    check('the plan is in its own scrolling box', !!body && /overflow-y:\s*auto/.test(CSS.slice(CSS.indexOf('.agent-request-plan {'))));
    check('the plan\'s text is there', body.textContent.includes('Read the code') && body.textContent.includes('Fix it'));
    eq('Keep planning and Approve, nothing else', [...card.querySelectorAll('.agent-request-actions button')].map((b) => b.textContent),
      ['Keep planning', 'Approve']);
    T.click(card.querySelector('[data-decision="decline"]'));
    await settle();
    eq('Keep planning declines', T.called('approve')[0].params.decision, 'decline');
    const U = load();
    await open(U, [started, ...opened(item, req)]);
    U.type('add tests first');
    await U.sendAgentMessage();
    eq('feedback keeps planning with it', [U.called('approve')[0].params.decision, U.called('approve')[0].params.feedback],
      ['decline', 'add tests first']);
    const V = load();
    await open(V, [started, ...opened(item, req)]);
    V.click(V.$('#agent-request-bar [data-decision="accept"]'));
    await settle();
    eq('Approve accepts (the runner applies its mode change)', V.called('approve')[0].params.decision, 'accept');
  }

  // -------------------------------------------------------------------------
  console.log('\nIts own code, and a phone:');
  {
    const src = fs.readFileSync(path.join(WEB, 'agent-requests.js'), 'utf8');
    const chat = fs.readFileSync(path.join(WEB, 'chat.js'), 'utf8');
    const chatFns = [...chat.matchAll(/^(?:async\s+)?function\s+([A-Za-z0-9_$]+)/gm)].map((m) => m[1]);
    const used = chatFns.filter((name) => new RegExp('\\b' + name.replace(/\$/g, '\\$') + '\\s*\\(').test(src));
    eq('agent-requests.js calls nothing from chat.js', used, []);
    const index = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');
    check('it loads after agent-view.js', index.indexOf('/agent-requests.js') > index.indexOf('/agent-view.js'));
    const phone = CSS.slice(CSS.indexOf('@media (max-width: 720px), (pointer: coarse)'));
    check('approval buttons, options, Dismiss and Previous are 44px on phones',
      /\.agent-request-btn, \.agent-question-option, \.agent-question-dismiss, \.agent-prev \{ min-height: 44px; \}/.test(phone));
    check('the answer field is 16px, so iOS doesn\'t zoom', /\.compose-box > textarea \{ font-size: 16px/.test(fs.readFileSync(path.join(WEB, 'app.css'), 'utf8')));
    check('the bar and panel sit in the view\'s column, above the composer',
      /\.agent-question \{[^}]*max-height: 45vh/.test(CSS));
    // A tap opens the menu and a tap elsewhere closes it, on a touch screen too.
    const T = load({ coarse: true });
    await open(T, [started, ...opened(tool('m', 'Bash', { command: 'make' }, 'command'), approval('m', 'Bash', { kind: 'command' }))]);
    const toggle = T.$('#agent-request-bar .agent-request-more-btn');
    T.click(toggle);
    check('tap opens the menu', !T.$('#agent-request-bar .agent-request-menu').hidden);
    T.click(T.doc.getElementById('agent-log'));
    check('tap outside closes it', T.$('#agent-request-bar .agent-request-menu').hidden);
  }

  // -------------------------------------------------------------------------
  console.log('\nA settled approval whose call a later snapshot no longer holds (crow#1873 review):');
  {
    // A long disconnect: the view starts over from a snapshot far ahead.
    // The approval settled earlier adds no row of its own, as before the
    // SDK view drew requests with no call.
    const T = load();
    const item = Object.assign(tool('b', 'Bash', { command: 'make build' }, 'command'), { status: 'completed', completed_at: at(2000) });
    const req = approval('b', 'Bash', { kind: 'command' });
    const stream = await open(T, [started, ...opened(item, req), resolvedEv(req, { decision: 'accept' }, 1000)]);
    const chip = T.$('#agent-log .agent-request-done[data-item-id="' + item.item_id + '"] .agent-chip-outcome');
    eq('the call\'s row reads the approval', chip && chip.textContent, 'Approved');
    const later = { item_id: 'item:claude:later', turn_id: 'turn:claude:later', kind: 'assistant_message', status: 'completed',
      text: 'Much later.', started_at: at(3600000), completed_at: at(3600000) };
    seq += 5000;
    stream.awaiting = true;
    stream.handlers.onSnapshot({ status: null, items: [later], turns: [], tasks: [], has_more_before: true,
      snapshot_session_seq: seq, open_requests: [], request_items: [], request_items_left_out: [] }, stream);
    stream.awaiting = false;
    stream.handlers.onSync(stream);
    T.flushFrames();
    check('the approval adds no row of its own', !T.$('#agent-log [data-item-id="request:' + req.request_id + '"]')
      && !T.$('#agent-log .agent-request-done'));
  }

  console.log(failed ? `\n${failed} failed` : '\nall passed');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
