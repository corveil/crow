const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1633: where a scheduled job's runs run their agent, in the web UI.
// Runs the real client + Settings scripts under jsdom against stubbed RPCs,
// and checks:
//   - Settings → Jobs shows a Runtime select (Default / Terminal / Agent SDK)
//     on a repo job only while the SDK runtime flag is on, never on a Manager
//     job, and Save writes it as `agentRuntime` (Default removes the key);
//   - a shared job's Runtime goes out through job-edit as `agent_runtime`;
//   - the job row says "Agent SDK" for a job on the SDK;
//   - Settings → Experimental (was General, crow#1786) has a "Scheduled jobs run in" select bound to
//     sdkRuntime.byKind.job, disabled while the flag is off, synced from a
//     CLI write;
//   - the Inbox's Open job (crow#1980) opens that job's form, and an SDK run's
//     history line says whether it is still running.

const epilogue = `
;globalThis.__t = {
  notify: (params) => onServerNotify(params),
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

const JOB_ID = '11111111-2222-3333-4444-555555555555';
const SHARED_ID = '66666666-7777-8888-9999-000000000000';
const MANAGER_ID = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';

function repoJob(extra) {
  return Object.assign({
    id: JOB_ID, name: 'Nightly triage', target: 'repo', workspace: 'Acme', repo: 'acme/api',
    prompts: ['Triage the open issues'], schedule: { type: 'interval', seconds: 86400 }, enabled: true,
  }, extra || {});
}

// `state.config` is what get-config returns; `state.saved` collects every
// set-config payload; `state.edits` every job-edit; `state.shared` the
// shared jobs job-list returns.
function load() {
  const dom = new JSDOM(MARKUP, {
    runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/',
  });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {},
      set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 0;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.fetch = () => Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) });
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

  const ctx = dom.getInternalVMContext();
  try {
    vm.runInContext(loadClientSource() + epilogue + loadSettingsSource(), ctx, { filename: 'client.js' });
  } catch (e) {
    console.log('[load warn]', e.message);
  }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }

  const state = { config: {}, saved: [], edits: [], shared: [], repo: { configured: false } };
  T.setRpc((method, params) => {
    switch (method) {
      case 'get-config':
        return Promise.resolve({ config: JSON.stringify(state.config), dev_root: '/dev' });
      case 'set-config':
        state.saved.push(JSON.parse(params.config));
        return Promise.resolve({ config: params.config });
      case 'job-list':
        return Promise.resolve({ jobs: state.shared });
      case 'job-shared-repo-get':
        return Promise.resolve(state.repo);
      case 'job-edit':
        state.edits.push(params);
        return Promise.resolve({ job: params });
      default:
        return Promise.reject(new Error('not stubbed: ' + method));
    }
  });
  return { T, window, doc: window.document, state };
}

const settle = () => new Promise((r) => setImmediate(r));
const overlay = (doc) => doc.querySelector('.settings-subform-overlay');
const runtimeSelect = (doc) => doc.querySelector('.settings-subform-overlay select.st-job-runtime');
const rowFor = (doc, name) => Array.from(doc.querySelectorAll('.settings-body .st-row'))
  .find((r) => r.querySelector('.st-row-title').textContent === name);

async function openJob(T, doc, name) {
  await T.openSettings('jobs');
  await settle();
  const row = rowFor(doc, name);
  if (!row) return false;
  row.querySelector('button[title="Edit"]').click();
  return !!overlay(doc);
}

async function doneAndSave(doc) {
  overlay(doc).querySelector('.settings-foot .action-primary').click();
  await settle();
  doc.querySelector('.settings-modal .settings-foot .action-primary').click();
  await settle();
}

function choose(select, value) {
  select.value = value;
  select.onchange();
}

(async () => {
  console.log('Settings → Jobs hides the Runtime select while the SDK runtime flag is off:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: false, byKind: { job: 'sdk' } }, jobs: [repoJob({ agentRuntime: 'sdk' })] };
    check('the job editor opens', await openJob(T, doc, 'Nightly triage'));
    check('no Runtime select', !runtimeSelect(doc));
  }

  console.log('\nWith the flag on, a repo job gets Default / Terminal / Agent SDK:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: true, byKind: { job: 'sdk' } }, jobs: [repoJob()] };
    await openJob(T, doc, 'Nightly triage');
    const sel = runtimeSelect(doc);
    check('the select renders', !!sel);
    check('labelled Runtime', !!sel && sel.closest('.st-field').querySelector('.st-label').textContent === 'Runtime');
    check('Default names what byKind.job resolves to',
      !!sel && Array.from(sel.options).map((o) => o.value + ':' + o.textContent).join('|')
        === ':Default (Agent SDK)|terminal:Terminal|sdk:Agent SDK');
    check('a job with no choice shows Default', !!sel && sel.value === '');
    check('its help names the CLI flag and the agents it takes',
      !!sel && /crow job edit --runtime/.test(sel.closest('.st-field').textContent)
        && /Claude Code, and Codex and OpenCode where the host check says they start/.test(sel.closest('.st-field').textContent));

    choose(sel, 'sdk');
    await doneAndSave(doc);
    let saved = state.saved[state.saved.length - 1];
    check('Save writes agentRuntime: sdk', !!saved && saved.jobs[0].agentRuntime === 'sdk');
    check('the row says Agent SDK', /Agent SDK/.test(rowFor(doc, 'Nightly triage').querySelector('.st-row-sub').textContent));

    rowFor(doc, 'Nightly triage').querySelector('button[title="Edit"]').click();
    check('reopened, it shows Agent SDK', runtimeSelect(doc).value === 'sdk');
    choose(runtimeSelect(doc), '');
    await doneAndSave(doc);
    saved = state.saved[state.saved.length - 1];
    check('Default removes the key', !!saved && !('agentRuntime' in saved.jobs[0]));
    check('and the row no longer says Agent SDK',
      !/Agent SDK/.test(rowFor(doc, 'Nightly triage').querySelector('.st-row-sub').textContent));
  }

  console.log('\nDefault reads Terminal when byKind.job is not sdk:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: true, byKind: {} }, jobs: [repoJob({ agentRuntime: 'terminal' })] };
    await openJob(T, doc, 'Nightly triage');
    const sel = runtimeSelect(doc);
    check('Default (Terminal)', !!sel && sel.options[0].textContent === 'Default (Terminal)');
    check('the stored choice is selected', !!sel && sel.value === 'terminal');
  }

  console.log('\nA Manager job never gets one, and loses a stale one on Done:');
  {
    const { T, doc, state } = load();
    state.config = {
      sdkRuntime: { enabled: true, byKind: { job: 'sdk' } },
      jobs: [repoJob({ name: 'Manager check', target: 'manager', managerSessionId: MANAGER_ID, repo: '', workspace: '', agentRuntime: 'sdk' })],
    };
    await openJob(T, doc, 'Manager check');
    check('no Runtime select on a Manager job', !runtimeSelect(doc));
    check('nor Agent SDK in its row',
      !/Agent SDK/.test(rowFor(doc, 'Manager check').querySelector('.st-row-sub').textContent));
    await doneAndSave(doc);
    const saved = state.saved[state.saved.length - 1];
    check('Done drops agentRuntime from a Manager job', !!saved && !('agentRuntime' in saved.jobs[0]));
  }

  console.log('\nSwitching a repo job to a Manager hides the select:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: true, byKind: {} }, jobs: [repoJob()] };
    await openJob(T, doc, 'Nightly triage');
    check('shown for the repo job', !!runtimeSelect(doc));
    const target = Array.from(overlay(doc).querySelectorAll('select'))
      .find((s) => Array.from(s.options).some((o) => o.value === 'newManager'));
    choose(target, 'newManager');
    check('gone for a new-Manager job', !runtimeSelect(doc));
  }

  console.log('\nA shared job saves its Runtime through job-edit:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: true, byKind: {} }, jobs: [], sharedJobs: { workspace: 'Acme', repo: 'acme/jobs' } };
    state.repo = { configured: true, workspace: 'Acme', repo: 'acme/jobs' };
    state.shared = [repoJob({ id: SHARED_ID, name: 'Shared triage', shared: true, agent_runtime: null })];
    await T.openSettings('jobs');
    await settle();
    await settle();
    const row = rowFor(doc, 'Shared triage');
    check('the shared job is listed', !!row);
    row.querySelector('button[title="Edit"]').click();
    let sel = runtimeSelect(doc);
    check('the select renders on a shared job', !!sel);
    check('null shows Default', !!sel && sel.value === '');
    overlay(doc).querySelector('.settings-foot .action-primary').click();
    await settle();
    check('an untouched Default restates default', state.edits.length === 1 && state.edits[0].agent_runtime === 'default');

    state.shared = [repoJob({ id: SHARED_ID, name: 'Shared triage', shared: true, agent_runtime: null })];
    rowFor(doc, 'Shared triage').querySelector('button[title="Edit"]').click();
    sel = runtimeSelect(doc);
    choose(sel, 'sdk');
    overlay(doc).querySelector('.settings-foot .action-primary').click();
    await settle();
    check('Agent SDK goes out as agent_runtime: sdk', state.edits.length === 2 && state.edits[1].agent_runtime === 'sdk');
  }

  console.log('\nThe shared row says Agent SDK:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: true, byKind: {} }, jobs: [], sharedJobs: { workspace: 'Acme', repo: 'acme/jobs' } };
    state.repo = { configured: true, workspace: 'Acme', repo: 'acme/jobs' };
    state.shared = [repoJob({ id: SHARED_ID, name: 'Shared triage', shared: true, agent_runtime: 'sdk' })];
    await T.openSettings('jobs');
    await settle();
    await settle();
    const row = rowFor(doc, 'Shared triage');
    check('summary names Agent SDK', !!row && /Agent SDK/.test(row.querySelector('.st-row-sub').textContent));
  }

  console.log('\nSettings → Experimental: "Scheduled jobs run in":');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: false, byKind: {} } };
    await T.openSettings('experimental');
    const sel = doc.querySelector('.settings-body select.st-sdk-runtime-job');
    check('renders', !!sel);
    check('labelled for scheduled jobs', !!sel && sel.closest('.st-field').textContent.includes('Scheduled jobs run in'));
    check('help names the CLI flag', !!sel && sel.closest('.st-field').textContent.includes('crow agents set --job-runtime'));
    check('shows Terminal when nothing is stored', !!sel && sel.value === 'terminal');
    check('disabled while the flag is off', !!sel && sel.disabled === true);
    const work = doc.querySelector('.settings-body select.st-sdk-runtime-work');
    check('the coding-session help no longer says jobs run in a terminal',
      !!work && !/scheduled jobs/.test(work.closest('.st-field').textContent));

    const toggle = doc.querySelector('.settings-body input.st-sdk-runtime-toggle');
    toggle.checked = true;
    toggle.onchange();
    check('the toggle enables it', sel.disabled === false);
    choose(sel, 'sdk');
    doc.querySelector('.settings-foot .action-primary').click();
    await settle();
    const saved = state.saved[state.saved.length - 1];
    check('Save writes byKind.job', !!saved && saved.sdkRuntime.byKind.job === 'sdk' && saved.sdkRuntime.enabled === true);
  }

  console.log('\nOpen job, from the Inbox (crow#1980):');
  {
    const { T, window, doc, state } = load();
    const run = (extra) => Object.assign({ at: 780000000, outcome: 'sent', manual: false }, extra);
    state.config = { jobs: [repoJob({ target: 'manager', managerSessionId: MANAGER_ID, runs: [
      run({ running: true }), run({ finishedAt: 780000600 }),
      run({ outcome: 'failed', finishedAt: 780000300, detail: 'Prompt 1 of 1\'s turn failed: overloaded' }),
    ] })] };
    await window.openJobSettings(JOB_ID.toUpperCase());
    await settle();
    check('opens the job\'s form', !!overlay(doc)
      && Array.from(overlay(doc).querySelectorAll('input')).some((i) => i.value === 'Nightly triage'));
    const lines = overlay(doc) ? Array.from(overlay(doc).querySelectorAll('.st-help')).map((n) => n.textContent) : [];
    check('a run under way says so', lines.some((l) => /sent, still running$/.test(l)));
    check('…one that ended says finished', lines.some((l) => /sent, finished$/.test(l)));
    check('…and one that failed says why', lines.some((l) => /failed — Prompt 1 of 1's turn failed: overloaded$/.test(l)));
    await window.openJobSettings(SHARED_ID);
    await settle();
    check('a job config.json doesn\'t have opens the Jobs tab', !overlay(doc) && !!rowFor(doc, 'Nightly triage'));
  }

  console.log('\nAn open Settings modal follows `crow agents set --job-runtime`:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: true, byKind: {} } };
    await T.openSettings('experimental');
    state.config = { sdkRuntime: { enabled: true, byKind: { job: 'sdk' } } };
    await T.notify({ event: 'configReloaded', key: 'config', title: '', body: '' });
    const sel = doc.querySelector('.settings-body select.st-sdk-runtime-job');
    check('shows Agent SDK without a reopen', sel.value === 'sdk' && sel.disabled === false);
    state.config = { sdkRuntime: { enabled: false, byKind: { job: 'sdk' } } };
    await T.notify({ event: 'configReloaded', key: 'config', title: '', body: '' });
    check('disabled once the flag goes off', sel.disabled === true);
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
