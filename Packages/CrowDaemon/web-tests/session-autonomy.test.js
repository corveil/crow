const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');
const { withNeeds } = require('./needs-fixture');

// crow#1977: who merges a session's PR, one word: Ship, Ask me or Hold
// (merge-setting.js). Runs the real client scripts under jsdom against a
// stubbed rpc:
//   - the word shows on the sidebar row of a session with an open PR, and in
//     the session header of any work session; the same for a Manager with a PR
//     linked (crow#2089); never on a review, a Manager with no PR, a finished
//     session or a merged PR;
//   - it opens a menu of the three, the one in force checked, and each calls
//     set-autonomy; the new word shows while the call runs;
//   - an approved Ask me PR (`merge_ask`) reads as needing you on its row, with
//     Ship and Hold on the row and in the header;
//   - the session menu has no merge items: no full-send, no full-stop, no
//     "Add label crow:merge to PR".
const epilogue = `
;globalThis.__t = {
  menuItems(s){ return sessionMenuItems(s); },
  row(s){ return sessionRow(s); },
  sig(s){ return sessionRowSignature(s); },
  memberPill(s){ return groupMemberPill(s); },
  header(s){ selectedId = s.id; renderHeader(s); return document.getElementById('detail-header'); },
  get sessions(){ return sessions; },
  set sessions(v){ sessions = v; sessionsLoaded = true; },
  set live(v){ liveById = v; },
  set selectionMode(v){ selectionMode = v; },
  set rpc(v){ rpc = v; },
};
`;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="app"></div>
     <div id="sidebar"></div>
     <header id="detail-header"></header>
     <div id="tabbar"></div>
     <div id="board"></div>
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
window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
function flush() { return new Promise((resolve) => setImmediate(resolve)); }
async function settle() { for (let i = 0; i < 12; i++) await flush(); }

const ID = 'EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE';
const PR = { type: 'pr', label: 'PR #7', url: 'https://github.com/o/r/pull/7' };

function work(extra) {
  return withNeeds(Object.assign({
    id: ID, name: 'modey', status: 'active', kind: 'work',
    agent_kind: 'claude-code', agent_runtime: 'terminal', worktree_path: '/wt',
    links: [PR],
  }, extra || {}));
}
const labels = (row) => T.menuItems(row).filter((i) => !i.sep).map((i) => i.label);
const word = (node) => { const b = node.querySelector('.merge-setting'); return b && b.textContent; };
const click = (node) => node.dispatchEvent(new window.MouseEvent('click', { bubbles: true, cancelable: true }));
const menuItems = () => [...window.document.querySelectorAll('.merge-setting-menu .merge-setting-item')];
const ASK = { message: 'PR #7 is approved. Ship it?', since: '2026-12-20T10:00:00Z', pr_url: PR.url, pr_number: 7 };

// `row` is what list-sessions answers. `hold` keeps set-autonomy open until
// the returned `release()`.
function stubRPC(row, hold) {
  const calls = [];
  let release = () => {};
  const gate = hold ? new Promise((resolve) => { release = resolve; }) : Promise.resolve();
  T.rpc = (method, params) => {
    calls.push({ method, params });
    if (method === 'list-sessions') return Promise.resolve({ sessions: [row()] });
    if (method === 'set-autonomy') return gate.then(() => ({ ok: true, autonomy: params.autonomy }));
    return Promise.resolve({ ok: true });
  };
  return { release: () => release(), set: () => calls.filter((c) => c.method === 'set-autonomy').map((c) => c.params) };
}

(async () => {
  console.log('The word:');
  {
    for (const [setting, text] of [['ship', 'Ship'], ['ask', 'Ask me'], ['hold', 'Hold']]) {
      const s = work({ autonomy: setting, autonomy_source: 'set' });
      check(text + ' on the row', word(T.row(s)) === text);
      check(text + ' in the header', word(T.header(s)) === text);
    }
    const noPR = work({ links: [], autonomy: 'ask' });
    check('no PR yet: not on the row', word(T.row(noPR)) === null);
    check('…but in the header', word(T.header(noPR)) === 'Ask me');
    const review = work({ kind: 'review', autonomy: null });
    check('never on a review', word(T.row(review)) === null && word(T.header(review)) === null);
    check('gone once the session is over', word(T.row(work({ status: 'completed', autonomy: 'ship' }))) === null);
    T.live = { [ID]: { pr: { has_pr: true, is_merged: true } } };
    check('gone once the PR merged', word(T.row(work({ autonomy: 'ship' }))) === null
      && word(T.header(work({ autonomy: 'ship' }))) === null);
    T.live = {};
    const byLabel = T.row(work({ autonomy: 'ship', autonomy_source: 'label' })).querySelector('.merge-setting');
    check('its tooltip says what it means and who chose it',
      /Crow merges it once it is approved and green/.test(byLabel.title) && /crow:merge label/.test(byLabel.title));
    check('a change redraws the row', T.sig(work({ autonomy: 'ship' })) !== T.sig(work({ autonomy: 'hold' })));
  }

  console.log('\nA Manager (crow#2089):');
  {
    const manager = (extra) => work(Object.assign(
      { kind: 'manager', name: 'Manager 2', worktree_path: null, autonomy: 'ask', autonomy_source: 'default' }, extra));
    const none = manager({ links: [], autonomy: null, autonomy_source: null });
    check('with no PR linked: no word on the row or in the header', word(T.row(none)) === null && word(T.header(none)) === null);

    T.live = { [ID]: { pr_link: { url: PR.url, label: PR.label }, pr: { has_pr: true, number: 7, is_open: true, checks_state: 'passing' } } };
    for (const [setting, text] of [['ship', 'Ship'], ['ask', 'Ask me'], ['hold', 'Hold']]) {
      const s = manager({ autonomy: setting });
      check('with a PR: ' + text + ' on the row and in the header', word(T.row(s)) === text && word(T.header(s)) === text);
    }
    check('its row and its header show the PR', /PR #7/.test(T.row(manager()).textContent) && /PR #7/.test(T.header(manager()).textContent));

    const answers = (root) => [...root.querySelectorAll('.merge-ask-btn')].map((b) => b.textContent).join(' ');
    const asked = manager({ merge_ask: ASK });
    check('approved on Ask me: Ship and Hold on the row and in the header',
      answers(T.row(asked)) === 'Ship Hold' && answers(T.header(asked)) === 'Ship Hold');
    T.sessions = [asked];
    const rpc = stubRPC(() => manager({ autonomy: 'ship' }));
    const node = T.row(asked);
    window.document.body.appendChild(node);
    click(node.querySelector('.merge-ask-ship'));
    await settle();
    check('Ship calls set-autonomy ship for the Manager',
      JSON.stringify(rpc.set()) === JSON.stringify([{ session_id: ID, autonomy: 'ship' }]));
    node.remove();

    T.live = { [ID]: { pr: { has_pr: true, is_merged: true } } };
    check('gone once its PR merged', word(T.row(manager({ autonomy: 'ship' }))) === null
      && word(T.header(manager({ autonomy: 'ship' }))) === null);
    T.live = {};
  }

  console.log('\nThe session menu:');
  {
    for (const kind of ['work', 'review']) {
      const items = labels(work({ kind, autonomy: kind === 'work' ? 'ask' : null }));
      check(kind + ': no merge items', !items.some((l) => /crow:merge|full-send|full-stop|Merge mode/.test(l)));
    }
  }

  console.log('\nChanging it:');
  {
    let current = 'ask';
    const row = () => work({ autonomy: current, autonomy_source: 'default' });
    T.sessions = [row()];
    const rpc = stubRPC(row, true);
    const node = T.row(row());
    window.document.body.appendChild(node);
    click(node.querySelector('.merge-setting'));
    const items = menuItems();
    check('the word opens a menu of the three', items.length === 3
      && ['Ship', 'Ask me', 'Hold'].every((w, i) => items[i].textContent.startsWith(w)));
    check('the one in force is checked', items.map((i) => i.getAttribute('aria-checked')).join(' ') === 'false true false');
    click(items[2]);
    await settle();
    check('Hold calls set-autonomy hold', JSON.stringify(rpc.set()) === JSON.stringify([{ session_id: ID, autonomy: 'hold' }]));
    check('the menu closes', menuItems().length === 0);
    check('the new word shows while the call runs', word(T.row(row())) === 'Hold'
      && T.row(row()).querySelector('.merge-setting').classList.contains('busy'));
    current = 'hold';
    rpc.release();
    await settle();
    check('and stays once crowd says so', word(T.row(T.sessions[0])) === 'Hold'
      && !T.row(T.sessions[0]).querySelector('.merge-setting').classList.contains('busy'));

    const header = T.header(row());
    click(header.querySelector('.merge-setting'));
    check('the header opens the same menu', menuItems().length === 3);
    window.document.querySelector('.merge-setting-menu').remove();
    node.remove();

    T.selectionMode = true;
    const picking = T.row(row());
    window.document.body.appendChild(picking);
    click(picking.querySelector('.merge-setting'));
    check('in select mode a tap on it ticks the row instead', menuItems().length === 0);
    T.selectionMode = false;
    picking.remove();
  }

  console.log('\nAn approved Ask me PR:');
  {
    let ask = ASK;
    let current = 'ask';
    const row = () => work({ autonomy: current, merge_ask: ask });
    const node = T.row(row());
    const answers = (root) => [...root.querySelectorAll('.merge-ask-btn')].map((b) => b.textContent).join(' ');
    check('the row asks, with Ship and Hold', /Ship it\?/.test(node.querySelector('.merge-ask').textContent)
      && answers(node) === 'Ship Hold');
    check('it reads as needing you', node.style.borderLeftColor === 'var(--orange)'
      && node.querySelector('.dot').style.background === 'var(--orange)');
    check('a folded line above it says Needs you', T.memberPill(row()).label === 'Needs you');
    check('the header asks too', answers(T.header(row())) === 'Ship Hold');
    check('an Ask me PR nobody approved asks nothing', answers(T.row(work({ autonomy: 'ask', merge_ask: null }))) === ''
      && T.memberPill(work({ autonomy: 'ask', merge_ask: null })) === null);
    const working = T.row(work({ autonomy: 'ask', merge_ask: ask, activity: 'working' }));
    check('a working agent still reads Working, and the row still asks',
      /Working/.test(working.textContent) && answers(working) === 'Ship Hold');

    T.sessions = [row()];
    const rpc = stubRPC(row, true);
    window.document.body.appendChild(node);
    click(node.querySelector('.merge-ask-ship'));
    await settle();
    check('Ship calls set-autonomy ship', JSON.stringify(rpc.set()) === JSON.stringify([{ session_id: ID, autonomy: 'ship' }]));
    check('the question goes at once', answers(T.row(row())) === '' && word(T.row(row())) === 'Ship');
    ask = null; current = 'ship';
    rpc.release();
    await settle();
    node.remove();
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
