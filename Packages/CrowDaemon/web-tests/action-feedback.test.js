const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// crow#1979: what an action came to shows over the view, not in the terminal
// an SDK session hides. Runs the real client scripts under jsdom against a
// stubbed rpc:
//   - a quick action that was sent shows a toast (naming the queue when an SDK
//     agent is mid-turn); one held, refused or failed opens a dialog with the
//     reason; none of them writes to the terminal;
//   - a failed rename opens a dialog with the reason;
//   - "Add label crow:merge to PR" isn't offered once the PR has the label.
// layout.test.js checks in a real Chrome that these can be seen.
const epilogue = `
;globalThis.__t = {
  quickAction(id, action, label, extra){ return quickAction(id, action, label, extra); },
  mergePRAction(id, sha){ return mergePRAction(id, sha); },
  renameSession(id, name){ return renameSession(id, name); },
  menuItems(s){ return sessionMenuItems(s); },
  set sessions(v){ sessions = v; },
  set selectedId(v){ selectedId = v; },
  set live(v){ liveById = v; },
  set term(v){ term = v; },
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
const row = (extra) => Object.assign({ id: ID, name: 'backoff', status: 'active', kind: 'work',
  agent_kind: 'claude-code', agent_runtime: 'sdk', agent_state: 'idle', worktree_path: '/wt', links: [PR] }, extra);
const $ = (sel) => window.document.querySelector(sel);
const toast = () => { const n = $('.notice-toast'); return n && n.textContent; };
const dialog = () => { const n = $('.modal-dialog-backdrop .text-prompt-card'); return n && n.textContent; };
const written = [];
T.term = { write: (text) => written.push(text) };

// Runs one action against an answer, and returns what the page then shows.
async function shown(answer, run, session = row()) {
  if ($('.notice-toast')) $('.notice-toast').click();
  if (dialog()) $('.modal-dialog-backdrop .text-prompt-btn').click();
  T.sessions = [session];
  T.selectedId = ID;
  T.rpc = () => (answer instanceof Error ? Promise.reject(answer) : Promise.resolve(answer));
  run();
  await settle();
  return { toast: toast(), dialog: dialog() };
}
const fix = () => T.quickAction(ID, 'fixChecks', 'Fix Checks');

(async () => {
  console.log('Quick actions:');
  let s = await shown({ dispatched: true }, fix);
  check('sent: a toast', s.toast === 'Fix Checks sent to the agent.' && !s.dialog);
  check('…announced to a screen reader', $('.notice-toast').getAttribute('role') === 'status');
  $('.notice-toast').click();
  check('…and a click takes it away', !toast());
  s = await shown({ dispatched: true }, fix, row({ agent_state: 'working' }));
  check('sent mid-turn: it says when the agent gets it', s.toast === 'Fix Checks sent. The agent gets it when its current turn ends.');
  s = await shown({ dispatched: true }, () => { T.selectedId = null; fix(); });
  check('sent, another session open by then: it names the session', s.toast === 'Fix Checks sent to backoff.');
  s = await shown({ dispatched: false, held: true, reason: 'the agent is waiting on an approval or question; Crow will send this once it is answered' }, fix);
  check('held: a dialog with the reason, not called a failure', !s.toast && s.dialog.includes('Not sent yet')
    && s.dialog.includes('Fix Checks is on hold: the agent is waiting on an approval or question; Crow will send this once it is answered.'));
  s = await shown({ dispatched: false, reason: 'this session has no linked PR' }, fix);
  check('refused: a dialog with the reason', !s.toast && s.dialog.includes("Fix Checks couldn't run: this session has no linked PR."));
  s = await shown(new Error('tmux is not running'), fix);
  check('failed: a dialog with the reason', !s.toast && s.dialog.includes('Fix Checks failed: tmux is not running'));
  s = await shown(Object.assign(new Error('timed out'), { rpcTimeout: true }), fix);
  check('timed out: not called a failure, since crowd may still send it', s.dialog.includes('taking longer than expected') && !s.dialog.includes('failed'));
  check('nothing goes to the hidden terminal', !written.length);
  s = await shown({ dispatched: true }, () => T.mergePRAction(ID, null));
  check('Merge PR sent as a prompt says so too', s.toast === 'Merge PR sent to the agent.');

  console.log('Rename:');
  written.length = 0;
  s = await shown(new Error('name is too long'), () => {
    T.renameSession(ID, 'backoff');
    $('.text-prompt-input').value = 'new name';
    $('.text-prompt-btn.primary').click();
  });
  check('a failed rename opens a dialog with the reason', !!s.dialog && s.dialog.includes('Rename failed: name is too long'));
  check('…and writes nothing to the terminal', !written.length);

  console.log('Add label crow:merge to PR:');
  const offered = (session, pr) => {
    T.live = pr ? { [ID]: { pr } } : {};
    return T.menuItems(session).some((i) => i.label === 'Add label crow:merge to PR');
  };
  for (const kind of ['work', 'review']) {
    check(kind + ': offered on a PR without it', offered(row({ kind }), { has_pr: true, has_merge_label: false }));
    check(kind + ': offered before Crow has read the PR', offered(row({ kind }), null));
    check(kind + ': not offered once the PR has it', !offered(row({ kind }), { has_pr: true, has_merge_label: true }));
  }

  console.log(failed ? `\n${failed} FAILED` : '\nAll passed');
  process.exit(failed ? 1 : 0);
})();
