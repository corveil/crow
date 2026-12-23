const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// crow#1941: which machine a new-session draft starts on (quick-spawn.js, with
// machine-picker.js's Host field). Runs the real client scripts under jsdom
// against a stubbed rpc, and checks:
//   - with machines.picker off, the draft has no Host select and Start sends
//     spawn-child with no host;
//   - on, the draft's Host select offers Automatic, This machine and each
//     other machine, greys out one that can't take it with its reason, and
//     asks machines-list for a ticketless work session started here;
//   - Automatic's note says it keeps a ticketless session on this machine;
//   - ⌘⇧H cycles the hosts that can take it;
//   - another machine picked by hand gets spawn-child with its host; the row
//     says it is sending, then goes, nothing opens, the draft is fresh, and a
//     toast names the machine and the run; the host stays picked;
//   - the host picked by hand outlives the draft's card: left for another
//     board or a session and opened again, it is still the host (greyed out,
//     and Start waiting, until the listing answers), and Start sends it;
//   - a refused pick puts the text back with crowd's reason; a host the next
//     listing greys out holds Start back and says why;
//   - crowd's "may still be queued" (-32010) is a lost answer: the prompt
//     leaves the draft and its row stays, for another machine, until dismissed;
//   - This machine starts it here and opens it, with no toast;
//   - a remote browser gets This machine only;
//   - a draft drawn before loadUIConfig knows the browser is local offers the
//     other machines once it does, with no "+" in between;
//   - list-sessions turning machines.picker off takes the select away and
//     keeps the text.
const epilogue = `
;globalThis.__t = {
  render(list){ sessions = list; sessionsLoaded = true; selectionMode = false; lastSidebarSig = null; renderSidebar(); },
  set rpc(v){ rpc = v; },
  set quick(v){ threadsQuickSpawnOn = v; quickSpawnFlagKnown = true; lastSidebarSig = null; renderSidebar(); },
  set picker(v){ machinesPickerOn = v; quickSpawnRerender(); },
  get picker(){ return machinesPickerOn; },
  set local(v){ uiConfig.isLocal = v; },
  get local(){ return uiConfig.isLocal; },
  onFlags(flags){ machinePickerOnFlags(flags); },
  get board(){ return selectedBoard; },
  get draft(){ return quickSpawnDraft; },
  get pending(){ return quickSpawnPending; },
  shown(list){ return quickSpawnShown(list); },
  refreshSessions(){ return refreshSessions(); },
  openBoard(key){ selectBoard(key); },
  openSession(id){ selectSession(id); },
  loadUIConfig(){ return loadUIConfig(); },
  opened: [],
  stub(){
    const t = globalThis.__t;
    selectSession = function (id) {
      t.opened.push(id);
      selectedBoard = null;
      selectedId = id;
      document.getElementById('board').innerHTML = '';
    };
  },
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
window.TextEncoder = require('util').TextEncoder;
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.clearTimeout = () => {};
window.requestAnimationFrame = () => 0;
window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
T.stub();

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
function flush() { return new Promise((resolve) => setImmediate(resolve)); }
async function drain() { for (let i = 0; i < 20; i++) await flush(); }
function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((a, b) => { resolve = a; reject = b; });
  return { promise, resolve, reject };
}
function rpcError(message, code) { return Object.assign(new Error(message), { code }); }

// The fake crowd.
const MINI = 'BBBB0000-0000-4000-8000-0000000000B1';
const TOWER = 'CCCC0000-0000-4000-8000-0000000000C1';
const calls = [];
let pickerOn = false;
let currentSessions = [];
function machines(extra) {
  return Object.assign({
    machines: [
      { machine_uid: 'AAAA0000-0000-4000-8000-0000000000A1', label: 'laptop', this_machine: true, skip: null,
        skip_text: null, pickable: true },
      { machine_uid: MINI, label: 'Mini', this_machine: false, skip: 'ticketless_unconfirmed',
        skip_text: 'ticketless sessions not confirmed', pickable: true, dispatch_confirmed: false },
      { machine_uid: TOWER, label: 'Tower', this_machine: false, skip: 'offline', skip_text: 'offline',
        pickable: false, dispatch_confirmed: false },
    ],
    errors: [],
    auto: { machine_uid: 'AAAA0000-0000-4000-8000-0000000000A1', label: 'laptop', this_machine: true, automatic: true },
  }, extra || {});
}
let machinesAnswer = () => machines();
let spawnAnswer = null;
const server = {
  'workspace-list': () => ({ workspaces: [{ id: 'ws-1', name: 'Corveil' }] }),
  'defaults-get': () => ({ defaults: { manager_workspace: 'Corveil' } }),
  'workspace-repos': () => ({ workspace: 'Corveil', path: '/dev/Corveil', repos: [
    { name: 'api', path: '/dev/Corveil/api' }, { name: 'widgets', path: '/dev/Corveil/widgets' }] }),
  'list-sessions': () => ({ sessions: currentSessions,
    flags: { 'threads.quickSpawn': true, 'machines.picker': pickerOn } }),
  'machines-list': () => machinesAnswer(),
  'spawn-child': (p) => (spawnAnswer ? spawnAnswer(p)
    : { session_id: 'new-1', name: 'api-fix-font-login-page', agent_started: true }),
};
T.rpc = (method, params, opts) => {
  calls.push({ method, params: params || {}, opts });
  const handler = server[method];
  if (!handler) return Promise.resolve({});
  try {
    const out = handler(params || {}, opts);
    return out && typeof out.then === 'function' ? out : Promise.resolve(out);
  } catch (e) { return Promise.reject(e); }
};
const called = (method) => calls.filter((c) => c.method === method);
const lastSpawn = () => called('spawn-child').slice(-1)[0];

const doc = window.document;
const sidebar = doc.getElementById('sidebar');
const board = doc.getElementById('board');
const plus = () => sidebar.querySelector('.nav-plus');
const ta = () => board.querySelector('.qs-prompt');
const repoSel = () => board.querySelector('.qs-repo');
const hostSel = () => board.querySelector('.machine-host-select');
const hostNote = () => board.querySelector('.machine-host-note');
const errorBox = () => board.querySelector('.qs-error');
const startingRows = () => Array.from(sidebar.querySelectorAll('.quick-spawn-row'));
const toast = () => doc.querySelector('.machine-pick-toast');
const optionFor = (value) => Array.from(hostSel().options).find((o) => o.value === value);
function type(text) {
  ta().value = text;
  ta().dispatchEvent(new window.Event('input', { bubbles: true }));
}
function choose(select, value) {
  select.value = value;
  select.dispatchEvent(new window.Event('change', { bubbles: true }));
}
function enter() {
  ta().dispatchEvent(new window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
}
function cycleKey() {
  doc.dispatchEvent(new window.KeyboardEvent('keydown',
    { key: 'H', code: 'KeyH', metaKey: true, shiftKey: true, bubbles: true, cancelable: true }));
}
async function openDraft() {
  plus().click();
  await drain();
}

(async () => {
  T.local = true;
  T.quick = true;
  T.render(currentSessions);

  console.log('crow#1941 machines.picker off: the draft is unchanged');
  {
    T.picker = false;
    await openDraft();
    check('the draft opens', T.board === 'new-session' && !!ta());
    check('with no Host select', !hostSel());
    check('and machines-list is never asked', called('machines-list').length === 0);
    choose(repoSel(), 'api');
    type('Fix the font on the login page');
    enter();
    await drain();
    const sent = lastSpawn();
    check('Start sends spawn-child with no host',
      !!sent && !('host' in sent.params) && sent.params.repo === 'api' && sent.params.workspace === 'Corveil');
    check('and opens the session as before', T.opened.slice(-1)[0] === 'new-1');
  }

  console.log('\nmachines.picker on: the draft gets the Host select');
  {
    pickerOn = true;
    calls.length = 0;
    T.picker = true;
    await openDraft();
    check('a Host select in the draft', !!hostSel());
    const asked = called('machines-list').slice(-1)[0];
    check('machines-list is asked for a ticketless work session started here',
      !!asked && asked.params.workspace === 'Corveil' && asked.params.mode === 'work'
      && asked.params.route === 'local' && asked.params.ticketless === true && asked.params.agent === 'claude-code');
    const values = Array.from(hostSel().options).map((o) => o.value);
    check('Automatic, This machine and each other machine', values.join() === ['auto', 'this', MINI, TOWER].join());
    check('Automatic is the default', hostSel().value === 'auto');
    check('This machine names this machine', optionFor('this').textContent === 'This machine (laptop)');
    check('a machine that can\'t take it is greyed out with its reason',
      optionFor(TOWER).disabled && optionFor(TOWER).textContent === 'Tower — offline');
    check('one Automatic only passes over stays selectable, with its reason',
      !optionFor(MINI).disabled && optionFor(MINI).textContent === 'Mini — ticketless sessions not confirmed');
    check('Automatic\'s note says it keeps a ticketless session here',
      hostNote().textContent.startsWith('Automatic keeps it on this machine now: Crow can’t see whether your other '
        + 'machines can start a ticketless session'));
  }

  console.log('\n⌘⇧H cycles the hosts that can take it');
  {
    cycleKey();
    check('Automatic → This machine', hostSel().value === 'this');
    cycleKey();
    check('This machine → Mini', hostSel().value === MINI);
    cycleKey();
    check('past Tower, back to Automatic', hostSel().value === 'auto');
    cycleKey();
    cycleKey();
    check('and round to Mini again', hostSel().value === MINI);
    check('Mini\'s note says what it needs there',
      hostNote().textContent.startsWith('Mini gets it through Corveil dispatch and starts it on a branch of its own. '
        + 'It needs the threads.children trial')
      && hostNote().textContent.includes('a clone of it in the workspace’s folder there')
      && hostNote().textContent.includes('Corveil doesn’t say whether it takes dispatch'));
  }

  console.log('\nAnother machine picked by hand');
  {
    calls.length = 0;
    const answer = deferred();
    spawnAnswer = () => answer.promise;
    choose(repoSel(), 'api');
    type('Fix the font on the login page');
    enter();
    await drain();
    const sent = lastSpawn();
    check('Start sends spawn-child with the host',
      !!sent && sent.params.host === MINI && sent.params.repo === 'api' && sent.params.workspace === 'Corveil'
      && sent.params.task === 'Fix the font on the login page' && !sent.params.parent_session_id);
    check('and no prompt of the Host field\'s own', !('prompt' in sent.params));
    check('its row says it is sending to Mini',
      startingRows().length === 1 && startingRows()[0].textContent.includes('Sending to Mini…'));
    answer.resolve({
      run_id: 'r1', status: 'queued', dispatched: true, base_url: 'https://corveil.example', workspace_name: 'Corveil',
      repo: 'acme/api', host: { machine_uid: MINI, label: 'Mini', this_machine: false, automatic: false },
      warning: 'Mini starts it only with the threads.children trial and the SDK runtime for work sessions on there, '
        + 'acme/api tracked by workspace Corveil, and a clone of it in that workspace\'s folder there: Crow can\'t see '
        + 'those from here, so if one is missing the run is refused there. crow dispatch-status r1 shows whether it '
        + 'was taken',
    });
    await drain();
    check('the row goes: no session arrives here', startingRows().length === 0 && T.pending.length === 0);
    check('nothing opens', T.opened.length === 1);
    check('the draft is fresh for the next one', T.board === 'new-session' && ta().value === '');
    check('a toast names the machine and the run',
      !!toast() && toast().textContent.startsWith('Sent to Mini: the session is queued there.')
      && toast().textContent.includes('crow dispatch-status r1'));
    check('the host picked by hand stays picked', hostSel().value === MINI);
    await openDraft();
    check('and stays picked when the draft opens again', hostSel().value === MINI);
    toast() && toast().remove();
  }

  console.log('\nThe host picked by hand outlives the draft\'s card');
  {
    type('Left and come back to');
    T.openBoard('inbox');
    await drain();
    check('another board takes the pane', T.board === 'inbox' && !hostSel());
    const listing = deferred();
    machinesAnswer = () => listing.promise;
    await openDraft();
    check('back on the draft, the text is kept', ta().value === 'Left and come back to');
    check('and Mini is still the host, greyed out until the listing answers',
      hostSel().value === MINI && optionFor(MINI).disabled && optionFor(MINI).textContent === 'Mini — checking');
    calls.length = 0;
    enter();
    await drain();
    check('Start waits for the listing, saying so',
      called('spawn-child').length === 0
      && hostNote().textContent === 'Asking whether Mini can take it. Press Start again in a moment.');
    listing.resolve(machines());
    await drain();
    check('once it answers, Mini can take it, and is still the host',
      !optionFor(MINI).disabled && hostSel().value === MINI && ta().value === 'Left and come back to');
    machinesAnswer = () => machines();
    T.openSession('elsewhere');
    await drain();
    check('a session takes the pane', T.board !== 'new-session' && !hostSel());
    await openDraft();
    check('back again, Mini is still the host', hostSel().value === MINI);
    calls.length = 0;
    enter();
    await drain();
    check('and Start sends it to Mini',
      !!lastSpawn() && lastSpawn().params.host === MINI && lastSpawn().params.task === 'Left and come back to');
    check('which queues it there', !!toast() && toast().textContent.startsWith('Sent to Mini'));
    toast() && toast().remove();
    T.opened.length = 1;
  }

  console.log('\nA refused pick keeps the text');
  {
    spawnAnswer = () => Promise.reject(rpcError('Mini can\'t take it: offline', -32000));
    type('Add a dark mode toggle');
    enter();
    await drain();
    check('the text is back in the draft', ta().value === 'Add a dark mode toggle');
    check('with crowd\'s reason', errorBox().textContent === 'Mini can\'t take it: offline' && !errorBox().hidden);
    check('and no row is left', startingRows().length === 0);

    // The next listing greys the Mini out: Start says why, and sends nothing.
    machinesAnswer = () => machines({ machines: machines().machines.map((m) => (m.machine_uid === MINI
      ? Object.assign({}, m, { skip: 'offline', skip_text: 'offline', pickable: false }) : m)) });
    await openDraft();
    check('the Mini is greyed out, and still the host', optionFor(MINI).disabled && hostSel().value === MINI);
    calls.length = 0;
    enter();
    await drain();
    check('Start sends nothing', called('spawn-child').length === 0);
    check('and says why under the select',
      hostNote().textContent.startsWith('Mini isn’t available now (offline)')
      && hostNote().classList.contains('machine-host-problem'));
    machinesAnswer = () => machines();
    await openDraft();
  }

  console.log('\ncrowd\'s "may still be queued" is a lost answer');
  {
    check('the Mini can take it again', !optionFor(MINI).disabled && hostSel().value === MINI);
    const lost = 'Crow didn\'t hear back from https://corveil.example (timed out), so the session may still be '
      + 'queued for Mini: check Mini\'s sidebar before you start it again';
    spawnAnswer = () => Promise.reject(rpcError(lost, -32010));
    type('Add a dark mode toggle');
    enter();
    await drain();
    check('the prompt leaves the draft, so Enter can\'t queue it twice', ta().value === '');
    check('the draft says what crowd said', errorBox().textContent === lost + '.');
    check('its row stays, saying where it may be',
      startingRows().length === 1 && startingRows()[0].textContent.includes('Lost touch: it may be queued for Mini'));
    // A local session named like it doesn't settle a start sent elsewhere.
    currentSessions = [{ id: 'local-1', name: 'api-add-dark-mode-toggle', status: 'active', kind: 'work',
      agent_kind: 'claude-code', agent_runtime: 'sdk', ticket_url: null, parent_session_id: null, repo: 'api' }];
    await T.refreshSessions();
    await drain();
    check('a session here doesn\'t settle it', T.pending.length === 1 && T.pending[0].state === 'unknown');
    startingRows()[0].querySelector('.qs-dismiss').click();
    await drain();
    check('it goes when dismissed', startingRows().length === 0 && T.pending.length === 0);
    currentSessions = [];
  }

  console.log('\nThis machine starts it here');
  {
    calls.length = 0;
    spawnAnswer = null;
    choose(hostSel(), 'this');
    type('Fix the font on the login page');
    enter();
    await drain();
    const sent = lastSpawn();
    check('spawn-child with host this', !!sent && sent.params.host === 'this');
    check('the session opens as before', T.opened.slice(-1)[0] === 'new-1');
    toast() && toast().remove();
  }

  console.log('\nA remote browser');
  {
    T.local = false;
    T.picker = false;
    T.picker = true;
    await openDraft();
    check('Automatic and the other machines are greyed out',
      optionFor('auto').disabled && optionFor(MINI).disabled && !optionFor('this').disabled);
    check('This machine is the host', hostSel().value === 'this');
    calls.length = 0;
    type('Fix the font on the login page');
    enter();
    await drain();
    check('Start sends host this', !!lastSpawn() && lastSpawn().params.host === 'this');
  }

  console.log('\nThe browser turns out to be local after the draft is drawn');
  {
    // Drawn with isLocal still false, as during a page load whose
    // /auth/context hasn't answered. Then loadUIConfig learns it is local.
    await openDraft();
    check('drawn as remote', optionFor(MINI).disabled && optionFor('auto').disabled);
    window.fetch = async (url) => ({ ok: String(url) === '/auth/context', json: async () => ({ local: true }) });
    calls.length = 0;
    await T.loadUIConfig();
    await drain();
    check('loadUIConfig knows it is local', T.local === true);
    check('Automatic and Mini can be picked, with no "+" in between',
      T.board === 'new-session' && !optionFor('auto').disabled && !optionFor(MINI).disabled
      && optionFor(MINI).textContent === 'Mini — ticketless sessions not confirmed');
    check('the note no longer says another machine is local-only',
      !hostNote().textContent.includes('only from a browser on this machine'));
    check('a host picked by hand is kept', hostSel().value === 'this');
    choose(hostSel(), MINI);
    check('and Mini can be picked', hostSel().value === MINI && !hostSel().selectedOptions[0].disabled);
    choose(hostSel(), 'this');
  }

  console.log('\nlist-sessions turning machines.picker off');
  {
    T.picker = false;
    T.picker = true;
    await openDraft();
    type('Kept text');
    T.onFlags({ 'machines.picker': false });
    await drain();
    check('takes the Host select away', !hostSel());
    check('and keeps the text', ta().value === 'Kept text');
    T.onFlags({ 'machines.picker': true });
    await drain();
    check('and brings it back', !!hostSel() && ta().value === 'Kept text');
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall ok');
  process.exit(failed ? 1 : 0);
})();
