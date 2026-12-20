const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1821: Settings → Integrations → This machine. Runs the real client +
// Settings scripts under jsdom against a stubbed rpc, and checks:
//   - the group paints the machine id (read-only), the label and, with the
//     machines.identity flag off, the "Heartbeat off" note and no destinations;
//   - with the flag on, one row per destination: its base URL, workspaces,
//     last OK time, and a paused feature_disabled destination says so;
//   - in a local browser, Save sends machine-set-label with the trimmed label
//     and repaints from the answer; "Use host name" sends null; an error shows;
//   - a remote browser gets no label input, the read-only note, and never
//     calls machine-set-label;
//   - a failed machine-get leaves the rest of the tab painted.

const epilogue = `
;globalThis.__t = {
  setRpc(fn) { rpc = fn; },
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

const MACHINE_ID = '11111111-2222-4333-8444-555555555555';

const machine = (over) => Object.assign({
  machine_id: MACHINE_ID, label: 'studio', label_source: 'host_name',
  flag: { key: 'machines.identity', on: false }, interval_seconds: 30, destinations: [],
}, over);

const ON = machine({
  label: 'Mac mini (reviews)', label_source: 'custom',
  flag: { key: 'machines.identity', on: true },
  destinations: [
    { base_url: 'https://corveil.example', workspaces: ['Corveil', 'RadiusMethod'],
      last_ok_at: '2026-12-20T15:42:00Z', last_attempt_at: '2026-12-20T15:42:00Z', last_error: null,
      consecutive_failures: 0, next_attempt_at: '2026-12-20T15:42:30Z', paused: null },
    { base_url: 'https://acme.example', workspaces: ['Acme'],
      last_ok_at: null, last_attempt_at: '2026-12-20T15:42:00Z',
      last_error: 'feature_disabled: machine registration is not enabled for this organization',
      consecutive_failures: 0, next_attempt_at: null, paused: 'feature_disabled' },
    { base_url: 'https://flaky.example', workspaces: ['Flaky'],
      last_ok_at: null, last_attempt_at: '2026-12-20T15:42:00Z', last_error: 'HTTP 503',
      consecutive_failures: 3, next_attempt_at: '2026-12-20T15:46:00Z', paused: null },
  ],
});

// `local` drives GET /auth/context (isLocal). `handler(method, params)` answers
// every rpc beyond get-config / list-agents; `calls` records them all.
function load({ local, handler }) {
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
  T.setRpc((method, params) => {
    calls.push({ method, params });
    if (method === 'get-config') return Promise.resolve({ config: '{}', dev_root: '/dev' });
    if (method === 'list-agents') return Promise.resolve({ agents: [] });
    return handler(method, params);
  });
  return { T, window, calls };
}

const settle = async (n = 60) => { for (let i = 0; i < n; i++) await Promise.resolve(); };

// Open Settings on Integrations and wait for the machine card to fill in.
async function openMachine(opts) {
  const h = load(opts);
  await h.T.openSettings('integrations');
  for (let i = 0; i < 200; i++) {
    const card = h.window.document.querySelector('.st-machine');
    if (card && !/Loading/.test(card.textContent)) return Object.assign(h, { card });
    await Promise.resolve();
  }
  throw new Error('machine card never filled in');
}

function buttonByText(root, text) {
  return Array.from(root.querySelectorAll('button')).find((b) => b.textContent.trim() === text) || null;
}
function fieldInput(card, labelText) {
  const field = Array.from(card.querySelectorAll('.st-field'))
    .find((f) => (f.querySelector('.st-label') || {}).textContent === labelText);
  return field ? field.querySelector('input') : null;
}

(async () => {
  console.log('Flag off: id, label, the off note, no destinations:');
  {
    const h = await openMachine({ local: true, handler: (m) => (m === 'machine-get'
      ? Promise.resolve(machine()) : Promise.reject(new Error('not stubbed: ' + m))) });
    const groups = Array.from(h.window.document.querySelectorAll('.st-group')).map((g) => g.textContent);
    check('a "This machine" group is on the Integrations tab', groups.includes('This machine'));
    check('the Corveil group still renders before it',
      groups.indexOf('Corveil') >= 0 && groups.indexOf('Corveil') < groups.indexOf('This machine'));
    const id = fieldInput(h.card, 'Machine ID');
    check('the machine id shows in a read-only field', !!id && id.value === MACHINE_ID && id.readOnly);
    const label = fieldInput(h.card, 'Label');
    check('the host-name label shows as the placeholder of an empty input',
      !!label && label.value === '' && label.placeholder === 'studio' && !label.readOnly);
    check('"Use host name" is disabled while the label is the host name',
      buttonByText(h.card, 'Use host name').disabled === true);
    const text = h.card.textContent;
    check('the off note names the trial and the command',
      text.includes('Heartbeat off: turn on the machines.identity trial (Settings → Experimental → Trials or crow flag on machines.identity).'));
    check('the command is code', (h.card.querySelector('code') || {}).textContent === 'crow flag on machines.identity');
    check('no destination rows while off', h.card.querySelectorAll('.st-machine-dest').length === 0);
    check('machine-get was read once', h.calls.filter((c) => c.method === 'machine-get').length === 1);
  }

  console.log('Flag on: one row per destination, with its status:');
  {
    const h = await openMachine({ local: false, handler: (m) => (m === 'machine-get'
      ? Promise.resolve(ON) : Promise.reject(new Error('not stubbed: ' + m))) });
    const text = h.card.textContent;
    check('the on line names the interval', text.includes('Heartbeat on: every 30 s'));
    const rows = Array.from(h.card.querySelectorAll('.st-machine-dest'));
    check('three destination rows', rows.length === 3);
    const title = (r) => r.querySelector('.st-row-title').textContent;
    const sub = (r) => r.querySelector('.st-row-sub').textContent;
    const okRow = rows.find((r) => title(r) === 'https://corveil.example');
    const okAt = new Date('2026-12-20T15:42:00Z').toLocaleString();
    check('a healthy row lists its workspaces and last OK time',
      !!okRow && sub(okRow) === 'Corveil, RadiusMethod · last OK ' + okAt);
    check('a healthy row shows the green dot', !!okRow && okRow.querySelector('.st-corveil-dot.on') !== null);
    const paused = rows.find((r) => title(r) === 'https://acme.example');
    check('a paused row says never reached and paused: feature_disabled',
      !!paused && sub(paused) === 'Acme · never reached · paused: feature_disabled');
    check('a paused row has no green dot', !!paused && paused.querySelector('.st-corveil-dot.on') === null);
    const flaky = rows.find((r) => title(r) === 'https://flaky.example');
    check('a failing row shows its last error and the failure count',
      !!flaky && sub(flaky) === 'Flaky · never reached · HTTP 503 (3 in a row)');
  }

  console.log('Local browser: Save and Use host name:');
  {
    let current = machine();
    const h = await openMachine({ local: true, handler: (m, p) => {
      if (m === 'machine-get') return Promise.resolve(current);
      if (m === 'machine-set-label') {
        if (p.label === 'bad') return Promise.reject(new Error('the label can\'t contain control characters or newlines'));
        current = p.label == null
          ? machine()
          : machine({ label: p.label, label_source: 'custom' });
        return Promise.resolve(current);
      }
      return Promise.reject(new Error('not stubbed: ' + m));
    } });
    const label = fieldInput(h.card, 'Label');
    label.value = '  Mac mini (reviews)  ';
    buttonByText(h.card, 'Save').click();
    await settle();
    const sets = h.calls.filter((c) => c.method === 'machine-set-label');
    check('Save sends machine-set-label with the trimmed label',
      sets.length === 1 && sets[0].params.label === 'Mac mini (reviews)');
    const after = fieldInput(h.card, 'Label');
    check('the card repaints with the saved label', !!after && after.value === 'Mac mini (reviews)');
    check('it says Saved', h.card.textContent.includes('Saved.'));
    check('"Use host name" is enabled for a custom label', buttonByText(h.card, 'Use host name').disabled === false);

    buttonByText(h.card, 'Use host name').click();
    await settle();
    const resets = h.calls.filter((c) => c.method === 'machine-set-label');
    check('"Use host name" sends label null', resets.length === 2 && resets[1].params.label === null);
    check('back to an empty input with the host name as placeholder',
      fieldInput(h.card, 'Label').value === '' && fieldInput(h.card, 'Label').placeholder === 'studio');

    // A blank Save also means the host name.
    fieldInput(h.card, 'Label').value = '   ';
    buttonByText(h.card, 'Save').click();
    await settle();
    const blanks = h.calls.filter((c) => c.method === 'machine-set-label');
    check('a blank Save sends null', blanks.length === 3 && blanks[2].params.label === null);

    fieldInput(h.card, 'Label').value = 'bad';
    buttonByText(h.card, 'Save').click();
    await settle();
    check('an error shows as Failed: <message>',
      h.card.textContent.includes('Failed: the label can\'t contain control characters or newlines'));
    check('Save is enabled again after a failure', buttonByText(h.card, 'Save').disabled === false);
    check('no Settings save was triggered', !h.calls.some((c) => c.method === 'set-config'));
  }

  console.log('Remote browser: read-only:');
  {
    const h = await openMachine({ local: false, handler: (m) => (m === 'machine-get'
      ? Promise.resolve(machine({ label: 'Mac mini', label_source: 'custom' }))
      : Promise.reject(new Error('not stubbed: ' + m))) });
    const label = fieldInput(h.card, 'Label');
    check('the label shows read-only', !!label && label.readOnly && label.value === 'Mac mini');
    check('no Save or Use host name buttons',
      !buttonByText(h.card, 'Save') && !buttonByText(h.card, 'Use host name'));
    check('the read-only note explains why',
      h.card.textContent.includes('Renaming this machine is available only from a local browser (on the machine running crowd).'));
    check('machine-set-label is never called', !h.calls.some((c) => c.method === 'machine-set-label'));
  }

  console.log('A failed machine-get leaves the tab painted:');
  {
    const h = await openMachine({ local: true, handler: () => Promise.reject(new Error('Unknown method')) });
    check('the card says it could not read the identity',
      h.card.textContent.includes('Could not read this machine’s identity: Unknown method'));
    check('the Corveil card still rendered',
      !!h.window.document.querySelector('.st-corveil-status'));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => {
  console.error(e);
  process.exit(1);
});
