const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1786: Settings as a left rail with icons and search, and an
// Experimental section that holds every experimental flag. Runs the real
// client + Settings scripts under jsdom against a stubbed rpc, and checks:
//   - the rail: one row per section with an icon and its label, grouped by
//     dividers, the open section marked, and no top tab strip;
//   - a rail click switches section and keeps the URL in step (replace, so
//     Back is unchanged);
//   - #/settings/experimental opens the new section;
//   - search filters the rail, hides dividers between emptied groups, says
//     when nothing matches, marks the matching fields on screen, and Enter
//     opens the first match; Esc clears the box before it closes Settings;
//   - the Chat view toggle round-trips chatView.enabled through set-config
//     from Experimental, and General no longer has it or the SDK controls;
//   - Debug mode is still in About, and the SDK host check is not;
//   - drift gate: every group heading a section renders is in SEARCH_TERMS.

const epilogue = `
;globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  openSettings: (tab) => window.openSettings(tab),
  currentRoute: () => currentRoute(),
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
  const scrolled = [];
  window.HTMLElement.prototype.scrollIntoView = function () { scrolled.push(this); };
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
  return { T, window, doc: window.document, state, scrolled };
}

const settle = () => new Promise((r) => setImmediate(r));
const items = (doc) => Array.from(doc.querySelectorAll('.settings-rail .settings-rail-item'));
const visible = (doc) => items(doc).filter((i) => !i.hidden).map((i) => i.dataset.tab);
const active = (doc) => {
  const a = doc.querySelector('.settings-rail-item.active');
  return a && a.dataset.tab;
};
const groups = (doc) => Array.from(doc.querySelectorAll('.settings-body .st-group')).map((g) => g.textContent);
const search = (doc) => doc.querySelector('.settings-search');
function type(doc, text) {
  const box = search(doc);
  box.value = text;
  box.oninput();
}
function key(doc, k) {
  const ev = new doc.defaultView.KeyboardEvent('keydown', { key: k, bubbles: true, cancelable: true });
  search(doc).dispatchEvent(ev);
  return ev;
}

const ORDER = ['general', 'automation', 'workspaces', 'jobs', 'notifications', 'webaccess',
  'integrations', 'experimental', 'about'];

(async () => {
  console.log('The rail:');
  {
    const { T, doc } = load();
    await T.openSettings('general');
    check('no top tab strip', !doc.querySelector('.settings-tabs') && !doc.querySelector('.settings-tab'));
    const rail = doc.querySelector('.settings-modal .settings-rail');
    check('a rail renders', !!rail);
    check('one row per section, in order', JSON.stringify(items(doc).map((i) => i.dataset.tab)) === JSON.stringify(ORDER));
    check('every row has an icon', items(doc).every((i) => !!i.querySelector('svg path, svg circle')));
    check('every row has its label',
      items(doc).map((i) => i.querySelector('.settings-rail-label').textContent).join('|')
        === 'General|Automation|Workspaces|Jobs|Notifications|Web access|Integrations|Experimental|About');
    check('labels double as tooltips', items(doc).every((i) => i.title === i.textContent));
    // Dividers split General…Jobs | Notifications…Integrations | Experimental, About.
    const seq = Array.from(rail.children).map((n) => n.classList.contains('settings-rail-divider') ? '|'
      : n.classList.contains('settings-rail-item') ? n.dataset.tab : '');
    check('dividers between the three groups',
      seq.filter(Boolean).join(' ') === 'general automation workspaces jobs | notifications webaccess integrations | experimental about');
    check('the open section is marked', active(doc) === 'general'
      && doc.querySelector('.settings-rail-item[aria-current="page"]').dataset.tab === 'general');
    check('a search box tops the rail', !!search(doc) && search(doc).placeholder === 'Search settings');
    check('nothing filtered yet', visible(doc).length === ORDER.length
      && doc.querySelector('.settings-rail-empty').hidden === true);
  }

  console.log('\nA rail click switches section and keeps the URL in step:');
  {
    const { T, window, doc } = load();
    await T.openSettings('general');
    const before = window.history.length;
    items(doc).find((i) => i.dataset.tab === 'experimental').click();
    check('Experimental is open', active(doc) === 'experimental' && groups(doc).includes('Agent SDK runtime'));
    check('the URL names it', window.location.hash === '#/settings/experimental');
    check('without a history entry', window.history.length === before);
  }

  console.log('\n#/settings/experimental opens the new section:');
  {
    const { T, doc } = load();
    await T.openSettings('experimental');
    check('it opens', active(doc) === 'experimental');
    check('route parses', JSON.stringify(T.currentRoute()) === JSON.stringify({ view: 'settings', tab: 'experimental' }));
    check('intro says off by default', /off by default/.test(doc.querySelector('.settings-body .st-section-intro').textContent));
    check('groups: Chat view, Agent SDK runtime, host check, CI queue (crow#1787), Deterministic dispatch (crow#1854), Trials (crow#1810)',
      groups(doc).join('|') === 'Chat view|Agent SDK runtime|Agent SDK host check|CI queue|Deterministic dispatch|Trials');
    check('labels drop the (experimental) suffix', !/\(experimental\)/.test(doc.querySelector('.settings-body').textContent));
    const recheck = Array.from(doc.querySelectorAll('.settings-body button')).find((b) => b.textContent === 'Recheck');
    const help = recheck ? recheck.closest('.st-field').textContent : '';
    check('the host check help points here, not at General',
      !/General/.test(help) && /"Run sessions on the Agent SDK" above/.test(help));
  }

  console.log('\nSearch filters the rail:');
  {
    const { T, doc, scrolled } = load();
    await T.openSettings('general');
    type(doc, 'chat view');
    check('"chat view" leaves Experimental', visible(doc).join() === 'experimental');
    check('no dividers left around a single row',
      Array.from(doc.querySelectorAll('.settings-rail-divider')).every((d) => d.hidden));
    type(doc, 'DEBUG');
    check('case-insensitive: "DEBUG" finds About', visible(doc).join() === 'about');
    type(doc, 'excluded repos');
    check('a field label finds Automation', visible(doc).join() === 'automation');
    type(doc, 'agent sdk');
    check('"agent sdk" keeps Experimental', visible(doc).includes('experimental'));
    // The host check left About (review): only sections that still show the
    // Agent SDK controls match. Jobs offers an "Agent SDK" runtime per job.
    check('"agent sdk" no longer lists About', !visible(doc).includes('about'));
    type(doc, 'zzqx nothing');
    check('no rows for nonsense', visible(doc).length === 0);
    check('and says so', doc.querySelector('.settings-rail-empty').hidden === false);
    type(doc, '');
    check('clearing shows every row again', visible(doc).length === ORDER.length
      && doc.querySelector('.settings-rail-empty').hidden === true);

    // Fields in the open section that match are marked.
    type(doc, 'theme');
    const hits = Array.from(doc.querySelectorAll('.settings-body .st-search-hit'));
    check('matching fields on screen are marked',
      hits.length >= 1 && hits[0].querySelector('.st-label').textContent === 'Theme');

    // Enter opens the first match and scrolls to the field.
    type(doc, 'suggest your next');
    scrolled.length = 0;
    const ev = key(doc, 'Enter');
    check('Enter opens the first matching section', active(doc) === 'experimental');
    check('Enter does not submit anything else', ev.defaultPrevented);
    check('the query survives the re-render', search(doc).value === 'suggest your next');
    check('and the rail stays filtered', visible(doc).join() === 'experimental');
    const target = scrolled[0];
    check('it scrolls to the field',
      !!target && target.querySelector('.st-switch-label').textContent === 'Suggest your next message');
    check('and marks it', !!target && target.classList.contains('st-search-hit'));
  }

  console.log('\nA rail click while searching jumps to the field:');
  {
    const { T, doc, scrolled } = load();
    await T.openSettings('general');
    type(doc, 'debug mode');
    scrolled.length = 0;
    items(doc).find((i) => i.dataset.tab === 'about').click();
    check('About opens', active(doc) === 'about');
    check('the Debug mode heading is the jump target',
      !!scrolled[0] && scrolled[0].textContent === 'Debug mode');
  }

  console.log('\nHelp text of a section already opened is searchable:');
  {
    const { T, doc } = load();
    await T.openSettings('experimental');
    // Only in the Recheck help, not in SEARCH_TERMS.
    type(doc, 'node --version');
    check('help text finds the section it was rendered in', visible(doc).join() === 'experimental');
  }

  console.log('\nEsc clears the search box before it closes Settings:');
  {
    const { T, window, doc } = load();
    await T.openSettings('general');
    type(doc, 'chat');
    key(doc, 'Escape');
    check('the box is cleared', search(doc).value === '' && visible(doc).length === ORDER.length);
    check('Settings is still open', window.settingsIsOpen() === true);
  }

  console.log('\nReopening Settings clears the search:');
  {
    const { T, window, doc } = load();
    await T.openSettings('general');
    type(doc, 'chat');
    await window.closeSettings(true);
    await T.openSettings('general');
    check('empty box, full rail', search(doc).value === '' && visible(doc).length === ORDER.length);
  }

  console.log('\nThe Chat view toggle round-trips from Experimental:');
  {
    const { T, doc, state } = load();
    state.config = { chatView: { enabled: false }, sdkRuntime: { enabled: false, byKind: {} } };
    await T.openSettings('experimental');
    const t = doc.querySelector('.settings-body input.st-chat-view-toggle');
    check('the toggle renders', !!t);
    check('labelled as before', !!t && t.closest('.st-field').querySelector('.st-switch-label').textContent
      === 'Show the Terminal | Chat toggle');
    check('its help names the CLI flag', !!t && t.closest('.st-field').textContent.includes('crow ui set --chat-view'));
    check('off as stored', !!t && t.checked === false);
    t.checked = true;
    t.onchange();
    doc.querySelector('.settings-foot .action-primary').click();
    await settle();
    const saved = state.saved[state.saved.length - 1];
    check('Save sends chatView.enabled through set-config', !!saved && saved.chatView && saved.chatView.enabled === true);
    check('the same config key, nothing else moved',
      !!saved && saved.sdkRuntime && saved.sdkRuntime.enabled === false);
  }
  {
    const { T, doc } = load();
    await T.openSettings('experimental');
    check('an absent chatView reads off', doc.querySelector('.settings-body input.st-chat-view-toggle').checked === false);
  }

  console.log('\nGeneral and About lost only what moved:');
  {
    const { T, doc } = load();
    await T.openSettings('general');
    const body = doc.querySelector('.settings-body');
    check('General has no Chat view', !groups(doc).some((g) => /Chat view/.test(g)) && !body.querySelector('.st-chat-view-toggle'));
    check('General has no SDK runtime controls', !body.querySelector('.st-sdk-runtime-toggle, .st-sdk-runtime-work, .st-sdk-prompt-suggestions'));
    check('General still has the Agent group', groups(doc).includes('Agent'));
    await T.openSettings('about');
    check('Debug mode is still in About', groups(doc).includes('Debug mode')
      && /Enable debug mode/.test(doc.querySelector('.settings-body').textContent));
    check('the SDK host check left About', !groups(doc).includes('Agent SDK runtime')
      && !doc.querySelector('.settings-body .st-runtime'));
  }

  console.log('\nDrift gate: every group heading is in SEARCH_TERMS:');
  {
    const src = fs.readFileSync(WEB + 'settings.js', 'utf8');
    const m = src.match(/const SEARCH_TERMS = (\{[\s\S]*?\n {2}\});/);
    check('found SEARCH_TERMS in settings.js', !!m);
    const terms = m ? vm.runInNewContext('(' + m[1] + ')') : {};
    check('one entry per section', JSON.stringify(Object.keys(terms)) === JSON.stringify(ORDER));
    const { T, doc } = load();
    for (const tab of ORDER) {
      await T.openSettings(tab);
      await settle();
      const missing = groups(doc).filter((g) => !(terms[tab] || []).some((t) => t.toLowerCase() === g.toLowerCase()));
      check(tab + ': ' + (missing.length ? 'missing ' + JSON.stringify(missing) : 'all headings indexed'), missing.length === 0);
    }
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
