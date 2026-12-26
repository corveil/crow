const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// The small first page of an SDK session. Runs the real agent-stream.js,
// agent-view.js and agent-history.js together against a fake crowd that pages
// a session by bytes as crowd does, and a fake scroll box, and checks:
//   - opening asks for a small page (`max_bytes`), and only a stream that
//     never opened does: a cursor, or a `too_large` reset, gets the full one;
//   - why: a call that finished while the view was away, and sits below a
//     small page, would stay drawn as running;
//   - a tall window fills itself without a scroll, and scrolling to the top
//     reaches the start with no gap, no duplicate and no jump;
//   - older pages grow on a quick link, shrink on a slow one, and start small
//     again after a failure;
//   - a running call, a background task's call and an open approval above the
//     first page show at once, and end in their place;
//   - older pages that load by themselves leave the running turn the latest,
//     so the composer keeps Stop;
//   - an item larger than the page comes whole; a crowd that ignores
//     `max_bytes` works; a drop during the first page asks for it again.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  onAgentStreamFrame: (m, p) => onAgentStreamFrame(m, p),
  onAgentStreamsReopened: () => onAgentStreamsReopened(),
  FIRST: AGENT_FIRST_PAGE_BYTES, MAX: AGENT_MAX_PAGE_BYTES,
  get agentView() { return agentView; },
  set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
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
};
`;

const CSS = fs.readFileSync(path.join(WEB, 'agent-view.css'), 'utf8');
const MARKUP = `<!doctype html><html><head><style>${CSS}</style></head><body>
  <div id="app"><button id="back-to-sidebar"></button><aside id="sidebar"></aside>
    <main id="detail"><header id="detail-header"></header><div id="detail-artifacts"></div>
      <div id="detail-recordings"></div><div id="tabbar"></div>
      <div id="terminal-wrap"><div id="terminal"></div></div><div id="board"></div>
      <div id="detail-empty"><img class="empty-brand"><div class="empty-msg">Select a session</div></div>
    </main></div>
  <div id="statusbar"></div><div id="session-switcher" hidden></div>
</body></html>`;
const SID = 'sess-sdk';
const SDK = { id: SID, name: 'sdk-one', status: 'active', kind: 'work', agent_kind: 'claude-code', agent_runtime: 'sdk',
  worktree_path: '/wt/a' };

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
const at = (ms) => new Date(Date.UTC(2026, 11, 25, 12, 0, 0) + ms).toISOString();

// A session as crowd stores it. `put` upserts an item (a new one takes the
// next ordinal) as one event. `honours: false` is a crowd without `max_bytes`.
function fakeCrowd({ honours = true } = {}) {
  const c = {
    seq: 0, items: [], turns: new Map(), tasks: [], requests: [], calls: [], down: false, hold: null, delay: 0,
    // Open items crowd had no room for: named, not sent.
    noRoom: new Set(),
    put(item) {
      c.seq += 1;
      const held = c.items.find((r) => r.item.item_id === item.item_id);
      if (held) { held.item = item; held.updated_session_seq = c.seq; } else {
        c.items.push({ item, ordinal: c.items.length + 1, updated_session_seq: c.seq });
      }
      if (!c.turns.has(item.turn_id)) {
        c.turns.set(item.turn_id, { turn_id: item.turn_id, status: 'running', started_at: at(0), ordinal: c.turns.size + 1 });
      }
      return { type: 'item.upserted', session_seq: c.seq, payload: item };
    },
    page(params, newest) {
      const max = honours && params.max_bytes ? params.max_bytes : 1 << 20;
      const before = params.before_ordinal || Infinity;
      const out = [];
      let bytes = 0;
      let more = false;
      for (const r of c.items.filter((x) => x.ordinal < before && !x.item.parent_item_id).reverse()) {
        const size = JSON.stringify(r.item).length;
        if (out.length >= 200 || (out.length && bytes + size > max)) { more = true; break; }
        bytes += size;
        out.unshift(r);
      }
      const first = out.length ? out[0].ordinal : Infinity;
      const beside = (id) => c.items.filter((r) => r.item.item_id === id && r.ordinal < first);
      const live = new Set(c.tasks.filter((t) => t.status === 'running').map((t) => t.item_id));
      const asked = newest ? c.requests.flatMap((r) => beside(r.item_id)) : [];
      const open = newest && honours ? c.items.filter((r) => r.ordinal < first && !c.noRoom.has(r.item.item_id)
        && (r.item.status === 'running' || live.has(r.item.item_id))) : [];
      // As the store does: only the turns of what it sends, oldest first.
      const sent = new Set([...out, ...asked, ...open].map((r) => r.item.turn_id));
      return {
        items: out, turns: [...c.turns.values()].filter((t) => sent.has(t.turn_id)),
        open_requests: newest ? c.requests : [], tasks: c.tasks, request_items: asked, open_items: open,
        open_items_left_out: newest && honours ? [...c.noRoom] : [],
        has_more_before: more, before_ordinal: more ? first : null, thread_id: 'main', snapshot_session_seq: c.seq,
        bytes,
      };
    },
    async rpc(method, params) {
      c.calls.push({ method, params });
      const answer = () => (method === 'agent-events-subscribe'
        ? { session_id: SID, mode: 'snapshot', high_water: c.seq, pruned_through: 0, snapshot: c.page(params, true) }
        : c.page(params, false));
      if (method === 'agent-events-subscribe' || method === 'get-agent-snapshot') {
        if (c.hold) await c.hold;
        if (c.down) throw new Error('connection closed');
        c.clock += c.delay;
        return answer();
      }
      if (method === 'list-sessions') return { sessions: [SDK] };
      if (method === 'list-terminals') return { terminals: [] };
      return {};
    },
    clock: 0,
  };
  c.asked = (m) => c.calls.filter((x) => x.method === m).map((x) => x.params);
  c.subscribes = () => c.asked('agent-events-subscribe');
  c.pages = () => c.asked('get-agent-snapshot');
  return c;
}

const ROW = 50;
function load(crowd, height) {
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 1;
  window.clearInterval = () => {};
  const timers = [];
  window.setTimeout = (fn) => { timers.push(fn); return timers.length; };
  window.clearTimeout = (id) => { timers[id - 1] = null; };
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.HTMLElement.prototype.scrollIntoView = function () {};
  Object.defineProperty(window.performance, 'now', { configurable: true, value: () => crowd.clock });
  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.setRpc(crowd.rpc);
  T.sessions = [SDK];
  T.sessionsLoaded = true;
  T.retry = () => { for (const fn of timers.splice(0)) if (fn) fn(); };
  // Renders and answers until nothing is left to do.
  T.settle = async () => {
    for (let i = 0; i < 400; i++) {
      await tick();
      if (frames.length) { while (frames.length) frames.shift()(); i = Math.min(i, 380); }
    }
  };
  T.open = async () => {
    const opening = T.selectSession(SID);
    const lg = T.doc.getElementById('agent-log') || await (async () => { await tick(); return T.doc.getElementById('agent-log'); })();
    let top = 0;
    const total = () => lg.children.length * ROW;
    Object.defineProperty(lg, 'scrollTop', { configurable: true, get: () => top,
      set: (v) => { top = Math.max(0, Math.min(v, Math.max(0, total() - height))); } });
    Object.defineProperty(lg, 'scrollHeight', { configurable: true, get: total });
    Object.defineProperty(lg, 'clientHeight', { configurable: true, get: () => height });
    const rect = window.HTMLElement.prototype.getBoundingClientRect;
    window.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this === lg) return { top: 0, bottom: height, height };
      if (this.parentNode !== lg) return rect.call(this);
      const y = [...lg.children].indexOf(this) * ROW - top;
      return { top: y, bottom: y + ROW, height: ROW };
    };
    T.log = lg;
    await opening;
    await T.settle();
  };
  T.scrollTo = async (v) => { T.log.scrollTop = v; T.log.dispatchEvent(new window.Event('scroll')); await T.settle(); };
  // A live event, as crowd pushes it.
  T.push = async (event, prev) => {
    T.onAgentStreamFrame('agent-event', { session_id: SID, session_seq: event.session_seq, prev_session_seq: prev, event });
    await T.settle();
  };
  T.reset = async (reason) => { T.onAgentStreamFrame('agent-events-reset', { session_id: SID, reason }); await T.settle(); };
  T.messages = () => [...T.log.querySelectorAll('.agent-msg')].map((n) => n.dataset.itemId);
  T.ids = () => [...T.log.querySelectorAll('[data-item-id]')].map((n) => n.dataset.itemId);
  return T;
}

// A reply about `kb` KB long, each in its own finished turn.
const reply = (n, kb = 4) => ({ item_id: 'a' + n, turn_id: 't' + n, kind: 'assistant_message', status: 'completed',
  text: 'Reply ' + n + ' ' + 'x'.repeat(kb * 1024) });
const bash = (id, turn, status) => ({ item_id: id, turn_id: turn, kind: 'tool_call', status, tool_name: 'Bash',
  tool_kind: 'command', input: { command: 'make ' + id }, output_text: status === 'completed' ? 'done' : null });
const range = (from, to) => Array.from({ length: to - from + 1 }, (_, i) => from + i);
const replies = (from, to) => range(from, to).map((n) => 'a' + n);
function fill(c, from, to, kb) {
  for (const n of range(from, to)) {
    c.put(reply(n, kb));
    Object.assign(c.turns.get('t' + n), { status: 'completed', ended_at: at(1000), duration_ms: 1000 });
  }
}

(async () => {
  console.log('Opening asks for a small page, and a phone needs no more:');
  {
    const c = fakeCrowd();
    fill(c, 1, 300);
    const T = load(c, 200);
    await T.open();
    eq('the subscribe asks for the first page\'s size, with no cursor',
      c.subscribes().map((p) => [p.max_bytes, 'after_session_seq' in p]), [[T.FIRST, false]]);
    eq('that page is on screen', T.messages(), replies(300 - T.messages().length + 1, 300));
    check('it is a small part of the session', T.messages().length < 20);
    eq('two screens and more: nothing else is asked for', c.pages().length, 0);
    eq('at the bottom', T.log.scrollTop, T.log.children.length * ROW - 200);
  }

  console.log('\nA tall window fills itself, without a scroll:');
  {
    const c = fakeCrowd();
    fill(c, 1, 300);
    const T = load(c, 1400);
    await T.open();
    check('older pages were asked for', c.pages().length > 0);
    check('until a screen above the reader is loaded', T.log.scrollTop > T.log.clientHeight);
    eq('the reader stays at the bottom', T.log.scrollTop, T.log.children.length * ROW - 1400);
    eq('no gap, no duplicate', T.messages(), replies(300 - T.messages().length + 1, 300));
    const asked = c.pages().length;
    await T.settle();
    eq('and then it stops', c.pages().length, asked);
  }

  console.log('\nScrolling to the top reaches the start: no gap, no duplicate, no jump:');
  {
    const c = fakeCrowd();
    fill(c, 1, 300);
    const T = load(c, 200);
    await T.open();
    let jumps = 0;
    for (let i = 0; i < 200 && !T.log.querySelector('.agent-history.start'); i++) {
      // The first row on screen, and how far it is from the top of the box.
      T.log.scrollTop = 120;
      const at0 = Math.floor(T.log.scrollTop / ROW);
      const row = T.log.children[at0];
      const y = at0 * ROW - T.log.scrollTop;
      await T.scrollTo(120);
      if ([...T.log.children].indexOf(row) * ROW - T.log.scrollTop !== y) jumps += 1;
    }
    eq('every message once, in order', T.messages(), replies(1, 300));
    eq('what was on screen never moved', jumps, 0);
    const sizes = c.pages().map((p) => p.max_bytes);
    eq('pages double on a quick link, up to a full one', sizes.slice(0, 5),
      [T.FIRST, T.FIRST * 2, T.FIRST * 4, T.FIRST * 8, T.MAX]);
    check('never past it', Math.max(...sizes) === T.MAX);
  }

  console.log('\nOlder pages follow the link:');
  {
    const c = fakeCrowd();
    fill(c, 1, 300);
    const T = load(c, 200);
    await T.open();
    const last = () => c.pages().at(-1).max_bytes / T.FIRST;
    await T.scrollTo(120); // quick: the next is 2x
    await T.scrollTo(120);
    eq('quick, so twice', last(), 2);
    c.delay = 3000;
    await T.scrollTo(120);
    eq('and twice again', last(), 4);
    c.delay = 6000;
    await T.scrollTo(120);
    eq('neither quick nor slow: as it was', last(), 4);
    await T.scrollTo(120);
    eq('slow: half', last(), 2);
    c.delay = 0;
    await T.scrollTo(120);
    await T.scrollTo(120);
    eq('quick again', last(), 2);
    c.down = true;
    await T.scrollTo(120);
    c.down = false;
    check('a failed page shows Retry', !!T.log.querySelector('.agent-history-retry'));
    T.log.querySelector('.agent-history-retry').click();
    await T.settle();
    eq('and starts small again', last(), 1);
    eq('with no gap', T.messages(), replies(300 - T.messages().length + 1, 300));
  }

  console.log('\nA view that holds items never takes a small page (the trap):');
  for (const how of ['too_large', 'reopened']) {
    const c = fakeCrowd();
    // A long call in the middle of what the view holds, still running.
    fill(c, 1, 60);
    c.put(bash('build', 't61', 'running'));
    fill(c, 62, 90, 1);
    const T = load(c, 200);
    await T.open();
    await T.scrollTo(120);
    const label = () => { const n = T.log.querySelector('[data-item-id="build"]'); return n ? n.textContent : null; };
    check(how + ': the call is held from a page, running', !!label() && !T.agentView.carried.has('build')
      && T.agentView.items.get('build').status === 'running');
    // It finishes while the view is away, and enough follows to push it below
    // a small page, though not so much that a small page shares nothing.
    c.put(bash('build', 't61', 'completed'));
    fill(c, 91, 97, 7);
    if (how === 'too_large') await T.reset('too_large');
    else { T.onAgentStreamsReopened(); await T.settle(); }
    const sub = c.subscribes().at(-1);
    check(how + ': no small page is asked for', !('max_bytes' in sub));
    if (how === 'too_large') check('a missing cursor isn\'t the sign: this one sends none', !('after_session_seq' in sub));
    const small = c.page({ max_bytes: T.FIRST }, true);
    check(how + ': a small page would have met what is held, and left the call out',
      small.items.some((r) => r.item.item_id === 'a90') && !small.items.some((r) => r.item.item_id === 'build')
        && !small.open_items.some((r) => r.item.item_id === 'build'));
    eq(how + ': the call shows how it ended', T.agentView.items.get('build').status, 'completed');
    eq(how + ': no gap', T.messages().slice(-7), replies(91, 97));
  }

  console.log('\nWhat still runs above the first page shows, and ends in its place:');
  {
    const c = fakeCrowd();
    fill(c, 1, 100);
    c.put(bash('long', 'now', 'running'));
    for (const n of range(1, 40)) c.put(Object.assign(reply(1000 + n), { turn_id: 'now' }));
    const T = load(c, 200);
    await T.open();
    check('it isn\'t in the page', !c.page({ max_bytes: T.FIRST }, true).items.some((r) => r.item.item_id === 'long'));
    check('it draws, above the page', T.ids().indexOf('long') === 0 && T.ids().length > 1);
    eq('running', T.agentView.items.get('long').status, 'running');
    const prev = c.seq;
    await T.push(c.put(bash('long', 'now', 'completed')), prev);
    eq('its end lands on it', T.agentView.items.get('long').status, 'completed');
    eq('in its place, not at the bottom', T.ids().indexOf('long'), 0);
    // With it on screen, the page goes in below it: what follows it stays.
    T.log.scrollTop = 0;
    const row = T.log.children[2];
    check('the row under it is the page\'s', !!row && row.dataset.itemId !== 'long');
    await T.scrollTo(0);
    eq('and doesn\'t move as a page goes in between', [...T.log.children].indexOf(row) * ROW - T.log.scrollTop, 2 * ROW);
    // Nor when the page brings the call itself, with what lies around it.
    let moved = 0;
    for (let i = 0; i < 60 && !T.log.querySelector('.agent-history.start'); i++) {
      T.log.scrollTop = 0;
      const under = [...T.log.children].find((n) => (n.dataset.itemId || '').startsWith('a'));
      const y = [...T.log.children].indexOf(under) * ROW;
      await T.scrollTo(0);
      if ([...T.log.children].indexOf(under) * ROW - T.log.scrollTop !== y) moved += 1;
    }
    eq('nor as the later ones do', moved, 0);
    const ids = T.ids().filter((id) => id !== 'long');
    eq('the pages between go in around it, once each', ids, replies(1, 100).concat(replies(1001, 1040)));
    eq('and it sits at its ordinal', T.ids().indexOf('long'), 100);
  }

  console.log('\nOne that ended while the view was away, never loaded from a page, isn\'t left running:');
  {
    const c = fakeCrowd();
    fill(c, 1, 5);
    c.put(bash('long', 'now', 'running'));
    fill(c, 6, 400);
    const T = load(c, 200);
    await T.open();
    check('shown running', T.agentView.carried.has('long') && T.ids().includes('long'));
    c.put(bash('long', 'now', 'completed'));
    fill(c, 401, 402);
    T.onAgentStreamsReopened();
    await T.settle();
    check('the later snapshot doesn\'t name it: it goes', !T.ids().includes('long'));
    for (let i = 0; i < 60 && !T.log.querySelector('.agent-history.start'); i++) await T.scrollTo(0);
    eq('its page brings it back as it ended', T.agentView.items.get('long').status, 'completed');
    eq('nothing missing', T.messages(), replies(1, 402));
  }

  console.log('\nOlder pages that load by themselves leave the running turn the latest:');
  for (const height of [200, 1400]) {
    const c = fakeCrowd();
    fill(c, 1, 300);
    c.put(bash('live', 'now', 'running'));
    const T = load(c, height);
    await T.open();
    const last = () => [...T.agentView.turns.keys()].at(-1);
    const stop = () => T.doc.getElementById('agent-stop');
    if (height === 1400) check('older pages loaded', c.pages().length > 0);
    eq(height + ' px: the running turn is last', last(), 'now');
    check(height + ' px: Stop is there', !!stop() && !stop().hidden);
    for (let i = 0; i < 3; i++) await T.scrollTo(0);
    check(height + ' px: and after a scroll back', !stop().hidden && last() === 'now');
    eq(height + ' px: turns in order', [...T.agentView.turns.values()].map((t) => t.ordinal),
      [...T.agentView.turns.values()].map((t) => t.ordinal).sort((a, b) => a - b));
    // A turn that starts live has no ordinal: it still follows them all.
    const prev = c.seq;
    c.put(bash('live', 'now', 'completed'));
    Object.assign(c.turns.get('now'), { status: 'completed', ended_at: at(2000) });
    await T.push({ type: 'turn.completed', session_seq: ++c.seq, payload: { turn_id: 'now', status: 'completed' } }, prev);
    check(height + ' px: over, Stop goes', stop().hidden);
    await T.push({ type: 'turn.started', session_seq: ++c.seq, payload: { turn_id: 'next', status: 'running' } }, c.seq - 1);
    await T.scrollTo(0);
    check(height + ' px: the next turn brings it back, older pages or not', !stop().hidden && last() === 'next');
  }

  console.log('\nA later snapshot with no room for a running call it names keeps it:');
  {
    const c = fakeCrowd();
    fill(c, 1, 100);
    c.put(bash('long', 'now', 'running'));
    for (const n of range(1, 40)) c.put(Object.assign(reply(1000 + n), { turn_id: 'now' }));
    const T = load(c, 200);
    await T.open();
    for (const n of range(41, 210)) c.put(Object.assign(reply(1000 + n), { turn_id: 'now' }));
    c.noRoom.add('long');
    await T.reset('too_large');
    eq('it joins what is held, with no page to fetch between', c.pages().length, 0);
    check('the snapshot doesn\'t hold it', !c.page({}, true).items.some((r) => r.item.item_id === 'long'));
    eq('it stays, running', (T.agentView.items.get('long') || {}).status, 'running');
  }

  console.log('\nAn approval older than the first page is shown and answered:');
  {
    const c = fakeCrowd();
    fill(c, 1, 50);
    c.put(bash('ask', 'now', 'waiting'));
    c.requests = [{ request_id: 'req-1', item_id: 'ask', turn_id: 'now', kind: 'command', status: 'pending',
      tool_name: 'Bash', created_at: at(0), response_capability: { type: 'live' } }];
    for (const n of range(1, 40)) c.put(Object.assign(reply(1000 + n), { turn_id: 'now' }));
    const T = load(c, 200);
    await T.open();
    const bar = T.doc.getElementById('agent-request-bar');
    check('the bar names the command', !!bar && !bar.hidden && bar.textContent.includes('make ask'));
    const approve = [...T.doc.querySelectorAll('#agent-view button')].find((b) => /^(Approve|Allow)/.test(b.textContent.trim()));
    check('and offers to approve it', !!approve);
    if (approve) approve.click();
    await T.settle();
    check('which answers that request', c.calls.some((x) => x.params && x.params.request_id === 'req-1'));
  }

  console.log('\nAn item larger than the page:');
  {
    const c = fakeCrowd();
    fill(c, 1, 30);
    fill(c, 31, 31, 300);
    const T = load(c, 200);
    await T.open();
    check('comes whole, and the view goes on past it', T.messages().at(-1) === 'a31' && T.messages().length > 1);
    eq('with no gap', T.messages(), replies(31 - T.messages().length + 1, 31));
  }

  console.log('\nA crowd that doesn\'t know max_bytes:');
  {
    const c = fakeCrowd({ honours: false });
    fill(c, 1, 300);
    const T = load(c, 200);
    await T.open();
    eq('answers with a full page, which works as before', T.messages(), replies(101, 300));
    await T.scrollTo(0);
    eq('and so do its older pages', T.messages(), replies(1, 300));
  }

  console.log('\nThe connection drops during the first page:');
  {
    const c = fakeCrowd();
    fill(c, 1, 300);
    c.down = true;
    const T = load(c, 200);
    await T.open();
    check('nothing is held', T.agentView.items.size === 0 && !T.agentView.synced);
    c.down = false;
    T.onAgentStreamsReopened();
    await T.settle();
    eq('the reconnect asks for the small page again', c.subscribes().map((p) => p.max_bytes), [T.FIRST, T.FIRST]);
    check('and shows it', T.agentView.synced && T.messages().at(-1) === 'a300');
  }

  console.log('\nThe connection drops while the window still fills:');
  {
    const c = fakeCrowd();
    fill(c, 1, 300);
    const T = load(c, 1400);
    let open;
    c.hold = new Promise((r) => { open = r; });
    const opening = T.open();
    await tick();
    // The first page comes; the next is lost with the connection.
    const real = c.rpc;
    let lost = 0;
    T.setRpc(async (m, p) => {
      if (m === 'get-agent-snapshot' && !lost) { lost += 1; c.calls.push({ method: m, params: p }); throw new Error('connection closed'); }
      return real(m, p);
    });
    c.hold = null;
    open();
    await opening;
    check('the first page stays, over a Retry row', T.messages().at(-1) === 'a300' && !!T.log.querySelector('.agent-history.error'));
    T.onAgentStreamsReopened();
    await T.settle();
    check('back, the window fills without a tap', !T.log.querySelector('.agent-history.error') && T.log.scrollTop > T.log.clientHeight);
    eq('with no gap', T.messages(), replies(300 - T.messages().length + 1, 300));
  }

  if (failed) { console.log('\n' + failed + ' failed'); process.exit(1); }
  console.log('\nall passed');
})().catch((e) => { console.error(e); process.exit(1); });
