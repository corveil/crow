const { JSDOM } = require('jsdom');
const vm = require('vm');
const fs = require('fs');
const { loadClientSource, WEB } = require('./load-client');

// crow#1624: switching a work session between the terminal and the SDK runtime
// from the web. Runs the real client scripts under jsdom against a stubbed rpc:
//   - the header pill reads Terminal or SDK, shows for Claude Code work
//     sessions, reviews (crow#1635) and Managers (crow#1634) while the SDK
//     runtime flag is on or the session already runs on the SDK, and never for
//     jobs or other agents;
//   - a click confirms, then calls set-runtime; the pill is busy meanwhile and
//     the sessions, header and terminals refresh afterwards;
//   - a mid-turn refusal offers "Switch anyway", which retries with force;
//   - the session menu offers the same switch beside "Switch agent…";
//   - the pill gets a finger-sized target at phone width.
const epilogue = `
;globalThis.__t = {
  renderHeader(s){ return renderHeader(s); },
  menuItems(s){ return sessionMenuItems(s); },
  uiConfig,
  get sessions(){ return sessions; },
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

const ID = 'DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD';
const doc = window.document;

function pill() { return doc.querySelector('#detail-header .runtime-pill'); }
function pillLabel() {
  const p = pill();
  if (!p) return null;
  const spans = [...p.querySelectorAll('span')];
  return (spans.length ? spans[spans.length - 1].textContent : p.textContent).trim();
}
function dialog() { return doc.querySelector('.modal-dialog-backdrop'); }
function dialogText() {
  const body = doc.querySelector('.modal-dialog-backdrop .text-prompt-body');
  return body ? body.textContent : '';
}
function dialogButton(text) {
  return [...doc.querySelectorAll('.modal-dialog-backdrop .text-prompt-btn')]
    .find((b) => b.textContent === text) || null;
}
function closeDialogs() {
  doc.querySelectorAll('.modal-dialog-backdrop').forEach((b) => (b.__finish ? b.__finish(false) : b.remove()));
}

function work(extra) {
  return Object.assign({
    id: ID, name: 'switchy', status: 'active', kind: 'work',
    agent_kind: 'claude-code', agent_runtime: 'terminal', worktree_path: '/wt',
  }, extra || {});
}

// `server.row` is what list-sessions returns next; `reply(params)` answers
// set-runtime.
function setup({ flag = true, row = work(), reply = () => Promise.resolve({}) } = {}) {
  closeDialogs();
  const calls = [];
  const server = { row, reply };
  T.uiConfig.sdkRuntimeEnabled = flag;
  T.sessions = [row];
  T.selectedId = row.id;
  T.live = {};
  T.rpc = (method, params) => {
    calls.push({ method, params });
    if (method === 'list-sessions') return Promise.resolve({ sessions: [server.row] });
    if (method === 'list-sessions-live') return Promise.resolve({ sessions: {} });
    if (method === 'list-terminals') return Promise.resolve({ terminals: [] });
    if (method === 'set-runtime') return server.reply(params);
    return Promise.resolve({});
  };
  T.renderHeader(row);
  return { calls, server };
}
const switches = (calls) => calls.filter((c) => c.method === 'set-runtime');

(async () => {
  console.log('Where the pill shows:');
  {
    setup({ flag: true });
    check('a terminal work session reads Terminal while the flag is on', pillLabel() === 'Terminal');
    check('it is enabled', !!pill() && pill().disabled === false);
    setup({ flag: false });
    check('no pill for a terminal session while the flag is off', pill() === null);
    setup({ flag: false, row: work({ agent_runtime: 'sdk' }) });
    check('an SDK session reads SDK even with the flag off', pillLabel() === 'SDK');
    check('and is marked as the SDK runtime', pill().classList.contains('runtime-sdk'));
    setup({ flag: true, row: work({ kind: 'review' }) });
    check('a review session reads Terminal too (crow#1635)', pillLabel() === 'Terminal');
    setup({ flag: false, row: work({ kind: 'review', agent_runtime: 'sdk' }) });
    check('an SDK review reads SDK with the flag off', pillLabel() === 'SDK');
    setup({ flag: true, row: work({ kind: 'review', agent_kind: 'codex' }) });
    check('never on another agent\'s review', pill() === null);
    setup({ flag: true, row: work({ kind: 'manager', agent_kind: 'claude-code', worktree_path: null }) });
    check('a Claude Code Manager reads Terminal while the flag is on (crow#1634)', pillLabel() === 'Terminal');
    setup({ flag: false, row: work({ kind: 'manager', agent_kind: 'claude-code', agent_runtime: 'sdk', worktree_path: null }) });
    check('an SDK Manager reads SDK even with the flag off, so it can come back', pillLabel() === 'SDK');
    setup({ flag: true, row: work({ kind: 'manager', agent_kind: 'codex', worktree_path: null }) });
    check('never on a Manager running another agent', pill() === null);
    setup({ flag: true, row: work({ kind: 'job' }) });
    check('never on a job', pill() === null);
    setup({ flag: true, row: work({ agent_kind: 'codex' }) });
    check('never for another coding agent', pill() === null);
  }

  console.log('\nA Codex work session, review or Manager has the pill, as crowd says (crow#1874):');
  {
    setup({ flag: true, row: work({ agent_kind: 'codex', runtime_switchable: true }) });
    check('a terminal Codex work session reads Terminal while the flag is on', pillLabel() === 'Terminal');
    setup({ flag: false, row: work({ agent_kind: 'codex', runtime_switchable: true, agent_runtime: 'sdk' }) });
    check('an SDK Codex work session reads SDK with the flag off, so it can come back', pillLabel() === 'SDK');
    setup({ flag: true, row: work({ kind: 'review', agent_kind: 'codex', runtime_switchable: true }) });
    check('a terminal Codex review reads Terminal', pillLabel() === 'Terminal');
    setup({ flag: false, row: work({ kind: 'manager', agent_kind: 'codex', runtime_switchable: true, agent_runtime: 'sdk', worktree_path: null }) });
    check('an SDK Codex Manager reads SDK with the flag off, so it can come back', pillLabel() === 'SDK');
    setup({ flag: true, row: work({ kind: 'review', agent_kind: 'codex', runtime_switchable: false }) });
    check('a session crowd says can\'t switch has none', pill() === null);
    const { calls } = setup({
      flag: true, row: work({ agent_kind: 'codex', runtime_switchable: true }),
      reply: () => Promise.resolve({ session_id: ID, agent_runtime: 'sdk', conversation_id: 't', changed: true }),
    });
    pill().click();
    await settle();
    dialogButton('Switch').click();
    await settle();
    const sent = switches(calls);
    check('its click sends set-runtime to the SDK', sent.length === 1 && sent[0].params.runtime === 'sdk');
    closeDialogs();
  }

  console.log('\nA click confirms, then switches and refreshes:');
  {
    let release;
    const { calls, server } = setup({
      flag: true,
      reply: () => new Promise((resolve) => { release = resolve; }),
    });
    pill().click();
    await settle();
    check('a confirm dialog opens', !!dialog());
    check('it names the session and the SDK runtime',
      dialogText().includes('switchy') && dialogText().includes('SDK runtime'));
    check('nothing is sent before the confirm', switches(calls).length === 0);
    dialogButton('Switch').click();
    await settle();
    const sent = switches(calls);
    check('set-runtime is sent once', sent.length === 1);
    check('with the session and target runtime',
      sent[0] && sent[0].params.session_id === ID && sent[0].params.runtime === 'sdk');
    check('without force', sent[0] && !('force' in sent[0].params));
    check('the pill is busy while it runs', !!pill() && pill().disabled === true && pillLabel() === 'Switching…');
    server.row = work({ agent_runtime: 'sdk' });
    release({ session_id: ID, agent_runtime: 'sdk', conversation_id: 'c', changed: true });
    await settle();
    const after = calls.slice(calls.indexOf(sent[0]) + 1).map((c) => c.method);
    check('the sessions refresh', after.includes('list-sessions'));
    check('the terminals refresh', after.includes('list-terminals'));
    check('the header now reads SDK', pillLabel() === 'SDK');
    check('and is no longer busy', pill().disabled === false);
    check('no error dialog', !dialog());
  }

  console.log('\nCancel sends nothing:');
  {
    const { calls } = setup({ flag: false, row: work({ agent_runtime: 'sdk' }) });
    pill().click();
    await settle();
    check('the dialog offers the terminal', dialogText().includes('terminal'));
    dialogButton('Cancel').click();
    await settle();
    check('no set-runtime', switches(calls).length === 0);
    check('the pill still reads SDK', pillLabel() === 'SDK');
  }

  console.log('\nA mid-turn refusal offers "Switch anyway", which forces:');
  {
    const MID = 'switchy is mid-turn (a turn is running). Wait for the turn to end, or switch anyway with --force.';
    const { calls } = setup({
      flag: true,
      row: work({ agent_runtime: 'sdk' }),
      reply: (p) => (p.force
        ? Promise.resolve({ session_id: ID, agent_runtime: 'terminal', changed: true, terminal_id: 'T' })
        : Promise.reject(new Error(MID))),
    });
    pill().click();
    await settle();
    dialogButton('Switch').click();
    await settle();
    check('a second dialog offers Switch anyway', !!dialogButton('Switch anyway'));
    check('it explains the turn', dialogText().includes('mid-turn') && dialogText().includes('a turn is running'));
    check('it never shows the CLI flag', !dialogText().includes('--force'));
    dialogButton('Switch anyway').click();
    await settle();
    const sent = switches(calls);
    check('set-runtime was retried', sent.length === 2);
    check('the retry carries force', sent[1] && sent[1].params.force === true && sent[1].params.runtime === 'terminal');
    check('no dialog left', !dialog());
  }

  console.log('\nDeclining "Switch anyway" stops there:');
  {
    const { calls } = setup({
      flag: true,
      reply: () => Promise.reject(new Error('switchy is mid-turn (its agent is working). Wait for the turn to end, or switch anyway with --force.')),
    });
    pill().click();
    await settle();
    dialogButton('Switch').click();
    await settle();
    dialogButton('Cancel').click();
    await settle();
    check('only the first attempt was sent', switches(calls).length === 1);
    check('the pill is usable again', pill().disabled === false && pillLabel() === 'Terminal');
  }

  console.log('\nAny other failure is reported, and the session still refreshes:');
  {
    const { calls, server } = setup({
      flag: true,
      reply: () => {
        // The runner didn't start, so crowd left it on a fresh terminal.
        server.row = work({ agent_runtime: 'terminal' });
        return Promise.reject(new Error("The SDK runtime didn't start: no node. The session is back on its terminal."));
      },
    });
    pill().click();
    await settle();
    dialogButton('Switch').click();
    await settle();
    check('an error dialog says why', dialogText().startsWith('Switch runtime failed:') && dialogText().includes('no node'));
    check('it is not a mid-turn retry', !dialogButton('Switch anyway'));
    const sent = switches(calls)[0];
    const after = calls.slice(calls.indexOf(sent) + 1).map((c) => c.method);
    check('the sessions and terminals refreshed', after.includes('list-sessions') && after.includes('list-terminals'));
    check('the pill reads Terminal', pillLabel() === 'Terminal');
  }

  console.log('\nThe session menu:');
  {
    const labels = (row) => T.menuItems(row).filter((i) => !i.sep).map((i) => i.label);
    T.uiConfig.sdkRuntimeEnabled = true;
    const onTerminal = labels(work());
    check('a terminal session offers Switch to SDK runtime', onTerminal.includes('Switch to SDK runtime'));
    check('right after Switch agent…',
      onTerminal.indexOf('Switch to SDK runtime') === onTerminal.indexOf('Switch agent…') + 1);
    check('an SDK session offers Switch to terminal runtime',
      labels(work({ agent_runtime: 'sdk' })).includes('Switch to terminal runtime'));
    check('a review session offers it too', labels(work({ kind: 'review' })).includes('Switch to SDK runtime'));
    check('not for a job', !labels(work({ kind: 'job' })).some((l) => /runtime/.test(l)));
    check('a Manager offers Switch to SDK runtime (crow#1634)',
      labels(work({ kind: 'manager', worktree_path: null })).includes('Switch to SDK runtime'));
    check('the primary Manager too',
      labels(work({ kind: 'manager', is_primary_manager: true, worktree_path: null, agent_runtime: 'sdk' })).includes('Switch to terminal runtime'));
    T.uiConfig.sdkRuntimeEnabled = false;
    check('flag off: no switch to the SDK', !labels(work()).some((l) => /runtime/.test(l)));
    check('flag off: an SDK session can still come back',
      labels(work({ agent_runtime: 'sdk' })).includes('Switch to terminal runtime'));

    const { calls } = setup({ flag: true });
    T.menuItems(work()).find((i) => i.label === 'Switch to SDK runtime').action();
    await settle();
    dialogButton('Switch').click();
    await settle();
    const sent = switches(calls);
    check('the menu item switches through the same path', sent.length === 1 && sent[0].params.runtime === 'sdk');
  }

  console.log('\nPhone width:');
  {
    const css = fs.readFileSync(WEB + 'app.css', 'utf8');
    const phone = [...css.matchAll(/@media \(max-width: 720px\)[^{]*\{([\s\S]*?)\n\}/g)].map((m) => m[1]).join('\n');
    check('the pill gets a finger-sized target at ≤720px', /\.runtime-pill\s*\{[^}]*min-height:\s*32px/.test(phone));
    check('it never wraps its label', /\.runtime-pill\s*\{[^}]*white-space:\s*nowrap/.test(css));
    check('the header row wraps at ≤720px', /\.detail-top\s*\{\s*flex-wrap:\s*wrap/.test(phone));
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
