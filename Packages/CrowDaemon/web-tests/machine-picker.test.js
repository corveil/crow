const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1832: picking the machine a new Manager runs on (machine-picker.js, the
// New Manager dialog in sidebar-chrome.js, Settings → Integrations →
// Machines). Runs the real client + Settings scripts under jsdom against a
// stubbed rpc, and checks:
//   - with the machines.picker flag off, the dialog has no Host and never
//     asks machines-list; a job's dialog has none with the flag on either;
//   - on, the Host select offers Automatic, this machine and each other
//     machine once, greys out one that can't take it with its reason, and
//     re-reads the machines when the workspace changes;
//   - ⌘⇧H cycles the machines that can take it;
//   - machines-list is asked for the first message as typed (none, its
//     size), again when it crosses blank or 16 KB, so the note, the greyed
//     machines and Automatic say what Create will do;
//   - another machine needs a first message (of up to 16 KB); then
//     create-manager goes with host and prompt, and a toast names the machine;
//   - a machine picked by hand that the next answer greys out or leaves out
//     stays picked: Create waits and asks again, and never sends Automatic;
//   - a machine whose dispatch opt-in Corveil doesn't report can be picked by
//     hand, with a warning in the note and the toast;
//   - a create-manager error (no machine fits) shows its reasons in the
//     dialog, which stays open with the first message kept;
//   - a remote browser gets this machine only;
//   - Settings → Integrations → Machines sets a weight through
//     machines-weight-set, only with the flag on;
//   - list-sessions' flags turn the picker on and off.

const epilogue = `
;globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  set picker(v) { machinesPickerOn = v; },
  get picker() { return machinesPickerOn; },
  set local(v) { uiConfig.isLocal = v; },
  open(opts) { return openNewManagerDialog(opts); },
  options(list, local) { return machineHostOptions(list, local); },
  onFlags(flags) { machinePickerOnFlags(flags); },
  toastText(result) { return machinePickToastText(result); },
  failureText(e, params) { return machineCreateFailureText(e, params); },
  promptBytes(text) { return machinePromptBytes(text); },
  openSettings: (tab) => window.openSettings(tab),
};
`;

const MARKUP = `<!doctype html><html><body>
  <div id="app">
    <aside id="sidebar"></aside>
    <main id="detail">
      <header id="detail-header"></header>
      <div id="tabbar"></div>
      <div id="terminal-wrap"><div id="terminal"></div></div>
      <div id="board"></div>
      <div id="detail-empty"><div class="empty-msg"></div></div>
    </main>
  </div>
  <div id="statusbar"></div>
</body></html>`;

let pass = 0;
let fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name); }
};

const ME = '11111111-2222-4333-8444-555555555555';
const MINI = 'BBBB0000-0000-4000-8000-0000000000B1';
const TOWER = 'CCCC0000-0000-4000-8000-0000000000C1';
const BOX = 'DDDD0000-0000-4000-8000-0000000000D1';

const row = (over) => Object.assign({
  online: true, weight: 'normal', weight_value: 50, always_on: false, cores: 8,
  cpu: 0.1, free_memory: 0.5, score: 180, skip: null, skip_text: null, pickable: true, dispatch_confirmed: true,
}, over);

// machines-list for a workspace: this machine, the Mini (Automatic's pick),
// the Tower over 95% CPU, the Box offline, and the Mini again from a second
// gateway.
const LIST = {
  machines: [
    row({ machine_uid: ME, label: 'laptop', this_machine: true, cpu: 0.5, score: 100 }),
    row({ machine_uid: MINI, label: 'Mini', always_on: true }),
    row({ machine_uid: TOWER, label: 'Tower', cpu: 0.97, score: null, skip: 'busy', skip_text: 'over 95% CPU', pickable: false }),
    row({ machine_uid: BOX, label: 'Box', online: false, score: null, skip: 'offline', skip_text: 'offline', pickable: false }),
    row({ machine_uid: MINI.toLowerCase(), label: 'Mini' }),
  ],
  errors: [],
  auto: { machine_uid: MINI, label: 'Mini', this_machine: false, automatic: true },
  flag: { key: 'machines.picker', on: true },
};

// The answer for a first message crowd can't send the Mini: none (Corveil
// queues a Manager only with one), or one over 16 KB. Automatic keeps it here.
const withMini = (over) => Object.assign({}, LIST, {
  machines: LIST.machines.map((m) => (m.label === 'Mini' ? Object.assign({}, m, over) : m)),
  auto: { machine_uid: ME, label: 'laptop', this_machine: true, automatic: true },
});

// machines-list as crowd answers it for the message as typed.
function listFor(params) {
  if (params.has_prompt === false) {
    return withMini({ skip: 'needs_prompt', skip_text: 'needs a first message', pickable: false });
  }
  if (params.prompt_bytes > 16 * 1024) {
    return withMini({ skip: 'prompt_too_long', skip_text: 'first message over 16 KB', pickable: false });
  }
  return LIST;
}

const WORKSPACES = [{ id: 'w1', name: 'Acme' }, { id: 'w2', name: 'Corveil' }];

// `handler(method, params)` answers what the defaults below don't; `list`
// answers machines-list; `calls` records every rpc.
function load({
  local = true, picker = true, list = listFor, handler = () => Promise.reject(new Error('not stubbed')),
} = {}) {
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setTimeout = () => 0;
  window.setInterval = () => 0;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.fetch = (url) => {
    if (String(url).startsWith('/auth/context')) {
      return Promise.resolve({ ok: true, json: () => Promise.resolve({ local: !!local }) });
    }
    return Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) });
  };
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

  const ctx = dom.getInternalVMContext();
  try {
    vm.runInContext(loadClientSource() + epilogue + loadSettingsSource(), ctx, { filename: 'app+settings.js' });
  } catch (e) {
    console.log('[load warn]', e.message);
  }
  const T = ctx.__t;
  if (!T) throw new Error('epilogue did not run');
  const calls = [];
  T.setRpc((method, params, opts) => {
    calls.push({ method, params, opts });
    if (method === 'get-config') return Promise.resolve({ config: '{}', dev_root: '/dev' });
    if (method === 'list-agents') {
      return Promise.resolve({ agents: [{ kind: 'claude-code', name: 'Claude Code', default: true }, { kind: 'codex', name: 'Codex' }] });
    }
    if (method === 'workspace-list') return Promise.resolve({ workspaces: WORKSPACES });
    if (method === 'agents-get') return Promise.resolve({ agents: { effective: { manager: 'claude-code' } } });
    if (method === 'defaults-get') return Promise.resolve({ defaults: { manager_workspace: 'Acme' } });
    if (method === 'machines-list') return Promise.resolve(list(params || {}));
    return handler(method, params);
  });
  T.local = local;
  T.picker = picker;
  return { T, window, calls, doc: window.document };
}

const settle = async (n = 80) => { for (let i = 0; i < n; i++) await Promise.resolve(); };

async function openDialog(h, opts) {
  h.T.open(opts);
  await settle();
  const card = h.doc.querySelector('.new-manager-card');
  if (!card) throw new Error('the dialog never opened');
  return card;
}

const hostSelect = (card) => card.querySelector('.machine-host-select');
const options = (card) => Array.from(hostSelect(card).options).map((o) => ({ value: o.value, text: o.textContent, disabled: o.disabled }));
const buttonByText = (root, text) => Array.from(root.querySelectorAll('button')).find((b) => b.textContent.trim() === text) || null;
const key = (h, init) => h.doc.dispatchEvent(new h.window.KeyboardEvent('keydown', Object.assign({ bubbles: true, cancelable: true }, init)));
const cycle = (h) => key(h, { key: 'H', code: 'KeyH', metaKey: true, shiftKey: true });

(async () => {
  console.log('Flag off: no Host, no machines-list:');
  {
    const h = load({ picker: false, handler: (m) => (m === 'create-manager' ? Promise.resolve({ session_id: 's1' }) : Promise.reject(new Error(m))) });
    const card = await openDialog(h);
    check('no Host select', hostSelect(card) === null);
    check('no first message', card.querySelector('.machine-host-prompt') === null);
    buttonByText(card, 'Create').click();
    await settle();
    const create = h.calls.find((c) => c.method === 'create-manager');
    check('create-manager goes without host', !!create && create.params.host === undefined && create.params.workspace === 'Acme');
    check('machines-list never asked', !h.calls.some((c) => c.method === 'machines-list'));
  }

  console.log('Flag on: the Host select:');
  {
    const h = load();
    const card = await openDialog(h);
    const sel = hostSelect(card);
    check('a Host select', !!sel);
    const ask = h.calls.filter((c) => c.method === 'machines-list');
    check('machines-list asked for the workspace and a Manager, with no first message yet',
      ask.length === 1 && ask[0].params.workspace === 'Acme' && ask[0].params.mode === 'manager'
      && ask[0].params.agent === 'claude-code' && ask[0].params.has_prompt === false
      && ask[0].params.prompt_bytes === undefined);
    const opts = options(card);
    check('Automatic, this machine, then each other machine once',
      opts.map((o) => o.value).join(',') === ['auto', 'this', MINI, TOWER, BOX].join(','));
    check('this machine is named', opts[1].text === 'This machine (laptop)');
    check('Automatic is the default', sel.value === 'auto');
    const tower = opts.find((o) => o.value === TOWER);
    check('a busy machine is greyed out with its reason', tower.disabled && tower.text === 'Tower — over 95% CPU');
    const box = opts.find((o) => o.value === BOX);
    check('an offline machine is greyed out with its reason', box.disabled && box.text === 'Box — offline');
    // The first message is what the Mini lacks, so it can still be picked.
    const mini = opts.find((o) => o.value === MINI);
    check('the Mini can be picked, saying it needs a first message',
      !mini.disabled && mini.text === 'Mini — needs a first message');
    let note = card.querySelector('.machine-host-note').textContent;
    check('the note says Automatic keeps it here, as Create would',
      note === 'Automatic keeps it on this machine now: another machine needs a first message.');

    // A first message: asked again, and now Automatic sends it to the Mini.
    const prompt = card.querySelector('.machine-host-prompt');
    prompt.value = 'Hello';
    prompt.oninput();
    check('until it answers, the note claims no pick',
      card.querySelector('.machine-host-note').textContent
        === 'Automatic picks the least-loaded machine that can take it when you create it.');
    await settle();
    let asks = h.calls.filter((c) => c.method === 'machines-list');
    check('a first message asks again, with its size',
      asks.length === 2 && asks[1].params.has_prompt === true && asks[1].params.prompt_bytes === 5);
    note = card.querySelector('.machine-host-note').textContent;
    check('the note names Automatic\'s pick', note === 'Automatic picks Mini now, through Corveil dispatch.');
    prompt.value = 'Hello there, é';
    prompt.oninput();
    await settle();
    asks = h.calls.filter((c) => c.method === 'machines-list');
    check('more of a first message doesn\'t ask again', asks.length === 2);
    prompt.value = '   ';
    prompt.oninput();
    await settle();
    asks = h.calls.filter((c) => c.method === 'machines-list');
    check('clearing it asks again', asks.length === 3 && asks[2].params.has_prompt === false);

    // Another workspace: the machines are read again for it.
    const ws = Array.from(card.querySelectorAll('select')).find((s) => Array.from(s.options).some((o) => o.value === 'Corveil'));
    ws.value = 'Corveil';
    ws.onchange();
    await settle();
    const again = h.calls.filter((c) => c.method === 'machines-list');
    check('a new workspace asks again', again.length === 4 && again[3].params.workspace === 'Corveil');

    // ⌘⇧H: Automatic → this machine → Mini → Automatic, past the greyed ones.
    const seen = [sel.value];
    for (let i = 0; i < 3; i++) { cycle(h); seen.push(sel.value); }
    check('⌘⇧H cycles the machines that can take it', seen.join(',') === ['auto', 'this', MINI, 'auto'].join(','));
  }

  console.log('Another machine needs a first message, then goes with host and prompt:');
  {
    const h = load({ handler: (m) => (m === 'create-manager'
      ? Promise.resolve({ run_id: 'r1', status: 'queued', dispatched: true,
        host: { machine_uid: MINI, label: 'Mini', this_machine: false, automatic: false } })
      : Promise.reject(new Error(m))) });
    const card = await openDialog(h);
    hostSelect(card).value = MINI;
    hostSelect(card).onchange();
    buttonByText(card, 'Create').click();
    await settle();
    check('without a first message nothing is created', !h.calls.some((c) => c.method === 'create-manager'));
    const note = card.querySelector('.machine-host-note');
    check('the note says why, in red', note.textContent === 'Mini needs a first message: Corveil sends the Manager with one.'
      && note.classList.contains('machine-host-problem'));
    check('the dialog stays open', h.doc.querySelector('.new-manager-card') === card);

    const prompt = card.querySelector('.machine-host-prompt');
    prompt.value = '  Triage the inbox  ';
    prompt.oninput();
    // Enter in the first message is a new line, not Create.
    prompt.dispatchEvent(new h.window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
    await settle();
    check('Enter in the first message doesn\'t create', !h.calls.some((c) => c.method === 'create-manager'));
    buttonByText(card, 'Create').click();
    await settle();
    const creates = h.calls.filter((c) => c.method === 'create-manager');
    check('one create-manager', creates.length === 1);
    const p = creates[0] && creates[0].params;
    check('with the host, the trimmed first message, the workspace and the agent',
      !!p && p.host === MINI && p.prompt === 'Triage the inbox' && p.workspace === 'Acme' && p.agent_kind === 'claude-code');
    const toast = h.doc.querySelector('.machine-pick-toast');
    check('a toast names the machine', !!toast && toast.textContent === 'Sent to Mini: the Manager is queued there.');
  }

  console.log('Automatic: host auto, and the toast names its pick:');
  {
    const h = load({ handler: (m) => (m === 'create-manager'
      ? Promise.resolve({ run_id: 'r2', status: 'queued', dispatched: true,
        host: { machine_uid: MINI, label: 'Mini', this_machine: false, automatic: true },
        warning: 'Mini names and runs the Manager by its own defaults: name weren\'t sent' })
      : Promise.reject(new Error(m))) });
    const card = await openDialog(h);
    card.querySelector('.machine-host-prompt').value = 'Hello';
    buttonByText(card, 'Create').click();
    await settle();
    const create = h.calls.find((c) => c.method === 'create-manager');
    check('create-manager with host auto', !!create && create.params.host === 'auto' && create.params.prompt === 'Hello');
    const toast = h.doc.querySelector('.machine-pick-toast');
    check('the toast says Automatic picked the Mini', !!toast && toast.textContent.startsWith('Automatic picked Mini: the Manager is queued there.'));
    check('kept here by Automatic, the toast says so',
      h.T.toastText({ host: { this_machine: true, automatic: true, label: 'laptop' } }) === 'Automatic kept the Manager on this machine.');
    check('started here by hand, no toast', h.T.toastText({ host: { this_machine: true, automatic: false } }) === null);
    check('no host in the answer, no toast', h.T.toastText({ session_id: 's' }) === null);
  }

  console.log('No machine fits: the dialog stays open, says why and keeps the message:');
  {
    const message = 'No machine can take it: laptop (over 95% CPU), Mini (offline)';
    const h = load({ handler: (m) => (m === 'create-manager' ? Promise.reject(new Error(message)) : Promise.reject(new Error(m))) });
    const card = await openDialog(h);
    card.querySelector('.machine-host-prompt').value = 'Triage the inbox';
    buttonByText(card, 'Create').click();
    await settle();
    check('the dialog stays open', h.doc.querySelector('.new-manager-card') === card);
    const note = card.querySelector('.machine-host-note');
    check('the note shows each machine and its reason, in red',
      note.textContent === 'New manager failed: ' + message && note.classList.contains('machine-host-problem'));
    check('the first message is kept', card.querySelector('.machine-host-prompt').value === 'Triage the inbox');
    check('no alert over it', h.doc.querySelectorAll('.text-prompt-body').length === 0);
    check('Create can be pressed again', !buttonByText(card, 'Create').disabled);
    check('no toast', h.doc.querySelector('.machine-pick-toast') === null);
    const sent = h.calls.find((c) => c.method === 'create-manager');
    check('Automatic waits 90 s: the gateway\'s key and machines come first',
      sent.opts && sent.opts.timeoutMs === 90000);
  }

  console.log('The browser stops waiting: the dialog says the Manager may still start:');
  {
    const late = new Error('rpc timeout: create-manager (no response in 90s)');
    late.rpcTimeout = true;
    const h = load({ handler: (m) => (m === 'create-manager' ? Promise.reject(late) : Promise.reject(new Error(m))) });
    const card = await openDialog(h);
    card.querySelector('.machine-host-prompt').value = 'Triage the inbox';
    buttonByText(card, 'Create').click();
    await settle();
    check('not "failed", and a second Create is warned off, here and on the other machines',
      card.querySelector('.machine-host-note').textContent === 'Crow stopped waiting for the new Manager, but it '
        + 'may still start: check the sidebar here and on your other machines before you create another.');
    check('this machine by hand: only the sidebar here',
      h.T.failureText(late, { host: 'this' }) === 'Crow stopped waiting for the new Manager, but it may still start: '
        + 'check the sidebar before you create another.');
  }

  console.log('The connection to crowd closes during Create: the dialog says the Manager may still start:');
  {
    const closed = new Error('rpc: connection closed');
    closed.rpcClosed = true;
    const h = load({ handler: (m) => (m === 'create-manager' ? Promise.reject(closed) : Promise.reject(new Error(m))) });
    const card = await openDialog(h);
    card.querySelector('.machine-host-prompt').value = 'Triage the inbox';
    buttonByText(card, 'Create').click();
    await settle();
    check('not "failed", and a second Create is warned off, here and on the other machines',
      card.querySelector('.machine-host-note').textContent === 'The connection to Crow closed before it confirmed '
        + 'the new Manager, but it may still start: check the sidebar here and on your other machines before you '
        + 'create another.');
    check('the dialog stays open with the message kept',
      h.doc.querySelector('.new-manager-card') === card
        && card.querySelector('.machine-host-prompt').value === 'Triage the inbox');
    check('this machine by hand: only the sidebar here',
      h.T.failureText(closed, { host: 'this' }) === 'The connection to Crow closed before it confirmed the new '
        + 'Manager, but it may still start: check the sidebar before you create another.');
  }

  console.log('Corveil doesn\'t answer the send: the dialog says the Manager may still be queued:');
  {
    const lost = new Error('Crow didn\'t hear back from https://corveil.example (timed out), so the Manager may '
      + 'still be queued for Mini: check Mini\'s sidebar before you create another');
    lost.code = -32010;
    const h = load({ handler: (m) => (m === 'create-manager' ? Promise.reject(lost) : Promise.reject(new Error(m))) });
    const card = await openDialog(h);
    card.querySelector('.machine-host-prompt').value = 'Triage the inbox';
    buttonByText(card, 'Create').click();
    await settle();
    check('not "failed": the note is crowd\'s own words',
      card.querySelector('.machine-host-note').textContent === lost.message + '.');
    check('the dialog stays open with the message kept',
      h.doc.querySelector('.new-manager-card') === card
        && card.querySelector('.machine-host-prompt').value === 'Triage the inbox');
  }

  console.log('This machine by hand asks the gateway nothing, so keeps the usual wait:');
  {
    const h = load({ handler: (m) => (m === 'create-manager'
      ? Promise.resolve({ session_id: 's', host: { this_machine: true, automatic: false } })
      : Promise.reject(new Error(m))) });
    const card = await openDialog(h);
    hostSelect(card).value = 'this';
    hostSelect(card).onchange();
    buttonByText(card, 'Create').click();
    await settle();
    const sent = h.calls.find((c) => c.method === 'create-manager');
    check('the per-method limit applies', sent.params.host === 'this' && sent.opts.timeoutMs === undefined);
  }

  console.log('This machine busy and no first message: the dialog says what Create will do:');
  {
    // Automatic has nowhere to go until there is a first message for the Mini.
    const busy = (params) => (params.has_prompt === false
      ? Object.assign({}, listFor(params), {
        machines: [
          row({ machine_uid: ME, label: 'laptop', this_machine: true, cpu: 0.97, score: null, skip: 'busy', skip_text: 'over 95% CPU' }),
          row({ machine_uid: MINI, label: 'Mini', skip: 'needs_prompt', skip_text: 'needs a first message', pickable: false }),
        ],
        auto: null,
        auto_error: 'No machine can take it: laptop (over 95% CPU), Mini (needs a first message)',
      })
      : Object.assign({}, LIST, {
        machines: [
          row({ machine_uid: ME, label: 'laptop', this_machine: true, cpu: 0.97, score: null, skip: 'busy', skip_text: 'over 95% CPU' }),
          row({ machine_uid: MINI, label: 'Mini' }),
        ],
      }));
    const h = load({ list: busy });
    const card = await openDialog(h);
    let opts = options(card);
    check('Automatic is greyed out: no machine fits', opts[0].disabled && opts[0].text === 'Automatic — no machine fits');
    check('this machine is picked instead', hostSelect(card).value === 'this');
    check('the note says this machine is busy',
      card.querySelector('.machine-host-note').textContent === 'This machine is over 95% CPU now.');
    const prompt = card.querySelector('.machine-host-prompt');
    prompt.value = 'Hello';
    prompt.oninput();
    await settle();
    opts = options(card);
    check('with a first message Automatic is back, and picked again', !opts[0].disabled && hostSelect(card).value === 'auto');
    check('the note names the Mini', card.querySelector('.machine-host-note').textContent === 'Automatic picks Mini now, through Corveil dispatch.');
  }

  console.log('A first message over 16 KB can\'t go to another machine:');
  {
    const h = load();
    const card = await openDialog(h);
    const prompt = card.querySelector('.machine-host-prompt');
    prompt.value = 'x'.repeat(16 * 1024 + 1);
    prompt.oninput();
    await settle();
    const ask = h.calls.filter((c) => c.method === 'machines-list').pop();
    check('asked with its size', ask.params.prompt_bytes === 16 * 1024 + 1);
    const mini = options(card).find((o) => o.value === MINI);
    check('the Mini says so and can still be chosen', !mini.disabled && mini.text === 'Mini — first message over 16 KB');
    hostSelect(card).value = MINI;
    hostSelect(card).onchange();
    buttonByText(card, 'Create').click();
    await settle();
    check('nothing is created', !h.calls.some((c) => c.method === 'create-manager'));
    check('the note says why', card.querySelector('.machine-host-note').textContent
      === 'Mini takes a first message of up to 16 KB: Corveil’s dispatch limit.');
    check('bytes, as Corveil counts them', h.T.promptBytes('aé€😀') === 1 + 2 + 3 + 4);
  }

  console.log('A machine whose dispatch opt-in Corveil doesn\'t report:');
  {
    const unconfirmed = () => Object.assign({}, LIST, {
      machines: [
        row({ machine_uid: ME, label: 'laptop', this_machine: true, cpu: 0.5, score: 100 }),
        row({ machine_uid: MINI, label: 'Mini', always_on: true, skip: 'dispatch_unconfirmed', skip_text: 'dispatch not confirmed',
          dispatch_confirmed: false }),
      ],
      auto: { machine_uid: ME, label: 'laptop', this_machine: true, automatic: true },
      best_unconfirmed: { machine_uid: MINI, label: 'Mini', this_machine: false, automatic: true, sampled: true,
        skip: 'dispatch_unconfirmed' },
    });
    const h = load({ list: unconfirmed, handler: (m) => (m === 'create-manager'
      ? Promise.resolve({ run_id: 'r3', status: 'queued', dispatched: true,
        host: { machine_uid: MINI, label: 'Mini', this_machine: false, automatic: false },
        warning: 'Corveil doesn\'t say whether Mini takes dispatch: if machines.dispatch is off there, nothing starts '
          + 'and the run expires unclaimed (crow dispatch-status r3 shows whether it was taken)' })
      : Promise.reject(new Error(m))) });
    const card = await openDialog(h);
    const mini = options(card).find((o) => o.value === MINI);
    check('it can be picked by hand, saying so', !mini.disabled && mini.text === 'Mini — dispatch not confirmed');
    check('Automatic keeps it here, and says which machine it passed over and why',
      card.querySelector('.machine-host-note').textContent === 'Automatic keeps it on this machine now: Mini would rank '
        + 'higher, but Corveil doesn’t say whether it takes dispatch. Pick it by hand to send it there.');
    hostSelect(card).value = MINI;
    hostSelect(card).onchange();
    check('the note warns that nothing may start',
      card.querySelector('.machine-host-note').textContent.includes('Corveil doesn’t say whether it takes dispatch: if it’s off there, nothing starts.'));
    card.querySelector('.machine-host-prompt').value = 'Hello';
    buttonByText(card, 'Create').click();
    await settle();
    const toast = h.doc.querySelector('.machine-pick-toast');
    check('the toast carries the warning and the run to check',
      !!toast && toast.textContent.startsWith('Sent to Mini: the Manager is queued there. Corveil doesn\'t say')
      && toast.textContent.includes('crow dispatch-status r3'));
  }

  console.log('A machine picked by hand that can\'t take it on the next ask stays picked, and Create waits:');
  {
    // The gateway answers the first ask (no message yet) and times out on
    // the one the first message's first character makes.
    const why = 'timed out';
    const alone = Object.assign({}, LIST, {
      machines: [row({ machine_uid: ME, label: 'laptop', this_machine: true, cpu: 0.5, score: 100 })],
      auto: { machine_uid: ME, label: 'laptop', this_machine: true, automatic: true },
      errors: [{ base_url: 'https://corveil.example', error: why }],
    });
    let answer = null;  // null: as listFor answers
    const h = load({
      list: (params) => answer || listFor(params),
      handler: (m) => (m === 'create-manager'
        ? Promise.resolve({ run_id: 'r1', status: 'queued', dispatched: true,
          host: { machine_uid: MINI, label: 'Mini', this_machine: false, automatic: false } })
        : Promise.reject(new Error(m))),
    });
    const card = await openDialog(h);
    hostSelect(card).value = MINI;
    hostSelect(card).onchange();
    answer = alone;
    const prompt = card.querySelector('.machine-host-prompt');
    prompt.value = 'Triage the inbox';
    prompt.oninput();
    await settle();
    const note = card.querySelector('.machine-host-note');
    const mini = options(card).find((o) => o.value === MINI);
    check('the gateway times out: the Mini stays picked, greyed out',
      hostSelect(card).value === MINI && !!mini && mini.disabled && mini.text === 'Mini — not listed');
    check('the note says why Create waits, in red',
      note.textContent === 'Couldn’t list your other machines: ' + why + '. Mini isn’t available now (not listed). '
        + 'Pick another host, or press Create to ask again.' && note.classList.contains('machine-host-problem'));
    const asks = h.calls.filter((c) => c.method === 'machines-list').length;
    buttonByText(card, 'Create').click();
    await settle();
    check('Create sends nothing', !h.calls.some((c) => c.method === 'create-manager'));
    check('and asks for the machines again', h.calls.filter((c) => c.method === 'machines-list').length === asks + 1);
    check('the message is kept', prompt.value === 'Triage the inbox');

    // The gateway answers again: the Mini is back, still picked, and Create sends it there.
    answer = null;
    buttonByText(card, 'Create').click();
    await settle();
    check('still the Mini, now available', hostSelect(card).value === MINI
      && !options(card).find((o) => o.value === MINI).disabled);
    buttonByText(card, 'Create').click();
    await settle();
    const creates = h.calls.filter((c) => c.method === 'create-manager');
    check('Create sends it to the Mini, never Automatic', creates.length === 1 && creates[0].params.host === MINI);
  }
  {
    // The Mini goes over 95% CPU between the two asks.
    let answer = null;
    const h = load({
      list: (params) => answer || listFor(params),
      handler: (m) => (m === 'create-manager'
        ? Promise.resolve({ session_id: 's', host: { this_machine: true, automatic: true } })
        : Promise.reject(new Error(m))),
    });
    const card = await openDialog(h);
    hostSelect(card).value = MINI;
    hostSelect(card).onchange();
    answer = withMini({ cpu: 0.97, score: null, skip: 'busy', skip_text: 'over 95% CPU', pickable: false });
    const prompt = card.querySelector('.machine-host-prompt');
    prompt.value = 'Triage the inbox';
    prompt.oninput();
    await settle();
    const note = card.querySelector('.machine-host-note');
    check('the Mini goes busy: it stays picked, greyed out with its reason',
      hostSelect(card).value === MINI && options(card).find((o) => o.value === MINI).text === 'Mini — over 95% CPU');
    check('the note names the Mini and why, not Automatic',
      note.textContent === 'Mini isn’t available now (over 95% CPU). Pick another host, or press Create to ask again.');
    buttonByText(card, 'Create').click();
    await settle();
    check('Create sends nothing', !h.calls.some((c) => c.method === 'create-manager'));
    // Choosing Automatic is yours to do.
    hostSelect(card).value = 'auto';
    hostSelect(card).onchange();
    buttonByText(card, 'Create').click();
    await settle();
    const creates = h.calls.filter((c) => c.method === 'create-manager');
    check('once you pick Automatic, Create sends that', creates.length === 1 && creates[0].params.host === 'auto');
  }
  {
    // Automatic picked by hand, and no machine fits on the next ask: it
    // stays, with crowd's reasons, rather than becoming this machine.
    const noFit = 'No machine can take it: laptop (over 95% CPU), Mini (offline)';
    let answer = null;
    const h = load({ list: (params) => answer || listFor(params) });
    const card = await openDialog(h);
    hostSelect(card).value = MINI;
    hostSelect(card).onchange();
    hostSelect(card).value = 'auto';
    hostSelect(card).onchange();
    answer = Object.assign({}, LIST, { auto: null, auto_error: noFit });
    const prompt = card.querySelector('.machine-host-prompt');
    prompt.value = 'Triage the inbox';
    prompt.oninput();
    await settle();
    check('Automatic picked by hand stays picked when nothing fits', hostSelect(card).value === 'auto');
    check('the note gives crowd\'s reasons',
      card.querySelector('.machine-host-note').textContent === noFit + '. Pick another host, or press Create to ask again.');
    buttonByText(card, 'Create').click();
    await settle();
    check('Create sends nothing', !h.calls.some((c) => c.method === 'create-manager'));
  }

  console.log('The workspace\'s gateway can\'t be asked: the dialog says so:');
  {
    const why = 'workspace Acme\'s Corveil gateway didn\'t answer in 15 s';
    const unasked = () => Object.assign({}, LIST, {
      machines: [row({ machine_uid: ME, label: 'laptop', this_machine: true, cpu: 0.1, score: 180 })],
      auto: { machine_uid: ME, label: 'laptop', this_machine: true, automatic: true },
      errors: [{ base_url: 'https://corveil.example', error: why }],
    });
    const h = load({ list: unasked });
    const card = await openDialog(h);
    check('only this machine is offered', options(card).every((o) => o.value === 'auto' || o.value === 'this'));
    check('the note says the others weren\'t asked, and why',
      card.querySelector('.machine-host-note').textContent
        === 'Couldn’t list your other machines: ' + why + '. Automatic keeps it on this machine now.');
    const warning = 'Other machines weren\'t asked, so Automatic chose among this one alone: ' + why;
    check('the toast carries crowd\'s warning',
      h.T.toastText({ host: { this_machine: true, automatic: true, label: 'laptop' }, warning })
        === 'Automatic kept the Manager on this machine. ' + warning + '.');
  }

  console.log('A machine whose opt-in isn\'t reported and that sends no load sample:');
  {
    // machines.picker off on the Mini, or an older Crow: it sends no load, so it can't be ranked.
    const unsampled = () => Object.assign({}, LIST, {
      machines: [
        row({ machine_uid: ME, label: 'laptop', this_machine: true, cpu: 0.5, score: 100 }),
        row({ machine_uid: MINI, label: 'Mini', cpu: null, free_memory: null, score: null, skip: 'no_sample',
          skip_text: 'no load sample', dispatch_confirmed: false }),
      ],
      auto: { machine_uid: ME, label: 'laptop', this_machine: true, automatic: true },
      best_unconfirmed: { machine_uid: MINI, label: 'Mini', this_machine: false, automatic: true, sampled: false,
        skip: 'no_sample' },
    });
    const h = load({ list: unsampled });
    const card = await openDialog(h);
    const mini = options(card).find((o) => o.value === MINI);
    check('it can be picked by hand, saying it has no sample', !mini.disabled && mini.text === 'Mini — no load sample');
    check('Automatic says it may rank higher, and why it can\'t tell',
      card.querySelector('.machine-host-note').textContent === 'Automatic keeps it on this machine now: Mini might rank '
        + 'higher, but it sends no load sample and Corveil doesn’t say whether it takes dispatch. Pick it by hand to '
        + 'send it there.');
    hostSelect(card).value = MINI;
    hostSelect(card).onchange();
    check('picked by hand, the note still warns that nothing may start',
      card.querySelector('.machine-host-note').textContent.includes('Corveil doesn’t say whether it takes dispatch: if it’s off there, nothing starts.'));
  }

  console.log('This machine\'s note reads as a sentence for every reason:');
  {
    const here = (skip, skipText) => () => Object.assign({}, LIST, {
      machines: [
        row({ machine_uid: ME, label: 'laptop', this_machine: true, score: null, skip, skip_text: skipText }),
        row({ machine_uid: MINI, label: 'Mini' }),
      ],
      auto: { machine_uid: MINI, label: 'Mini', this_machine: false, automatic: true },
    });
    const noteFor = async (skip, skipText) => {
      const h = load({ list: here(skip, skipText) });
      const card = await openDialog(h);
      hostSelect(card).value = 'this';
      hostSelect(card).onchange();
      return card.querySelector('.machine-host-note').textContent;
    };
    check('no sample', (await noteFor('no_sample', 'no load sample'))
      === 'This machine has no load sample yet, so Automatic passes it over.');
    check('a stale sample', (await noteFor('stale_sample', 'load sample out of date'))
      === 'This machine’s load sample is out of date, so Automatic passes it over.');
    check('manual only', (await noteFor('manual_only', 'manual only'))
      === 'This machine is set to Manual only, so Automatic passes it over.');
    check('low memory', (await noteFor('low_memory', 'low memory')) === 'This machine is low on memory now.');
    check('a reason it doesn\'t know yet', (await noteFor('something_new', 'something new')) === 'This machine: something new.');
  }

  console.log('Automatic with no fit is greyed out:');
  {
    const opts = (() => {
      const h = load();
      return h.T.options({ machines: LIST.machines, auto: null, auto_error: 'No machine can take it: Mini (offline)' }, true);
    })();
    check('Automatic says no machine fits', opts[0].disabled && opts[0].reason === 'no machine fits'
      && opts[0].title === 'No machine can take it: Mini (offline)');
    check('this machine stays open', !opts[1].disabled);
  }

  console.log('A remote browser starts a Manager here only:');
  {
    const h = load({ local: false });
    const card = await openDialog(h);
    const opts = options(card);
    check('Automatic is greyed out', opts[0].disabled && opts[0].text === 'Automatic — only from a browser on this machine');
    check('the Mini is greyed out', opts.find((o) => o.value === MINI).disabled);
    check('this machine is the default', hostSelect(card).value === 'this');
  }

  console.log('A job\'s dialog keeps its own params:');
  {
    const h = load();
    const card = await openDialog(h, { title: 'Cascade', params: { name: 'cascade', prompt: 'Go' }, onCreated() {} });
    check('no Host select', hostSelect(card) === null);
  }

  console.log('list-sessions flags turn it on and off:');
  {
    const h = load({ picker: false });
    h.T.onFlags({ 'machines.picker': true });
    check('on', h.T.picker === true);
    h.T.onFlags({ 'machines.picker': false });
    check('off', h.T.picker === false);
    h.T.onFlags(undefined);
    check('no flags: off', h.T.picker === false);
  }

  console.log('Settings → Integrations → Machines:');
  {
    const h = load({ handler: (m, p) => {
      if (m === 'machine-get') return Promise.resolve({ machine_id: ME, label: 'laptop', label_source: 'host_name', flag: { on: false }, destinations: [] });
      if (m === 'machines-weight-set') return Promise.resolve({ machine_uid: p.machine, weight: p.weight });
      return Promise.reject(new Error('not stubbed: ' + m));
    } });
    await h.T.openSettings('integrations');
    await settle(200);
    const groups = Array.from(h.doc.querySelectorAll('.st-group')).map((g) => g.textContent);
    check('a Machines group after This machine', groups.indexOf('Machines') > groups.indexOf('This machine'));
    const rows = Array.from(h.doc.querySelectorAll('.st-machine-weight'));
    check('one row per machine', rows.length === 4);
    const title = (r) => r.querySelector('.st-row-title').textContent;
    check('this machine first', title(rows[0]) === 'laptop');
    const mini = rows.find((r) => title(r) === 'Mini');
    check('a row shows the load and score', !!mini
      && mini.querySelector('.st-row-sub').textContent === '8 cores · CPU 10% · 50% memory free · stays up · score 180');
    const tower = rows.find((r) => title(r) === 'Tower');
    check('a busy row says why', tower.querySelector('.st-row-sub').textContent.endsWith('over 95% CPU'));
    const sel = mini.querySelector('select');
    check('the weight shows', sel.value === 'normal');
    sel.value = 'prefer';
    await sel.onchange();
    const set = h.calls.filter((c) => c.method === 'machines-weight-set');
    check('changing it sends machines-weight-set by id', set.length === 1 && set[0].params.machine === MINI && set[0].params.weight === 'prefer');
    const mine = rows[0].querySelector('select');
    mine.value = 'less';
    await mine.onchange();
    const last = h.calls.filter((c) => c.method === 'machines-weight-set').pop();
    check('this machine goes as this', last.params.machine === 'this' && last.params.weight === 'less');
  }
  {
    const h = load({ picker: false, handler: (m) => (m === 'machine-get'
      ? Promise.resolve({ machine_id: ME, label: 'laptop', flag: { on: false }, destinations: [] })
      : Promise.reject(new Error('not stubbed: ' + m))) });
    await h.T.openSettings('integrations');
    await settle(200);
    const groups = Array.from(h.doc.querySelectorAll('.st-group')).map((g) => g.textContent);
    check('flag off: no Machines group', !groups.includes('Machines'));
    check('flag off: machines-list never asked', !h.calls.some((c) => c.method === 'machines-list'));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
