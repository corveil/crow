const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// #1614: the SDK runtime flag on the web. Runs the real client + Settings
// scripts under jsdom against a stubbed get-config, and checks:
//   - loadUIConfig sets uiConfig.sdkRuntimeEnabled (null until the config loads)
//     and leaves the Chat view flag alone;
//   - a `configReloaded` push (what a `crow agents set` write produces)
//     refreshes it without a reload;
//   - Settings → Experimental (crow#1786; was General → Agent) renders the
//     toggle and the coding-session runtime select in the Agent SDK runtime group, the select is disabled while the toggle is off,
//     and both save through set-config;
//   - an open Settings modal follows a CLI write, unless it has unsaved edits;
//   - #1734: uiConfig.sdkPromptSuggestions (on unless the config says false)
//     re-renders the composer's suggestion, and the "Suggest your next
//     message" checkbox below the selects is checked by default, saves
//     promptSuggestions: false when unchecked, and follows a CLI write.

const epilogue = `
;globalThis.__t = {
  uiConfig,
  loadUIConfig: () => loadUIConfig(),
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

// `state.config` is what get-config returns next; `state.saved` collects every
// set-config payload.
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

  const state = { config: {}, saved: [] };
  T.setRpc((method, params) => {
    if (method === 'get-config') {
      return Promise.resolve({ config: JSON.stringify(state.config), dev_root: '/dev' });
    }
    if (method === 'set-config') {
      state.saved.push(JSON.parse(params.config));
      return Promise.resolve({ config: params.config });
    }
    return Promise.reject(new Error('not stubbed: ' + method));
  });
  return { T, window, doc: window.document, state };
}

const toggle = (doc) => doc.querySelector('.settings-body input.st-sdk-runtime-toggle');
const workSelect = (doc) => doc.querySelector('.settings-body select.st-sdk-runtime-work');
const reviewSelect = (doc) => doc.querySelector('.settings-body select.st-sdk-runtime-review');
const managerSelect = (doc) => doc.querySelector('.settings-body select.st-sdk-runtime-manager');
const suggestionsToggle = (doc) => doc.querySelector('.settings-body input.st-sdk-prompt-suggestions');
const reload = (T) => T.notify({ event: 'configReloaded', key: 'config', title: '', body: '' });

(async () => {
  console.log('loadUIConfig sets uiConfig.sdkRuntimeEnabled:');
  {
    const { T, state } = load();
    check('null before the config loads', T.uiConfig.sdkRuntimeEnabled === null);
    state.config = {};
    await T.loadUIConfig();
    check('a config without sdkRuntime reads as off', T.uiConfig.sdkRuntimeEnabled === false);
    state.config = { sdkRuntime: { enabled: true, byKind: { work: 'sdk' } } };
    await T.loadUIConfig();
    check('enabled: true reads as on', T.uiConfig.sdkRuntimeEnabled === true);
    check('the Chat view flag is not touched by it', T.uiConfig.chatViewEnabled === false);
    state.config = { chatView: { enabled: true } };
    await T.loadUIConfig();
    check('and the Chat view flag does not turn it on', T.uiConfig.sdkRuntimeEnabled === false
      && T.uiConfig.chatViewEnabled === true);
    state.config = { sdkRuntime: { enabled: 'yes' } };
    await T.loadUIConfig();
    check('a non-boolean enabled reads as off', T.uiConfig.sdkRuntimeEnabled === false);
  }

  console.log('\nA configReloaded push refreshes it:');
  {
    const { T, state } = load();
    state.config = {};
    await T.loadUIConfig();
    state.config = { sdkRuntime: { enabled: true } };
    await T.notify({ event: 'configReloaded', key: 'config', title: '', body: '' });
    check('on after the push', T.uiConfig.sdkRuntimeEnabled === true);
    state.config = { sdkRuntime: { enabled: false } };
    await T.notify({ event: 'configReloaded', key: 'config', title: '', body: '' });
    check('off again after the next push', T.uiConfig.sdkRuntimeEnabled === false);
  }

  console.log('\nSettings → Experimental renders the toggle and the select:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: false, byKind: {} } };
    await T.openSettings('experimental');
    const t = toggle(doc);
    const s = workSelect(doc);
    check('the toggle renders', !!t);
    check('labelled for the Agent SDK',
      !!t && t.closest('.st-field').querySelector('.st-switch-label').textContent === 'Run sessions on the Agent SDK');
    check('its help names the CLI flag',
      !!t && t.closest('.st-field').textContent.includes('crow agents set --sdk-runtime'));
    check('the select renders', !!s);
    check('labelled for coding sessions',
      !!s && s.closest('.st-field').textContent.includes('New coding sessions run in'));
    check('offers Terminal and Agent SDK',
      !!s && Array.from(s.options).map((o) => o.value + ':' + o.textContent).join('|')
        === 'terminal:Terminal|sdk:Agent SDK');
    check('toggle is off', !!t && t.checked === false);
    check('select shows Terminal when nothing is stored', !!s && s.value === 'terminal');
    check('select is disabled while the toggle is off', !!s && s.disabled === true);

    // Both sit in the Agent SDK runtime group, not the Chat view group.
    const groups = Array.from(doc.querySelectorAll('.settings-body > .st-group, .settings-body > .st-field'));
    const before = (node) => {
      let last = null;
      for (const g of groups) {
        if (g === node) return last;
        if (g.classList.contains('st-group')) last = g.textContent;
      }
      return null;
    };
    check('in the Agent SDK runtime group', !!t && before(t.closest('.st-field')) === 'Agent SDK runtime'
      && before(s.closest('.st-field')) === 'Agent SDK runtime');

    // crow#1635: reviews get their own select, right after the coding one.
    const r = reviewSelect(doc);
    check('the reviews select renders', !!r);
    check('labelled for reviews', !!r && r.closest('.st-field').textContent.includes('New reviews run in'));
    check('its help names the CLI flag',
      !!r && r.closest('.st-field').textContent.includes('crow agents set --review-runtime'));
    check('right after the coding select',
      !!r && s.closest('.st-field').nextElementSibling === r.closest('.st-field'));
    check('reviews: Terminal when nothing is stored, disabled while off',
      !!r && r.value === 'terminal' && r.disabled === true);

    t.checked = true;
    t.onchange();
    check('turning the toggle on enables the select', s.disabled === false);
    check('and the reviews select', r.disabled === false);
    s.value = 'sdk';
    s.onchange();
    r.value = 'sdk';
    r.onchange();
    doc.querySelector('.settings-foot .action-primary').click();
    await new Promise((r) => setImmediate(r));
    const saved = state.saved[state.saved.length - 1];
    check('Save sends sdkRuntime through set-config',
      !!saved && saved.sdkRuntime && saved.sdkRuntime.enabled === true
        && saved.sdkRuntime.byKind && saved.sdkRuntime.byKind.work === 'sdk');
    check('with the review runtime', !!saved && saved.sdkRuntime.byKind.review === 'sdk');
  }

  console.log('\nNew Managers run in (crow#1634):');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: false, byKind: { work: 'sdk' } } };
    await T.openSettings('experimental');
    const m = managerSelect(doc);
    check('the Manager select renders', !!m);
    check('labelled for Managers, naming the CLI flag',
      !!m && m.closest('.st-field').textContent.includes('New Managers run in')
        && m.closest('.st-field').textContent.includes('crow agents set --manager-runtime'));
    check('shows Terminal when nothing is stored', !!m && m.value === 'terminal');
    check('disabled while the toggle is off', !!m && m.disabled === true);
    const t = toggle(doc);
    t.checked = true;
    t.onchange();
    check('the toggle enables it', m.disabled === false);
    m.value = 'sdk';
    m.onchange();
    doc.querySelector('.settings-foot .action-primary').click();
    await new Promise((r) => setImmediate(r));
    const saved = state.saved[state.saved.length - 1];
    check('Save writes byKind.manager beside byKind.work',
      !!saved && saved.sdkRuntime.byKind.manager === 'sdk' && saved.sdkRuntime.byKind.work === 'sdk');
  }
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: false, byKind: {} } };
    await T.openSettings('experimental');
    // `crow agents set --sdk-runtime true --manager-runtime sdk`, then the push.
    state.config = { sdkRuntime: { enabled: true, byKind: { manager: 'sdk' } } };
    await T.notify({ event: 'configReloaded', key: 'config', title: '', body: '' });
    check('a CLI write shows on the open modal',
      managerSelect(doc).value === 'sdk' && managerSelect(doc).disabled === false
        && workSelect(doc).value === 'terminal');
  }

  console.log('\nAn open Settings modal follows a CLI write:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: false, byKind: {} } };
    await T.openSettings('experimental');
    // `crow agents set --sdk-runtime true --work-runtime sdk --review-runtime sdk`,
    // then the poll's push.
    state.config = { sdkRuntime: { enabled: true, byKind: { work: 'sdk', review: 'sdk' } } };
    await T.notify({ event: 'configReloaded', key: 'config', title: '', body: '' });
    check('the toggle turns on without a reopen', toggle(doc).checked === true);
    check('the select shows Agent SDK and is enabled',
      workSelect(doc).value === 'sdk' && workSelect(doc).disabled === false);
    check('so does the reviews select',
      reviewSelect(doc).value === 'sdk' && reviewSelect(doc).disabled === false);
    // `crow agents set --sdk-runtime false`.
    state.config = { sdkRuntime: { enabled: false, byKind: { work: 'sdk' } } };
    await T.notify({ event: 'configReloaded', key: 'config', title: '', body: '' });
    check('and off again', toggle(doc).checked === false && workSelect(doc).disabled === true
      && reviewSelect(doc).disabled === true);
    check('a review runtime the CLI dropped reads Terminal', reviewSelect(doc).value === 'terminal');
    check('Save stays disabled: a CLI write is not an unsaved edit',
      doc.querySelector('.settings-foot .action-primary').disabled === true);

    // The synced values are the ones a later Save writes.
    toggle(doc).checked = true;
    toggle(doc).onchange();
    doc.querySelector('.settings-foot .action-primary').click();
    await new Promise((r) => setImmediate(r));
    const saved = state.saved[state.saved.length - 1];
    check('a later Save carries the synced byKind',
      !!saved && saved.sdkRuntime.enabled === true && saved.sdkRuntime.byKind.work === 'sdk');
  }

  console.log('\nUnsaved edits win over a CLI write:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: false, byKind: {} } };
    await T.openSettings('experimental');
    toggle(doc).checked = true;
    toggle(doc).onchange();
    state.config = { sdkRuntime: { enabled: false, byKind: {} } };
    await T.notify({ event: 'configReloaded', key: 'config', title: '', body: '' });
    check('the user\'s unsaved toggle is kept', toggle(doc).checked === true);
  }

  console.log('\nA hand-edited block renders as off/terminal:');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: 'yes', byKind: ['work'] } };
    await T.openSettings('experimental');
    check('toggle off', toggle(doc).checked === false);
    check('select on Terminal and disabled',
      workSelect(doc).value === 'terminal' && workSelect(doc).disabled === true);
  }

  console.log('\nuiConfig.sdkPromptSuggestions (#1734):');
  {
    const { T, window, state } = load();
    let synced = 0;
    // The composer's re-render (agent-suggestion.js); a spy here.
    window.agentSuggestionSync = () => { synced++; };
    check('null before the config loads', T.uiConfig.sdkPromptSuggestions === null);
    state.config = {};
    await T.loadUIConfig();
    check('a config without sdkRuntime reads as on', T.uiConfig.sdkPromptSuggestions === true);
    check('the composer re-renders on load', synced === 1);
    state.config = { sdkRuntime: { enabled: true, promptSuggestions: false } };
    await reload(T);
    check('promptSuggestions: false reads as off after a push', T.uiConfig.sdkPromptSuggestions === false);
    check('and the composer re-renders again', synced === 2);
    state.config = { sdkRuntime: { promptSuggestions: 'no' } };
    await T.loadUIConfig();
    check('a non-boolean reads as on, its default', T.uiConfig.sdkPromptSuggestions === true);
    check('the SDK runtime flag is not touched by it', T.uiConfig.sdkRuntimeEnabled === false);
  }

  console.log('\nSettings → Experimental: Suggest your next message (#1734):');
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: true, byKind: { work: 'sdk' }, continueAfterRestart: false } };
    await T.openSettings('experimental');
    const p = suggestionsToggle(doc);
    check('the checkbox renders', !!p);
    check('labelled, with its cost and the CLI flag in the help',
      !!p && p.closest('.st-field').textContent.includes('Suggest your next message')
        && p.closest('.st-field').textContent.includes('small extra model call')
        && p.closest('.st-field').textContent.includes('crow agents set --sdk-prompt-suggestions'));
    check('below the runtime selects',
      !!p && managerSelect(doc).closest('.st-field').nextElementSibling === p.closest('.st-field'));
    check('checked by default (nothing stored)', !!p && p.checked === true);
    check('enabled while the SDK runtime is on', !!p && p.disabled === false);
    const t = toggle(doc);
    t.checked = false;
    t.onchange();
    check('disabled while the SDK runtime is off', p.disabled === true);
    t.checked = true;
    t.onchange();
    p.checked = false;
    p.onchange();
    doc.querySelector('.settings-foot .action-primary').click();
    await new Promise((r) => setImmediate(r));
    const saved = state.saved[state.saved.length - 1];
    check('unchecking saves promptSuggestions: false',
      !!saved && saved.sdkRuntime && saved.sdkRuntime.promptSuggestions === false);
    check('and keeps the rest of the block',
      !!saved && saved.sdkRuntime.enabled === true && saved.sdkRuntime.byKind.work === 'sdk'
        && saved.sdkRuntime.continueAfterRestart === false);
  }
  {
    const { T, doc, state } = load();
    state.config = { sdkRuntime: { enabled: false, promptSuggestions: false } };
    await T.openSettings('experimental');
    check('a stored false shows unchecked, and disabled while the runtime is off',
      suggestionsToggle(doc).checked === false && suggestionsToggle(doc).disabled === true);
    // `crow agents set --sdk-runtime true --sdk-prompt-suggestions true`, then the push.
    state.config = { sdkRuntime: { enabled: true, promptSuggestions: true } };
    await reload(T);
    check('a CLI write checks and enables it on the open modal',
      suggestionsToggle(doc).checked === true && suggestionsToggle(doc).disabled === false);
    // `crow agents set --sdk-prompt-suggestions false`.
    state.config = { sdkRuntime: { enabled: true, promptSuggestions: false, continueAfterRestart: false } };
    await reload(T);
    check('and unchecks it again', suggestionsToggle(doc).checked === false);
    check('Save stays disabled: a CLI write is not an unsaved edit',
      doc.querySelector('.settings-foot .action-primary').disabled === true);
    // A later Save (of another edit) writes the synced values back.
    workSelect(doc).value = 'sdk';
    workSelect(doc).onchange();
    doc.querySelector('.settings-foot .action-primary').click();
    await new Promise((r) => setImmediate(r));
    const saved = state.saved[state.saved.length - 1];
    check('a later Save keeps the stored promptSuggestions and continueAfterRestart',
      !!saved && saved.sdkRuntime.promptSuggestions === false
        && saved.sdkRuntime.continueAfterRestart === false && saved.sdkRuntime.byKind.work === 'sdk');
    // A block that no longer names it reads as on.
    state.config = { sdkRuntime: { enabled: true } };
    await reload(T);
    check('a block without it shows checked', suggestionsToggle(doc).checked === true);
  }

  console.log('\nSettings → Experimental: OpenCode without asking (crow#2039):');
  {
    const CHOICES = [
      ['openCodeJobsWithoutAsking', 'input.st-opencode-jobs-unasked', '--opencode-jobs-without-asking'],
      ['openCodeManagersWithoutAsking', 'input.st-opencode-managers-unasked', '--opencode-managers-without-asking'],
    ];
    const box = (doc, sel) => doc.querySelector('.settings-body ' + sel);
    const { T, doc, state } = load();
    // The auto permission settings don't make the choice.
    state.config = { jobsAutoPermissionMode: true, managerAutoPermissionMode: true, sdkRuntime: { enabled: true } };
    await T.openSettings('experimental');
    for (const [key, sel, flag] of CHOICES) {
      const input = box(doc, sel);
      const text = input ? input.closest('.st-field').textContent : '';
      check(key + ' is off by default, whatever the auto permission settings say', !!input && input.checked === false && !input.disabled);
      check('its help says OpenCode has no sandbox, and names the CLI flag', text.includes('OpenCode has no sandbox') && text.includes(flag));
    }
    box(doc, CHOICES[1][1]).checked = true;
    box(doc, CHOICES[1][1]).onchange();
    doc.querySelector('.settings-foot .action-primary').click();
    await new Promise((r) => setImmediate(r));
    const saved = state.saved[state.saved.length - 1];
    check('turning on Managers saves only that one', !!saved && saved.sdkRuntime.openCodeManagersWithoutAsking === true
      && saved.sdkRuntime.openCodeJobsWithoutAsking === false);
    // A hand-edited value that isn't true reads as off.
    state.config = { sdkRuntime: { enabled: true, openCodeJobsWithoutAsking: 'yes', openCodeManagersWithoutAsking: 1 } };
    await reload(T);
    check('a damaged value shows as off', CHOICES.every(([, sel]) => box(doc, sel).checked === false));
    // `crow agents set --opencode-jobs-without-asking true`, then the push.
    state.config = { sdkRuntime: { enabled: true, openCodeJobsWithoutAsking: true } };
    await reload(T);
    check('a CLI write shows on the open modal', box(doc, CHOICES[0][1]).checked === true && box(doc, CHOICES[1][1]).checked === false);
    state.config = { sdkRuntime: { enabled: false, openCodeJobsWithoutAsking: true } };
    await reload(T);
    check('and both are disabled while the runtime is off', CHOICES.every(([, sel]) => box(doc, sel).disabled === true));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
