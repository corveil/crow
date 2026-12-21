const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// crow#1817: a session's merge mode in the session menu. Runs the real client
// scripts under jsdom against a stubbed rpc:
//   - while the session.autonomy trial flag is on for a work session
//     (`autonomy_enabled`), the menu offers full-send and full-stop, the mode
//     in force carries a check mark, and "default" shows once a mode was set;
//   - each item calls set-autonomy with send, stop or null (clear);
//   - a full-stop session's menu never offers "Add label crow:merge to PR",
//     since crowd refuses it;
//   - with the flag off, the menu is what it was: no mode items, and the
//     label item shows for any session with a PR.
const epilogue = `
;globalThis.__t = {
  menuItems(s){ return sessionMenuItems(s); },
  get sessions(){ return sessions; },
  set sessions(v){ sessions = v; },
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
  return Object.assign({
    id: ID, name: 'modey', status: 'active', kind: 'work',
    agent_kind: 'claude-code', agent_runtime: 'terminal', worktree_path: '/wt',
    links: [PR],
  }, extra || {});
}
const labels = (row) => T.menuItems(row).filter((i) => !i.sep).map((i) => i.label);
const modeLabels = (row) => labels(row).filter((l) => l.startsWith('Merge mode'));
const LABEL_ITEM = 'Add label crow:merge to PR';

function stubRPC() {
  const calls = [];
  T.rpc = (method, params) => {
    calls.push({ method, params });
    if (method === 'list-sessions') return Promise.resolve({ sessions: [] });
    return Promise.resolve({ ok: true });
  };
  return calls;
}

(async () => {
  console.log('Flag off:');
  {
    check('no merge-mode items', modeLabels(work()).length === 0);
    check('the label item shows for a session with a PR', labels(work()).includes(LABEL_ITEM));
    check('even when a mode was stored before the flag went off',
      labels(work({ autonomy: null, autonomy_set: 'stop' })).includes(LABEL_ITEM));
  }

  console.log('\nFlag on:');
  {
    const ticketless = work({ autonomy_enabled: true, autonomy: 'stop', autonomy_source: 'no-ticket' });
    const modes = modeLabels(ticketless);
    check('full-send and full-stop are offered', modes.length === 2
      && modes[0].startsWith('Merge mode: full-send') && modes[1].startsWith('Merge mode: full-stop'));
    check('the default full-stop carries the check mark', modes[1].endsWith('✓') && !modes[0].endsWith('✓'));
    check('no "default" item until a mode is set', !modes.includes('Merge mode: default'));
    check('a full-stop session offers no crow:merge label', !labels(ticketless).includes(LABEL_ITEM));

    const sent = work({ autonomy_enabled: true, autonomy: 'send', autonomy_source: 'set', autonomy_set: 'send' });
    const sentModes = modeLabels(sent);
    check('a set full-send carries the check mark', sentModes[0].endsWith('✓') && !sentModes[1].endsWith('✓'));
    check('and offers "default" to clear it', sentModes.includes('Merge mode: default'));
    check('a full-send session still offers the label', labels(sent).includes(LABEL_ITEM));

    const labelDecides = work({ autonomy_enabled: true, autonomy: null, ticket_url: 'https://github.com/o/r/issues/1' });
    const ldModes = modeLabels(labelDecides);
    check('a ticketed session with no mode: no check mark', ldModes.length === 2 && ldModes.every((l) => !l.endsWith('✓')));
    check('its label item stays', labels(labelDecides).includes(LABEL_ITEM));

    check('never on a review session', modeLabels(work({ kind: 'review', autonomy_enabled: true })).length === 0);
    check('never on a Manager', modeLabels(work({ kind: 'manager', worktree_path: null, autonomy_enabled: true })).length === 0);
  }

  console.log('\nSetting the mode:');
  {
    const row = work({ autonomy_enabled: true, autonomy: 'stop', autonomy_source: 'set', autonomy_set: 'stop' });
    const pick = async (prefix) => {
      const calls = stubRPC();
      T.menuItems(row).find((i) => !i.sep && i.label.startsWith(prefix)).action();
      await settle();
      return calls.filter((c) => c.method === 'set-autonomy');
    };
    let sent = await pick('Merge mode: full-send');
    check('full-send calls set-autonomy send', sent.length === 1
      && sent[0].params.session_id === ID && sent[0].params.autonomy === 'send');
    sent = await pick('Merge mode: full-stop');
    check('full-stop calls set-autonomy stop', sent.length === 1 && sent[0].params.autonomy === 'stop');
    sent = await pick('Merge mode: default');
    check('default sends null, which clears it', sent.length === 1
      && 'autonomy' in sent[0].params && sent[0].params.autonomy === null);
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
