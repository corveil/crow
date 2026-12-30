const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// crow#1635: a review on the SDK runtime opens from the Reviews board into the
// SDK session view (crow#1626), on a phone. Runs the real client scripts (the
// index.html body, so the board, sidebar and hamburger are the real markup)
// under jsdom at 390px, with a fake `subscribeAgentEvents` and a stubbed rpc:
//   - "Go to Session" on the review's card opens #agent-view, not a terminal:
//     no tabs, no "No terminal" pane, the board gone, one subscription;
//   - the phone layout holds: one pane (the sidebar hidden behind the
//     hamburger), the composer's pickers behind the options button;
//   - the header pill reads SDK and the session menu offers the way back to a
//     terminal; a terminal review still opens its terminal.
//
// jsdom applies no media queries, so the phone rules of app.css and
// agent-view.css (`max-width: 720px`) are applied unconditionally here: what a
// 390px viewport gets.
const epilogue = `
;globalThis.__t = {
  selectSession: (id, o) => selectSession(id, o),
  selectBoard: (k) => selectBoard(k),
  menuItems: (s) => sessionMenuItems(s),
  get boardData() { return boardData; },
  get selectedId() { return selectedId; },
  get sessions() { return sessions; }, set sessions(v) { sessions = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  uiConfig,
  stub() {
    ensureTerminal = function () {};
    fitTerminal = function () {};
    attachWindow = function () {};
    refreshLive = async function () {};
    refreshArtifacts = async function () {};
    detectSessionSounds = function () {};
    detectReviewSounds = function () {};
    persistSidebarCache = function () {};
  },
  setRpc(fn) { rpc = fn; },
  setSubscribe(fn) { subscribeAgentEvents = fn; },
};
`;

// The stylesheet a 390px viewport sees: every rule outside a media query, and
// the rules of each `max-width: 720px` block, with no media query around them.
function phoneCSS(file) {
  const text = fs.readFileSync(path.join(WEB, file), 'utf8');
  const sheet = new JSDOM(`<style>${text}</style>`).window.document.styleSheets[0];
  const out = [];
  for (const rule of Array.from(sheet.cssRules)) {
    if (rule.media) {
      if (/max-width:\s*720px/.test(rule.media.mediaText)) {
        for (const inner of Array.from(rule.cssRules)) out.push(inner.cssText);
      }
    } else if (rule.cssText) {
      out.push(rule.cssText);
    }
  }
  return out.join('\n');
}
const CSS = phoneCSS('app.css') + '\n' + phoneCSS('agent-view.css');

const html = fs.readFileSync(path.join(WEB, 'index.html'), 'utf8');
const BODY = html.slice(html.indexOf('<body'), html.lastIndexOf('</body>') + '</body>'.length)
  .replace(/<script[\s\S]*?<\/script>/g, '');

const PR = 'https://github.com/acme/widgets/pull/7';
const SDK_REVIEW = { id: 'rev-sdk', name: 'review-widgets-7', status: 'active', kind: 'review',
  agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: '/dev/crow-reviews/widgets-pr-7',
  links: [{ label: 'PR #7', url: PR, type: 'pr' }] };
const TERM_REVIEW = { id: 'rev-term', name: 'review-widgets-8', status: 'active', kind: 'review',
  agent_kind: 'claude-code', agent_runtime: 'terminal', worktree_path: '/dev/crow-reviews/widgets-pr-8',
  links: [{ label: 'PR #8', url: 'https://github.com/acme/widgets/pull/8', type: 'pr' }] };
const review = (n, sessionID) => ({
  id: 'r' + n, pr_number: n, title: 'Fix widget ' + n, url: 'https://github.com/acme/widgets/pull/' + n,
  repo: 'acme/widgets', author: 'octo', head_branch: 'fix-' + n, base_branch: 'main', is_draft: false,
  requested_at: new Date(Date.now() - 3600 * 1000).toISOString(), labels: [], provider: 'github',
  review_session_id: sessionID, kickoff_action: null,
});
const REVIEWS = { unseen: 0, reviews: [review(7, SDK_REVIEW.id), review(8, TERM_REVIEW.id)] };

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
const tick = () => new Promise((r) => setImmediate(r));
async function settle() { for (let i = 0; i < 15; i++) await tick(); }

function load() {
  const dom = new JSDOM(`<!doctype html><html><head><style>${CSS}</style></head>${BODY}</html>`,
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  Object.defineProperty(window, 'innerWidth', { value: 390, configurable: true });
  Object.defineProperty(window, 'innerHeight', { value: 844, configurable: true });
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.clearInterval = () => {};
  window.setTimeout = () => 0;
  window.clearTimeout = () => {};
  const frames = [];
  window.requestAnimationFrame = (fn) => { frames.push(fn); return frames.length; };
  // A phone: narrow and touch.
  window.matchMedia = (q) => ({
    matches: /coarse|max-width:\s*720px/.test(q), addListener() {}, addEventListener() {}, removeEventListener() {},
  });
  window.HTMLElement.prototype.scrollIntoView = function () {};
  window.fetch = async () => { throw new Error('offline'); };

  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.stub();
  T.window = window;
  T.doc = window.document;
  T.flushFrames = () => { while (frames.length) frames.shift()(); };

  T.streams = [];
  T.setSubscribe((sessionId, handlers) => {
    const stream = { sessionId, handlers, items: new Map(), awaiting: true, closed: false,
      unsubscribe() { stream.closed = true; } };
    T.streams.push(stream);
    return stream;
  });
  T.calls = [];
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') return { sessions: [SDK_REVIEW, TERM_REVIEW] };
    if (method === 'list-reviews') return REVIEWS;
    if (method === 'list-terminals') return { terminals: [] };
    if (method === 'get-config') return { config: JSON.stringify({ sdkRuntime: { enabled: true } }) };
    if (method === 'get-agent-options') return { model: null, effort: null, effort_levels: [], permission_mode: 'default', permission_modes: [], models: [] };
    return {};
  });
  T.sessions = [SDK_REVIEW, TERM_REVIEW];
  T.sessionsLoaded = true;
  T.uiConfig.sdkRuntimeEnabled = true;
  return T;
}

function display(T, id) {
  const n = T.doc.getElementById(id);
  return n ? T.window.getComputedStyle(n).display : null;
}
function goToSession(T, prNumber) {
  const card = [...T.doc.querySelectorAll('#board .board-card')]
    .find((c) => c.textContent.includes('Fix widget ' + prNumber));
  const go = card && [...card.querySelectorAll('.action-btn')].find((b) => b.textContent === 'Go to Session');
  return go || null;
}

(async () => {
  console.log('The Reviews board at 390px:');
  const T = load();
  await T.selectBoard('reviews');
  await settle();
  const app = T.doc.getElementById('app');
  check('the board is up', app.classList.contains('board-active'));
  check('the review cards rendered', T.doc.querySelectorAll('#board .board-card').length === 2);
  const go = goToSession(T, 7);
  check('the SDK review\'s card offers Go to Session', !!go);

  console.log('\n"Go to Session" opens the SDK view:');
  go.click();
  await settle();
  T.flushFrames();
  check('the review is selected', T.selectedId === SDK_REVIEW.id);
  check('#app.agent-active', app.classList.contains('agent-active'));
  check('the board is gone', !app.classList.contains('board-active') && display(T, 'board') === 'none');
  check('#agent-view is shown', display(T, 'agent-view') === 'flex');
  check('#terminal-wrap is hidden', display(T, 'terminal-wrap') === 'none');
  check('#tabbar is hidden', display(T, 'tabbar') === 'none');
  check('no "No terminal" pane', !T.doc.getElementById('terminal-wrap').classList.contains('no-terminal')
    && !T.doc.querySelector('.terminal-empty-relaunch'));
  check('one subscription, for the review', T.streams.length === 1 && T.streams[0].sessionId === SDK_REVIEW.id);
  check('no terminal attach was asked for', !T.calls.some((c) => c.method === 'attach' || c.method === 'relaunch-agent'));

  console.log('\nThe phone layout:');
  check('one pane: the sidebar is hidden', display(T, 'sidebar') === 'none');
  check('the detail pane shows', display(T, 'detail') !== 'none');
  check('the hamburger shows', display(T, 'back-to-sidebar') === 'flex');
  check('the composer is there', !!T.doc.querySelector('#agent-view textarea'));
  const pickers = T.doc.querySelector('#agent-view .agent-pickers');
  const options = T.doc.querySelector('#agent-view .agent-options');
  check('the model switcher\'s button shows', !!options && !options.hidden && T.window.getComputedStyle(options).display !== 'none');
  check('its menu is closed', !!pickers && T.window.getComputedStyle(pickers).display === 'none');

  console.log('\nThe way back to a terminal:');
  const header = T.doc.getElementById('detail-header');
  const pill = header.querySelector('.runtime-pill');
  check('the header pill reads SDK', !!pill && /SDK/.test(pill.textContent));
  const labels = T.menuItems(SDK_REVIEW).filter((i) => !i.sep).map((i) => i.label);
  check('the review\'s menu offers Switch to terminal runtime', labels.includes('Switch to terminal runtime'));
  check('right after Switch agent…',
    labels.indexOf('Switch to terminal runtime') === labels.indexOf('Switch agent…') + 1);

  console.log('\nA terminal review still opens its terminal:');
  await T.selectBoard('reviews');
  await settle();
  check('leaving for the board closed the SDK subscription', T.streams[0].closed === true);
  const goTerm = goToSession(T, 8);
  check('its card offers Go to Session', !!goTerm);
  goTerm.click();
  await settle();
  check('not the SDK view', !app.classList.contains('agent-active'));
  check('no new subscription', T.streams.length === 1);
  const termLabels = T.menuItems(TERM_REVIEW).filter((i) => !i.sep).map((i) => i.label);
  check('its menu offers Switch to SDK runtime (flag on)', termLabels.includes('Switch to SDK runtime'));

  console.log(failed ? `\n${failed} FAILED` : '\nall passed');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.log('FATAL', e && e.stack || e); process.exit(2); });
