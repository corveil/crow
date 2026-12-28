const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// CROW-1598: on a GitHub session, Merge PR merges through the daemon. The
// button stays enabled with no agent terminal, the click carries the card's
// head SHA, a merge reports "Merged", and a refusal offers "Ask agent to
// merge", which sends the prompt path (`via_agent`). GitLab keeps the old
// prompt button and its terminal gate.
// CROW-1600: the busy state lives in `mergePRState`, not on the clicked node,
// so the 4s `refreshLive` re-render keeps "Merging…" (disabled) until the RPC
// settles, and a settled "Merged" until the board drops the button.
// #1772: a `refreshLive` tick that changed nothing the header draws leaves its
// DOM alone (WebKit showed each rebuild as a flicker on the 4s beat); one where
// only the analytics moved swaps just the analytics strip, and one where only
// the open Chat view's context meter moved swaps just the meter.
const epilogue = `
;globalThis.__t = {
  renderHeader(s){ return renderHeader(s); },
  refreshLive(){ return refreshLive(); },
  set chatViewActive(v){ chatViewActive = v; },
  set chatState(v){ chatState = v; },
  get chatState(){ return chatState; },
  renderChatMeta(st){ return renderChatMeta(st); },
  mergePRAction(id, h){ return mergePRAction(id, h); },
  get mergePRState(){ return mergePRState; },
  set term(v){ term = v; },
  set sessions(v){ sessions = v; },
  set selectedId(v){ selectedId = v; },
  set live(v){ liveById = v; },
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
async function settle() { for (let i = 0; i < 10; i++) await flush(); }

const ID = 'CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC';
const HEAD = 'abc1234def5678abc1234def5678abc1234def56';

function labelOf(b) {
  const spans = [...b.querySelectorAll('span')];
  return (spans.length ? spans[spans.length - 1].textContent : b.textContent || '').trim();
}
function mergeBtn() {
  return [...window.document.querySelectorAll('#detail-header .action-btn')]
    .find((b) => ['Merge PR', 'Merging…', 'Merged'].includes(labelOf(b))) || null;
}
function dialog() { return window.document.querySelector('.modal-dialog-backdrop'); }
function dialogButton(text) {
  return [...window.document.querySelectorAll('.modal-dialog-backdrop .text-prompt-btn')]
    .find((b) => b.textContent === text) || null;
}
function session() {
  return { id: ID, name: 'work', status: 'active', kind: 'work' };
}
function live(extra) {
  return {
    [ID]: Object.assign({
      can_dispatch: false,
      can_direct_merge: true,
      pr: { has_pr: true, is_merged: false, ready_to_merge: true, head_sha: HEAD,
            checks: 'passing', review: 'approved', merge: 'mergeable' },
    }, extra || {}),
  };
}
function setup(liveExtra, rpcImpl) {
  const calls = [];
  // Each scenario starts clean: a "Merged" from the last one would (rightly)
  // stick while the PR still reads ready_to_merge.
  T.mergePRState.clear();
  T.sessions = [session()];
  T.selectedId = ID;
  T.live = live(liveExtra);
  T.rpc = (method, params) => {
    calls.push({ method, params });
    if (method === 'list-sessions') return Promise.resolve({ sessions: [session()] });
    if (method === 'list-sessions-live') return Promise.resolve({ sessions: live(liveExtra) });
    return rpcImpl(method, params);
  };
  T.renderHeader(session());
  return calls;
}

(async () => {
  console.log('Where the merge train acts (crow#1983):');
  {
    const waiting = { has_pr: true, is_merged: false, is_open: true, ready_to_merge: false, head_sha: HEAD,
      checks: 'unknown', review: 'approved', merge: 'mergeable' };
    setup({ pr: waiting }, () => Promise.resolve({}));
    check('off the train, a PR without its suite has no Merge PR', !mergeBtn());
    setup({ pr: Object.assign({}, waiting, { review: 'reviewRequired' }), on_merge_train: true }, () => Promise.resolve({}));
    check('nor has an unapproved one on it', !mergeBtn());
    const calls = setup({ pr: waiting, on_merge_train: true }, () => Promise.resolve({
      action: 'mergePR', direct: true, dispatched: false, result: 'on_train', pr_number: 7, can_ask_agent: false,
      reason: 'PR #7 is at the front of the merge train. Crow updates it, runs its suite and merges it.',
    }));
    check('an approved one on it does, and says what it does', !!mergeBtn() && /front of the merge train/.test(mergeBtn().title));
    mergeBtn().click();
    await settle();
    check('it pins the head', calls.some((c) => c.method === 'quick-action' && c.params.head_sha === HEAD));
    check('it is told as done, not as a refusal', !dialog()
      && /PR #7 is at the front of the merge train/.test(window.document.body.textContent));
    check('and the button is live again', labelOf(mergeBtn()) === 'Merge PR' && !mergeBtn().disabled);
  }

  console.log('GitHub: the button works with no agent terminal and pins the head:');
  {
    const calls = setup({}, () => Promise.resolve({
      action: 'mergePR', direct: true, dispatched: true, merged: true, result: 'merged',
      pr_number: 7, method: 'squash', agent_notified: false, can_ask_agent: false,
    }));
    const btn = mergeBtn();
    check('Merge PR is shown', !!btn);
    check('it is enabled without a managed terminal', !!btn && btn.disabled === false);
    btn.click();
    check('it disables while the merge runs', mergeBtn().disabled === true);
    check('it reads Merging… while the merge runs', labelOf(mergeBtn()) === 'Merging…');
    await settle();
    const qa = calls.find((c) => c.method === 'quick-action');
    check('quick-action mergePR was sent', !!qa && qa.params.action === 'mergePR');
    check('the click carries the card head SHA', !!qa && qa.params.head_sha === HEAD);
    check('not via the agent', !!qa && !qa.params.via_agent);
    check('the button reports Merged', labelOf(mergeBtn()) === 'Merged');
    check('Merged is disabled', mergeBtn().disabled === true);
    check('no dialog after a merge', !dialog());
  }

  console.log('\nA refusal offers "Ask agent to merge", which sends the prompt path:');
  {
    let n = 0;
    const calls = setup({ can_dispatch: true }, (method, params) => {
      n++;
      if (params && params.via_agent) return Promise.resolve({ dispatched: true, action: 'mergePR' });
      return Promise.resolve({
        action: 'mergePR', direct: true, dispatched: false, merged: false, result: 'refused',
        gate: 'not-clean', reason: 'GitHub doesn\'t report PR #7 as ready to merge (merge state BLOCKED)',
        can_ask_agent: true,
      });
    });
    mergeBtn().click();
    await settle();
    const d = dialog();
    check('a dialog explains the refusal', !!d && (d.textContent || '').includes('merge state BLOCKED'));
    const ask = dialogButton('Ask agent to merge');
    check('it offers Ask agent to merge', !!ask);
    check('the button came back', !!mergeBtn() && mergeBtn().disabled === false);
    ask.click();
    await settle();
    const viaAgent = calls.filter((c) => c.method === 'quick-action' && c.params.via_agent === true);
    check('Ask agent to merge sends via_agent', viaAgent.length === 1);
  }

  console.log('\nA changed head is not offered to the agent:');
  {
    setup({}, () => Promise.resolve({
      action: 'mergePR', direct: true, dispatched: false, merged: false, result: 'refused',
      gate: 'head-changed', reason: 'PR #7 changed since you looked', can_ask_agent: false,
    }));
    mergeBtn().click();
    await settle();
    const d = dialog();
    check('the dialog says the PR changed', !!d && (d.textContent || '').includes('PR changed since you looked'));
    check('no Ask agent to merge', !dialogButton('Ask agent to merge'));
    const ok = dialogButton('OK');
    if (ok) ok.click();
  }

  console.log('\nGitLab keeps the prompt button and its terminal gate:');
  {
    const calls = setup({ can_direct_merge: false, can_dispatch: false }, () => Promise.resolve({}));
    const btn = mergeBtn();
    check('Merge PR is shown', !!btn);
    check('it is disabled with no managed terminal', !!btn && btn.disabled === true);
    T.live = live({ can_direct_merge: false, can_dispatch: true });
    T.renderHeader(session());
    mergeBtn().click();
    await settle();
    const qa = calls.find((c) => c.method === 'quick-action');
    check('the click sends mergePR without a head SHA', !!qa && qa.params.action === 'mergePR' && !qa.params.head_sha);
  }

  console.log('\nThe busy state survives the live refresh re-render (CROW-1600):');
  {
    let resolveMerge;
    const writes = [];
    T.term = { write(s) { writes.push(s); } };
    const calls = setup({ pr_link: { label: 'PR #7', url: 'https://github.com/o/r/pull/7' } },
      () => new Promise((resolve) => { resolveMerge = resolve; }));
    mergeBtn().click();
    let btn = mergeBtn();
    check('the click grays the button out at once', !!btn && btn.disabled === true && btn.classList.contains('action-busy'));
    check('it shows a spinner', !!btn && !!btn.querySelector('.action-spinner'));
    check('it says Merging…', !!btn && labelOf(btn) === 'Merging…');
    check('the terminal says Merging PR #7…', writes.some((w) => w.includes('[crow] Merging PR #7…')));
    // What refreshLive does every 4s, and refreshSessions every 10s.
    T.renderHeader(session());
    T.renderHeader(session());
    btn = mergeBtn();
    check('a re-render keeps it disabled', !!btn && btn.disabled === true);
    check('a re-render keeps Merging…', !!btn && labelOf(btn) === 'Merging…');
    btn.click();
    await T.mergePRAction(ID, HEAD);
    const sent = calls.filter((c) => c.method === 'quick-action');
    check('a second click sends no second quick-action', sent.length === 1);
    resolveMerge({ action: 'mergePR', direct: true, dispatched: true, merged: true, result: 'merged',
      pr_number: 7, method: 'squash', agent_notified: false, can_ask_agent: false });
    await settle();
    check('it settles to Merged', labelOf(mergeBtn()) === 'Merged' && mergeBtn().disabled === true);
    T.renderHeader(session());
    check('a re-render keeps Merged, not a live Merge PR',
      labelOf(mergeBtn()) === 'Merged' && mergeBtn().disabled === true);
    T.live = live({ pr: { has_pr: true, is_merged: true } });
    T.renderHeader(session());
    check('the board refresh drops the button', !mergeBtn());
    check('the merged state is forgotten', !T.mergePRState.has(ID));
    T.term = null;
  }

  console.log('\nA refusal or a branch update clears the busy state:');
  for (const res of [
    { action: 'mergePR', direct: true, dispatched: false, merged: false, result: 'refused',
      gate: 'not-clean', reason: 'BLOCKED', can_ask_agent: false },
    { action: 'mergePR', direct: true, dispatched: false, merged: false, result: 'branch_updating',
      reason: 'Crow is updating the branch first', can_ask_agent: false },
  ]) {
    let resolveMerge;
    setup({}, () => new Promise((resolve) => { resolveMerge = resolve; }));
    mergeBtn().click();
    T.renderHeader(session());
    check(res.result + ': Merging… across a re-render', labelOf(mergeBtn()) === 'Merging…');
    resolveMerge(res);
    await settle();
    check(res.result + ': the button is live again', labelOf(mergeBtn()) === 'Merge PR' && mergeBtn().disabled === false);
    check(res.result + ': no state left behind', !T.mergePRState.has(ID));
    check(res.result + ': a modal explains', !!dialog());
    const ok = dialogButton('OK');
    if (ok) ok.click();
  }

  console.log('\nAn RPC failure clears the busy state:');
  {
    let rejectMerge;
    setup({}, () => new Promise((_, reject) => { rejectMerge = reject; }));
    mergeBtn().click();
    T.renderHeader(session());
    check('Merging… across a re-render', labelOf(mergeBtn()) === 'Merging…');
    rejectMerge(new Error('socket closed'));
    await settle();
    check('the button is live again', labelOf(mergeBtn()) === 'Merge PR' && mergeBtn().disabled === false);
    check('the failure is explained', !!dialog() && (dialog().textContent || '').includes('Merge PR failed: socket closed'));
    const ok = dialogButton('OK');
    if (ok) ok.click();
  }

  console.log('\nAn unchanged refreshLive tick leaves the header alone (#1772):');
  {
    const analytics = (cost) => ({ source: 'live', totalCost: cost, totalTokens: 1000, toolCallCount: 3,
      activeTimeSeconds: 60, linesAdded: 0, linesRemoved: 0, apiErrorCount: 0 });
    let liveNow = live({ analytics: analytics(1.5) });
    let resolveMerge;
    setup({}, () => new Promise((resolve) => { resolveMerge = resolve; }));
    T.rpc = (method) => {
      if (method === 'list-sessions-live') return Promise.resolve({ sessions: liveNow });
      if (method === 'list-sessions') return Promise.resolve({ sessions: [session()] });
      if (method === 'quick-action') return new Promise((resolve) => { resolveMerge = resolve; });
      return Promise.resolve({});
    };
    await T.refreshLive();
    const root = realGet('detail-header');
    const nodes = () => [...root.querySelectorAll('*')];
    const before = nodes();
    const strip1 = root.querySelector('.analytics-strip');
    const btn1 = mergeBtn();
    check('setup: the header shows Merge PR and the analytics strip', !!btn1 && !!strip1);
    let mutations = 0;
    const observer = new window.MutationObserver((records) => { mutations += records.length; });
    observer.observe(root, { childList: true, subtree: true, attributes: true, characterData: true });
    await T.refreshLive();
    await T.refreshLive();
    await flush();
    check('two unchanged ticks make no DOM change at all', mutations === 0);
    const after = nodes();
    check('an unchanged tick keeps every header node',
      after.length === before.length && after.every((n, i) => n === before[i]));

    // Only the analytics moved, as they do while the agent works.
    const side = realGet('sidebar');
    const sideBefore = [...side.querySelectorAll('*')];
    liveNow = live({ analytics: analytics(2.25) });
    mutations = 0;
    await T.refreshLive();
    await flush();
    const strip2 = root.querySelector('.analytics-strip');
    check('an analytics-only tick swaps the analytics strip', !!strip2 && strip2 !== strip1
      && (strip2.textContent || '').includes('2.25'));
    check('an analytics-only tick keeps the rest of the header', mergeBtn() === btn1
      && root.firstChild === before[0]);
    const sideAfter = [...side.querySelectorAll('*')];
    check('an analytics-only tick leaves the sidebar alone (it draws no analytics)',
      sideBefore.length > 0 && sideAfter.length === sideBefore.length
        && sideAfter.every((n, i) => n === sideBefore[i]));

    // The Merge button's busy state (#1600) is the header's own: a click
    // redraws it, and the next unchanged tick keeps that busy node.
    btn1.click();
    const busy = mergeBtn();
    check('a click shows Merging…', !!busy && labelOf(busy) === 'Merging…' && busy !== btn1);
    await T.refreshLive();
    check('an unchanged tick keeps the Merging… node', mergeBtn() === busy && labelOf(busy) === 'Merging…');
    resolveMerge({ action: 'mergePR', direct: true, dispatched: true, merged: true, result: 'merged',
      pr_number: 7, method: 'squash', agent_notified: false, can_ask_agent: false });
    await settle();
    check('the settled merge still reads Merged', labelOf(mergeBtn()) === 'Merged');

    // A change the header draws redraws it.
    T.mergePRState.clear();
    liveNow = live({ analytics: analytics(2.25),
      pr: { has_pr: true, is_merged: false, ready_to_merge: false, head_sha: HEAD,
            checks: 'failing', review: 'approved', merge: 'mergeable' } });
    await T.refreshLive();
    const fix = [...root.querySelectorAll('.action-btn')].find((b) => labelOf(b) === 'Fix Checks');
    check('a tick with a new PR state redraws the header', !!fix && !mergeBtn());

    // A new head with the same markup still redraws: the button carries it.
    liveNow = live({ analytics: analytics(2.25) });
    await T.refreshLive();
    const headBtn = mergeBtn();
    liveNow = live({ analytics: analytics(2.25),
      pr: { has_pr: true, is_merged: false, ready_to_merge: true, head_sha: 'f00',
            checks: 'passing', review: 'approved', merge: 'mergeable' } });
    await T.refreshLive();
    check('a new PR head redraws the Merge button', !!mergeBtn() && mergeBtn() !== headBtn);

    // Something else emptied the header (a board switch): the next tick draws it.
    root.innerHTML = '';
    await T.refreshLive();
    check('a header emptied behind its back is drawn again', !!mergeBtn());
    observer.disconnect();
  }

  console.log('\nWith Chat open, a moving context meter swaps only the meter (#1772):');
  {
    const usage = (used) => ({ model: 'claude-opus-5-5', used_tokens: used, max_tokens: 200000 });
    const liveNow = live();
    setup({}, () => Promise.resolve({}));
    T.rpc = (method) => {
      if (method === 'list-sessions-live') return Promise.resolve({ sessions: liveNow });
      if (method === 'list-sessions') return Promise.resolve({ sessions: [session()] });
      return Promise.resolve({});
    };
    T.chatViewActive = true;
    T.chatState = { sessionId: ID, usage: usage(10000) };
    T.renderHeader(session());
    await T.refreshLive();
    const root = realGet('detail-header');
    const meter1 = root.querySelector('.chat-header-meter');
    const btn1 = mergeBtn();
    check('setup: the header shows the chat meter and Merge PR',
      !!meter1 && !meter1.hidden && !!meter1.querySelector('.chat-meter') && !!btn1);
    const nodes = () => [...root.querySelectorAll('*')].filter((n) => !n.closest('.chat-header-meter'));
    const before = nodes();

    // A transcript page lands: renderChatMeta refills the meter in place, and
    // the next tick has nothing left to do.
    T.chatState = { sessionId: ID, usage: usage(52000) };
    T.renderChatMeta(T.chatState);
    let mutations = 0;
    const observer = new window.MutationObserver((records) => { mutations += records.length; });
    observer.observe(root, { childList: true, subtree: true, attributes: true, characterData: true });
    await T.refreshLive();
    await flush();
    check('a tick after the meter was refilled in place makes no DOM change', mutations === 0);

    // Usage moved and nothing refilled the meter: the tick swaps the meter alone.
    T.chatState = { sessionId: ID, usage: usage(120000) };
    await T.refreshLive();
    await flush();
    const meter2 = root.querySelector('.chat-header-meter');
    check('a usage-only tick swaps the meter', !!meter2 && meter2 !== meter1
      && /120/.test(meter2.querySelector('.chat-meter').title));
    const after = nodes();
    check('a usage-only tick keeps every other header node', mergeBtn() === btn1
      && after.length === before.length && after.every((n, i) => n === before[i]));
    observer.disconnect();
    T.chatViewActive = false;
    T.chatState = null;
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
