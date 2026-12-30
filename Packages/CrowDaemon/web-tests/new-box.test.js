const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// crow#1988: New, one box that starts anything (new-box.js and quick-spawn.js).
// Runs the real client scripts under jsdom against a stubbed rpc, and checks:
//   - the plan line says what Start will do, for text, no repo, an issue link
//     and a pull request link, before anything is started;
//   - text goes to spawn-child, no repo to create-manager, an issue link to
//     work-on-issue (waited for), a pull request link to start-review, or to
//     spawn-child with pr_url when it is yours;
//   - Start waits until it is known whose a pull request is, and never starts
//     a link it can't;
//   - a link that already has a session opens that session;
//   - Claude and Codex, with model, effort and permission mode in one menu
//     (agent-model-picker.js), remembered between boxes and page loads, per agent and per
//     kind of session, and sent only where they apply;
//   - a refused start keeps the text and the choice, and names the Manager
//     finishing a failed setup;
//   - everything works by keyboard, and with an on-screen keyboard Enter is a
//     new line.
const epilogue = `
;globalThis.__t = {
  render(list){ sessions = list; sessionsLoaded = true; lastSidebarSig = null; renderSidebar(); },
  set rpc(v){ rpc = v; },
  get draft(){ return quickSpawnDraft; },
  get pending(){ return quickSpawnPending; },
  link(t){ return newBoxLink(t); },
  openNewBox(s){ return openNewBox(s); },
  onScreenKeyboard(){ composerEnterSends = () => false; },
  opened: [],
  stub(){
    const t = globalThis.__t;
    selectSession = function (id) { t.opened.push(id); };
    alertModal = function (m) { t.alerts.push(m); return Promise.resolve(); };
  },
  alerts: [],
};
`;

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
const flush = () => new Promise((resolve) => setImmediate(resolve));
const drain = async () => { for (let i = 0; i < 20; i++) await flush(); };
function deferred() {
  let resolve; let reject;
  const promise = new Promise((a, b) => { resolve = a; reject = b; });
  return { promise, resolve, reject };
}

const EFFORTS = ['low', 'medium', 'high', 'xhigh', 'max'];
const MODES = ['plan', 'default', 'acceptEdits', 'auto'].map((v) => ({
  value: v, label: { plan: 'Plan', default: 'Manual', acceptEdits: 'Accept edits', auto: 'Auto' }[v], description: v + ' text',
}));
function agentRow(over) {
  return Object.assign({
    kind: 'claude-code', name: 'Claude Code', available: true, work_runtime: 'sdk', manager_runtime: 'sdk',
    review_runtime: 'sdk', sdk_problem: null, effort_levels: EFFORTS, permission_modes: MODES,
    models: [
      { value: 'opus', display_name: 'Opus', supported_effort_levels: EFFORTS, supports_auto_mode: true },
      { value: 'haiku', display_name: 'Haiku', supported_effort_levels: [], supports_auto_mode: false },
    ],
  }, over || {});
}
const CODEX = agentRow({
  kind: 'codex', name: 'Codex',
  models: [{ value: 'gpt-x', display_name: 'GPT-X', supported_effort_levels: ['low', 'high'], supports_auto_mode: false }],
});
const OPTIONS = {
  agents: [agentRow(), CODEX],
  defaults: {
    work: { agent: 'claude-code', permission_mode: 'plan' }, manager: { agent: 'claude-code', permission_mode: 'auto' },
    review: { agent: 'claude-code', permission_mode: 'auto' },
  },
};

const ISSUE = 'https://github.com/acme/widgets/issues/42';
const PR = 'https://github.com/acme/widgets/pull/7';
const issueAnswer = (over) => Object.assign({
  url: ISSUE, kind: 'issue', repo: 'acme/widgets', number: 42, title: 'Dark theme', author: 'pat', state: 'open',
  mine: null, self_review: false, workspace: 'Corveil', clones_repo: false, session: null, problem: null,
}, over || {});
const prAnswer = (over) => issueAnswer(Object.assign({
  url: PR, kind: 'pull_request', number: 7, title: 'Fix fonts', mine: false }, over || {}));

function load({ storage, options, sessions } = {}) {
  const dom = new JSDOM(
    `<!doctype html><html><body><div id="app"></div><div id="sidebar"></div><header id="detail-header"></header>
     <div id="tabbar"></div><div id="board"></div></body></html>`,
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  for (const [k, v] of Object.entries(storage || {})) window.localStorage.setItem(k, v);
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.TextEncoder = require('util').TextEncoder;
  window.setInterval = () => 0;
  // Timers run when the test says: the box waits a moment before it looks a
  // typed link up.
  const timers = new Map();
  let next = 1;
  window.setTimeout = (fn, ms) => { timers.set(next, { fn, ms }); return next++; };
  window.clearTimeout = (id) => { timers.delete(id); };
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
  const calls = [];
  const server = {
    'workspace-list': () => ({ workspaces: [{ id: 'ws-1', name: 'Corveil' }] }),
    'defaults-get': () => ({ defaults: { manager_workspace: 'Corveil' } }),
    'workspace-repos': () => ({ path: '/dev/Corveil', repos: [{ name: 'api' }, { name: 'widgets' }] }),
    'list-sessions': () => ({ sessions: sessions || [], flags: {} }),
    'start-options': () => options || OPTIONS,
    'start-preview': (p) => (p.url === PR ? prAnswer() : issueAnswer()),
    'spawn-child': () => ({ session_id: 's-new', name: 'widgets-x', agent_started: true }),
    'create-manager': () => ({ session_id: 'm-new', name: 'Manager 2', seeded: true }),
    'start-review': () => ({ session_id: 'r-new' }),
    'work-on-issue': () => ({ route: 'start-work', status: 'ok', session_id: 'i-new', session_name: 'widgets-42' }),
  };
  T.rpc = (method, params, opts) => {
    calls.push({ method, params: params || {}, opts });
    if (!server[method]) return Promise.resolve({});
    try { return Promise.resolve(server[method](params || {})); } catch (e) { return Promise.reject(e); }
  };
  const doc = window.document;
  const board = doc.getElementById('board');
  const q = (s) => board.querySelector(s);
  const h = {
    T, window, doc, calls, server, q,
    called: (m) => calls.filter((c) => c.method === m),
    starts: () => calls.filter((c) => ['spawn-child', 'create-manager', 'work-on-issue', 'start-review', 'start-work',
      'send'].includes(c.method)),
    async open() { T.render(sessions || []); doc.querySelector('.nav-plus').click(); await drain(); },
    type(text) { q('.qs-prompt').value = text; q('.qs-prompt').dispatchEvent(new window.Event('input', { bubbles: true })); },
    runTimers() { const all = [...timers.values()].filter((t) => t.ms === 200); timers.clear(); for (const t of all) t.fn(); },
    async paste(text) { h.type(text); h.runTimers(); await drain(); },
    choose(sel, value) { const s = q(sel); s.value = value; s.dispatchEvent(new window.Event('change', { bubbles: true })); },
    key(opts) {
      const e = new window.KeyboardEvent('keydown', Object.assign({ key: 'Enter', bubbles: true, cancelable: true }, opts || {}));
      q('.qs-prompt').dispatchEvent(e);
      return e;
    },
    plan: () => q('.nb-plan').textContent,
    // The model switcher's menu (agent-model-picker.js), opened when first asked.
    summary: () => q('.nb-options .agent-options').title,
    menu(sel) {
      if (q('.nb-options .agent-pickers').hidden) q('.nb-options .agent-options').click();
      return Array.from(board.querySelectorAll('.nb-options .agent-pickers ' + sel));
    },
    tabs: () => h.menu('.agent-model-tab').filter((b) => !/^tab:star$|^add$/.test(b.dataset.fk)),
    tab: (agent) => h.menu('.agent-model-tab').find((b) => b.dataset.fk === 'tab:' + (agent || '/default')),
    models: () => h.menu('.agent-model-row').map((b) => b.dataset.value).join(),
    efforts: () => h.menu('.agent-effort-row').map((b) => b.dataset.value).join(),
    modes: () => h.menu('.agent-mode-field option').map((o) => o.value).join(),
    modeDefault: () => h.menu('.agent-mode-field option')[0].textContent,
    chosen: (what) => (h.menu('.agent-' + what + '-row').find((b) => b.getAttribute('aria-pressed') === 'true') || { dataset: {} }).dataset.value,
    pane: () => (h.menu('.agent-handoff-pane p')[0] || {}).textContent || '',
    pick(what, value) {
      if (what === 'agent') h.tab(value).click();
      else if (what === 'mode') { h.menu('select'); h.choose('.nb-options .agent-mode-field select', value); }
      else h.menu('.agent-' + what + '-row').find((b) => b.dataset.value === value).click();
    },
  };
  return h;
}

(async () => {
  console.log('What counts as a link');
  {
    const { T } = load();
    const kind = (t) => (T.link(t) || {}).kind || null;
    check('GitHub, GitLab and Jira issues, and a Jira key', [ISSUE, ISSUE + '#issuecomment-1',
      'https://gitlab.com/a/b/c/-/issues/3', 'https://acme.atlassian.net/browse/OPS-9', 'OPS-9'].every((t) => kind(t) === 'issue'));
    check('a pull request, and its files page', kind(PR) === 'pr' && kind(PR + '/files') === 'pr');
    check('every other tab of it, one commit\'s and a range\'s too', ['/changes', '/changes/abc123', '/changes/abc..def', '/commits',
      '/commits/abc123', '/checks?check_run_id=9', '/conflicts', '/files/abc123..def456', '/changes#diff-1'].every((t) => kind(PR + t) === 'pr'));
    check('its own address is the pull request\'s', T.link(PR + '/changes?w=1#diff-1').pull === PR);
    check('a page that isn\'t one of its tabs is text', kind(PR + '/settings') === null && kind(PR + '/commits/a/b') === null);
    check('spaces around it don\'t matter', kind('  ' + ISSUE + '\n') === 'issue');
    check('a request that names a link is text', kind('Look at ' + ISSUE) === null);
    check('a merge request is a link Crow can\'t start', kind('https://gitlab.com/a/b/-/merge_requests/3') === 'other');
    check('another page, and a script URL, are text', kind('https://example.com/x') === null && kind('javascript:alert(1)') === null);
  }

  console.log('\nA pull request\'s Files changed link');
  {
    const h = load();
    h.server['start-preview'] = () => { throw new Error('crowd is busy'); };
    await h.open();
    h.choose('.qs-repo', 'widgets');
    await h.paste(PR + '/changes');
    check('it is a review, though crowd couldn\'t read it', /^Reviews acme\/widgets#7 /.test(h.plan()));
    h.key();
    await drain();
    check('start-review gets the pull request\'s own address', h.starts().length === 1
      && h.starts()[0].method === 'start-review' && h.starts()[0].params.url === PR);
  }

  console.log('\nText: a session in the repo');
  {
    const h = load();
    await h.open();
    check('an empty box says what it takes', /paste an issue or pull request link/.test(h.plan()));
    h.choose('.qs-repo', 'widgets');
    h.type('Fix the font');
    check('it says what Start will do', h.plan() === 'Starts a Claude session in widgets on a new branch, with this as its first message.');
    check('nothing is looked up or started', !h.called('start-preview').length && !h.starts().length);
    h.key();
    await drain();
    check('spawn-child alone', h.starts().length === 1 && JSON.stringify(h.starts()[0].params)
      === JSON.stringify({ workspace: 'Corveil', repo: 'widgets', task: 'Fix the font' }));
    check('it opens', h.T.opened.join() === 's-new');
  }

  console.log('\nThe question over the box, and Start lighting up');
  {
    const h = load();
    await h.open();
    const ask = () => h.q('.qs-hero-ask').textContent;
    const name = () => (h.q('.qs-hero-repo').hidden ? null : h.q('.qs-repo-name').textContent);
    const ready = () => h.q('.qs-send').classList.contains('qs-ready');
    check('with no repo picked it asks for one', ask() === 'What should we build?' && name() === 'Choose a repo…');
    h.type('Fix the font');
    check('and Start is not lit', !ready());
    h.choose('.qs-repo', 'widgets');
    check('a picked repo is named in the question', ask() === 'What should we build in' && name() === 'widgets'
      && !h.q('.qs-hero-end').hidden);
    check('the Repo select is in the question', h.q('.qs-hero').contains(h.q('.qs-repo')));
    check('Start lights up', ready());
    h.type('  ');
    check('and goes out with nothing typed', !ready());
    h.type(ISSUE);
    check('a link names its own repo', ask() === 'What should we build?' && name() === null && ready());
    h.type('');
    h.choose('.qs-repo', '/manager');
    check('a Manager has no repo, and needs no text', ask() === 'What should we work on?' && name() === 'No repo' && ready());
  }

  console.log('\nNo repo: a Manager');
  {
    const h = load();
    await h.open();
    h.choose('.qs-repo', '/manager');
    check('it says so, and that it can wait', h.plan() === 'Starts a Claude Manager in Corveil. It waits for your first message.');
    h.type('Triage the board');
    check('with text, that is its first message', h.plan() === 'Starts a Claude Manager in Corveil with this as its first message.');
    h.key();
    await drain();
    check('create-manager with the workspace and the prompt', h.starts().length === 1 && h.starts()[0].method === 'create-manager'
      && JSON.stringify(h.starts()[0].params) === JSON.stringify({ workspace: 'Corveil', prompt: 'Triage the board' }));
    check('it opens, and the next box has a repo again', h.T.opened.join() === 'm-new' && !h.T.draft.manager);
  }

  console.log('\nAn issue link');
  {
    const h = load();
    await h.open();
    h.type(ISSUE);
    check('the pickers go: the link names its repo', h.q('.qs-pickers').hidden);
    check('it says so before crowd answers', h.plan() === 'Starts a Claude session on acme/widgets#42.');
    h.runTimers();
    await drain();
    check('one lookup', h.called('start-preview').length === 1);
    check('then with the title and the workspace', h.plan() === 'Starts a Claude session on acme/widgets#42 “Dark theme” in Corveil.');
    const work = deferred();
    h.server['work-on-issue'] = () => work.promise;
    h.key();
    await drain();
    const [start] = h.starts();
    check('work-on-issue, waited for', h.starts().length === 1 && start.method === 'work-on-issue'
      && JSON.stringify(start.params) === JSON.stringify({ url: ISSUE, wait: true }) && start.opts.timeoutMs === 600000);
    check('a Starting row at once', h.doc.querySelectorAll('.quick-spawn-row').length === 1);
    work.resolve({ route: 'start-work', status: 'ok', session_id: 'i-new', session_name: 'widgets-42' });
    await drain();
    check('it opens', h.T.opened.join() === 'i-new' && h.T.draft.text === '');

    h.server['start-preview'] = () => issueAnswer({ clones_repo: true, state: 'closed' });
    await h.open();
    await h.paste(ISSUE);
    check('a clone and a closed issue are said', /It clones acme\/widgets first\. The issue is closed\./.test(h.plan()));
  }

  console.log('\nAn epic\'s cascade');
  {
    const CASCADE = '/crow-cascade-epic ' + ISSUE;
    const { T } = load();
    check('the command with an issue link is one, with its flags', T.link(CASCADE).cascade === true
      && T.link(CASCADE).url === ISSUE && T.link(CASCADE + ' --gate auto --wave 2').flags === '--gate auto --wave 2');
    check('anything else after it is text', T.link('/crow-cascade-epic') === null && T.link('/crow-cascade-epic the auth epic') === null
      && T.link('/crow-cascade-epic ' + PR) === null && T.link('run ' + CASCADE) === null);

    const h = load();
    await h.open();
    await h.paste(CASCADE + ' --gate auto');
    check('one line says what it does', h.plan() === 'Starts a Claude session that cascades acme/widgets#42 “Dark theme” in Corveil: '
      + 'a child session per sub-ticket, and the next wave once this one’s pull requests merge.');
    check('the pickers go, as for any link', h.q('.qs-pickers').hidden);
    const work = deferred();
    h.server['work-on-issue'] = () => work.promise;
    h.key();
    await drain();
    check('work-on-issue with the cascade and its flags, and no Manager', h.starts().length === 1 && h.starts()[0].method === 'work-on-issue'
      && JSON.stringify(h.starts()[0].params) === JSON.stringify({ url: ISSUE, wait: true, cascade: true, cascade_flags: '--gate auto' })
      && h.starts()[0].opts.timeoutMs === 600000);
    check('a Starting row at once', h.doc.querySelectorAll('.quick-spawn-row').length === 1);
    const row = { id: 'c-1', kind: 'work', status: 'active', name: 'widgets-42-dark-theme', repo: 'widgets', ticket_url: ISSUE };
    h.T.render([row]);
    check('a plain session on the epic doesn\'t take it', h.doc.querySelectorAll('.quick-spawn-row').length === 1);
    h.T.render([Object.assign({}, row, { is_cascade: true })]);
    check('the cascade session does', h.doc.querySelectorAll('.quick-spawn-row').length === 0);
    work.resolve({ route: 'start-work', status: 'ok', session_id: 'c-1', session_name: 'widgets-42-cascade-dark-theme' });
    await drain();
    check('it opens', h.T.opened.join() === 'c-1');
  }

  console.log('\nAn issue whose setup fails keeps the link, and names the Manager on it');
  {
    const h = load();
    await h.open();
    h.pick('agent', 'codex');
    await h.paste(ISSUE);
    h.server['work-on-issue'] = () => ({
      route: 'start-work', status: 'error', step: 'create_worktree', message: 'the branch exists',
      fallback_manager: { id: 'm-fix', name: 'setup widgets-42' },
    });
    h.key();
    await drain();
    check('the link stays', h.q('.qs-prompt').value === ISSUE && !h.q('.qs-prompt').readOnly);
    check('the error says what failed', /the branch exists \(create_worktree\)/.test(h.q('.qs-error').textContent) && !h.q('.qs-error').hidden);
    check('the agent stays picked', h.tab('codex').classList.contains('in-use'));
    check('nothing opened', h.T.opened.length === 0);
    const link = h.q('.qs-error a');
    check('the Manager finishing it is a link', !!link && link.textContent === 'Open setup widgets-42');
    link.click();
    check('that opens it', h.T.opened.join() === 'm-fix');
  }

  console.log('\nSomeone else\'s pull request: Review');
  {
    const h = load();
    await h.open();
    const look = deferred();
    h.server['start-preview'] = () => look.promise;
    h.type(PR);
    h.runTimers();
    await drain();
    check('Start waits until it knows whose it is', h.q('.qs-send').disabled && /^Looking at acme\/widgets#7…$/.test(h.plan()));
    h.key();
    await drain();
    check('Enter too', h.starts().length === 0);
    look.resolve(prAnswer());
    await drain();
    check('then it reviews', h.plan() === 'Reviews acme/widgets#7 “Fix fonts” by pat with Claude.' && !h.q('.qs-send').disabled);
    check('and offers nothing else', h.q('.nb-pr-actions').hidden);
    h.key();
    await drain();
    check('start-review with the link', h.starts().length === 1 && h.starts()[0].method === 'start-review'
      && JSON.stringify(h.starts()[0].params) === JSON.stringify({ url: PR }));
  }

  console.log('\nYour own pull request: Work on it');
  {
    const h = load();
    await h.open();
    h.server['start-preview'] = () => prAnswer({ mine: true });
    await h.paste(PR + '/files');
    check('it works on it, on its branch', h.plan() === 'Starts a Claude session on your pull request acme/widgets#7 “Fix fonts”, on its branch.');
    check('Review isn\'t offered: Crow would refuse it', h.q('.nb-pr-actions').hidden);
    h.key();
    await drain();
    check('spawn-child with pr_url, as crowd wrote it', h.starts().length === 1 && h.starts()[0].method === 'spawn-child'
      && JSON.stringify(h.starts()[0].params) === JSON.stringify({ pr_url: PR }));

    h.server['start-preview'] = () => prAnswer({ mine: true, self_review: true });
    await h.open();
    await h.paste(PR);
    const buttons = Array.from(h.q('.nb-pr-actions').children).filter((b) => !b.hidden);
    check('where the workspace reviews your own, both are offered', !h.q('.nb-pr-actions').hidden
      && buttons.map((b) => b.textContent).join() === 'Review,Work on it'
      && buttons[1].getAttribute('aria-pressed') === 'true');
    buttons[0].click();
    check('Review is one press away', /^Reviews /.test(h.plan()) && buttons[0].getAttribute('aria-pressed') === 'true');
    h.calls.length = 0;
    h.key();
    await drain();
    check('and starts a review', h.starts().length === 1 && h.starts()[0].method === 'start-review');
  }

  console.log('\nA link nobody could read, and one Crow can\'t start');
  {
    const h = load();
    await h.open();
    h.server['start-preview'] = () => { throw new Error('rpc: gh is not signed in'); };
    await h.paste(PR);
    check('the choice is yours, and the plan says why', !h.q('.nb-pr-actions').hidden && /couldn’t check the link first: rpc: gh is not signed in/.test(h.plan())
      && !h.q('.qs-send').disabled);
    h.server['start-preview'] = () => ({ url: 'https://gitlab.com/a/b/-/merge_requests/3', kind: 'unsupported', problem: 'No merge requests.' });
    await h.paste('https://gitlab.com/a/b/-/merge_requests/3');
    check('a merge request is refused before Start', h.q('.qs-send').disabled && h.plan() === 'No merge requests.');
    h.key();
    await drain();
    check('Enter starts nothing', h.starts().length === 0);
    // An answer for a link since replaced is dropped.
    const slow = deferred();
    h.server['start-preview'] = () => slow.promise;
    h.type(PR);
    h.runTimers();
    h.type('Something else');
    slow.resolve(prAnswer({ mine: true }));
    await drain();
    check('a late answer about another link changes nothing', /new branch/.test(h.plan()) && h.T.draft.preview === null);
  }

  console.log('\nA link that already has a session');
  {
    const h = load();
    await h.open();
    h.server['start-preview'] = () => issueAnswer({ session: { id: 'have', name: 'widgets-42', kind: 'work' } });
    await h.paste(ISSUE);
    check('it says so', /already has a session, widgets-42\. Start opens it\./.test(h.plan()) && h.q('.qs-send').textContent === 'Open session');
    h.key();
    await drain();
    check('Start opens it, and starts nothing', h.T.opened.join() === 'have' && h.starts().length === 0);
    await h.open();
    h.server['start-preview'] = () => prAnswer({ session: { id: 'work', name: 'widgets-7', kind: 'work' } });
    await h.paste(PR);
    check('a work session on a pull request doesn\'t stop its review', /^Reviews /.test(h.plan()) && h.q('.qs-send').getAttribute('aria-label') === 'Start');
  }

  console.log('\nAgent, model, effort and mode behind one control');
  let stored;
  {
    const h = load();
    await h.open();
    check('one button, reading Claude, its menu closed', h.summary() === 'Claude' && h.q('.nb-options .agent-pickers').hidden
      && h.q('.nb-options .agent-options-text').textContent === 'Claude');
    check('Claude and Codex, with the default first', h.tabs().map((b) => b.dataset.fk).join() === 'tab:/default,tab:claude-code,tab:codex'
      && h.tabs()[0].getAttribute('aria-label') === 'Default (Claude)' && h.tabs()[0].classList.contains('in-use'));
    check('Ultracode isn\'t offered: nothing runs yet', !h.menu('.agent-ultracode').length);
    check('the default mode is named', h.modeDefault() === 'Default (Plan)');
    h.pick('model', 'haiku');
    check('a model with no effort levels, and no auto, offers neither', h.efforts() === '' && h.modes() === ',plan,default,acceptEdits');
    h.pick('agent', 'codex');
    check('each agent has its own models', h.models() === ',gpt-x' && h.chosen('model') === '');
    h.pick('model', 'gpt-x');
    check('and that model\'s efforts', h.efforts() === ',low,high');
    h.pick('effort', 'high');
    h.pick('mode', 'auto');
    check('the row and the plan say it', h.summary() === 'Codex · GPT-X · High · Auto' && (h.type('Fix it'), /^Starts a Codex session/.test(h.plan())));
    h.choose('.qs-repo', 'widgets');
    h.key();
    await drain();
    const p = h.starts()[0].params;
    check('all four are sent', p.agent_kind === 'codex' && p.model === 'gpt-x' && p.effort === 'high' && p.permission_mode === 'auto');
    await h.open();
    check('the next box remembers', h.summary() === 'Codex · GPT-X · High · Auto');
    h.choose('.qs-repo', '/manager');
    check('the mode is kept per kind of session', h.summary() === 'Codex · GPT-X · High' && h.modes() === ',default,acceptEdits,auto');
    h.pick('agent', 'claude-code');
    check('and the model per agent', h.summary() === 'Claude · Haiku');
    h.pick('agent', 'codex');
    stored = h.window.localStorage.getItem('crow.newBox.options');
  }
  {
    const h = load({ storage: { 'crow.newBox.options': stored } });
    await h.open();
    check('and so does the next page load', h.summary() === 'Codex · GPT-X · High · Auto');
    await h.paste(ISSUE);
    h.key();
    await drain();
    const p = h.starts()[0].params;
    check('a ticket link sends them too', p.agent_kind === 'codex' && p.model === 'gpt-x' && p.permission_mode === 'auto' && p.wait === true);
  }
  {
    // crow#2037: OpenCode with work sessions on the SDK runtime, and the rest
    // in a terminal. It has no Auto of its own, so a session whose settings ask
    // for it starts in the mode that asks.
    const OPENCODE = agentRow({ kind: 'opencode', name: 'OpenCode', manager_runtime: 'terminal', review_runtime: 'terminal',
      effort_levels: [], permission_modes: MODES.filter((m) => m.value !== 'auto'),
      models: [{ value: 'acme/fast', display_name: 'Fast', supported_effort_levels: ['high'], supports_auto_mode: false }] });
    const auto = { agent: 'opencode', permission_mode: 'auto' };
    const h = load({ options: { agents: [agentRow(), CODEX, OPENCODE], defaults: { work: auto, manager: auto, review: auto } } });
    await h.open();
    await h.paste(ISSUE);
    check('a ticket\'s default agent is Settings\', OpenCode here', h.tab('').getAttribute('aria-label') === 'Default (OpenCode)');
    check('it takes a model, and no Auto', h.models() === ',acme/fast' && h.modes() === ',plan,default,acceptEdits');
    check('the default mode is the one it starts in', h.modeDefault() === 'Default (Manual)');
    h.pick('agent', 'opencode');
    h.pick('model', 'acme/fast');
    h.key();
    await drain();
    const p = h.starts()[0].params;
    check('Start sends the agent and its model', p.agent_kind === 'opencode' && p.model === 'acme/fast' && !p.permission_mode);
    await h.open();
    h.choose('.qs-repo', '/manager');
    check('a Manager runs in a terminal, and says so', !h.models() && !h.menu('select').length
      && /starts in a terminal/.test(h.pane()));
  }
  {
    // crow#2039: an OpenCode Manager on the SDK runtime. Its row says which
    // modes a Manager gets and the one it starts in: Auto only once the
    // operator chose to let OpenCode's Managers run without asking.
    const noAuto = MODES.filter((m) => m.value !== 'auto');
    for (const unasked of [false, true]) {
      const OPENCODE = agentRow({ kind: 'opencode', name: 'OpenCode', manager_runtime: 'sdk', effort_levels: [],
        permission_modes: noAuto, manager_permission_modes: unasked ? MODES : noAuto,
        manager_permission_mode: unasked ? 'auto' : 'default', models: [] });
      const auto = { agent: 'opencode', permission_mode: 'auto' };
      const h = load({ options: { agents: [agentRow(), CODEX, OPENCODE], defaults: { work: auto, manager: auto, review: auto } } });
      await h.open();
      h.choose('.qs-repo', '/manager');
      check(unasked ? 'chosen, a Manager starts in Auto and offers it' : 'not chosen, a Manager starts in the mode that asks, with no Auto',
        h.modes() === (unasked ? ',default,acceptEdits,auto' : ',default,acceptEdits')
          && h.modeDefault() === (unasked ? 'Default (Auto)' : 'Default (Manual)'));
      await h.paste(ISSUE);
      check('and a work session never offers it', h.modes() === ',plan,default,acceptEdits');
    }
  }
  {
    // Claude in a terminal takes none of the three; Codex isn't there.
    const h = load({
      storage: { 'crow.newBox.options': JSON.stringify({ agent: null, byAgent: { 'claude-code': { model: 'opus' } }, modes: { work: 'auto' } }) },
      options: { agents: [agentRow({ work_runtime: 'terminal' }), Object.assign({}, CODEX, { available: false, sdk_problem: 'Codex isn’t installed.' })], defaults: OPTIONS.defaults },
    });
    await h.open();
    await h.paste(ISSUE);
    check('a terminal session offers none of them, and says why', !h.models() && !h.menu('select').length
      && /starts in a terminal/.test(h.pane()) && h.summary() === 'Claude');
    h.key();
    await drain();
    check('and sends none of them', JSON.stringify(h.starts()[0].params) === JSON.stringify({ url: ISSUE, wait: true }));
    const codex = h.tab('codex');
    check('an agent that isn\'t installed can\'t be picked', codex.disabled && /not installed/.test(codex.getAttribute('aria-label')));
  }
  {
    const h = load({ storage: { 'crow.newBox.options': 'not json' } });
    h.server['start-options'] = () => { throw new Error('rpc: down'); };
    await h.open();
    h.choose('.qs-repo', 'widgets');
    h.type('Fix it');
    h.key();
    await drain();
    check('with no agent list, a start still goes, with the defaults', h.starts().length === 1 && !('agent_kind' in h.starts()[0].params));
  }

  {
    // The way back to no choice, for all four, and what each step sends.
    const h = load();
    await h.open();
    h.choose('.qs-repo', 'widgets');
    h.pick('agent', 'codex');
    check('an agent\'s tab picks it and stays open: no handoff', h.summary() === 'Codex' && !h.menu('.agent-handoff-pane, .agent-handoff-go').length
      && !h.called('handoff-agent').length);
    h.pick('model', 'gpt-x');
    h.pick('effort', 'high');
    h.pick('mode', 'default');
    check('a mode that is named default is a choice', h.summary() === 'Codex · GPT-X · High · Manual');
    check('the button says it, with the agent\'s mark', h.q('.nb-options .agent-options-text').textContent === 'GPT-X High · Manual');
    h.pick('mode', '');
    h.pick('effort', '');
    h.pick('model', '');
    h.pick('agent', '');
    check('all four go back to Default', h.summary() === 'Claude' && h.tab('').classList.contains('in-use'));
    check('kept in the shape it always had', h.window.localStorage.getItem('crow.newBox.options')
      === JSON.stringify({ agent: null, byAgent: { codex: { model: null, effort: null } }, modes: { work: null } }));
    h.type('Fix it');
    h.key();
    await drain();
    check('and nothing is sent for them', JSON.stringify(h.starts()[0].params) === JSON.stringify({ workspace: 'Corveil', repo: 'widgets', task: 'Fix it' }));
  }
  {
    // The menu by keyboard, and closing it.
    const h = load();
    await h.open();
    h.choose('.qs-repo', 'widgets');
    h.type('Fix it');
    const box = h.q('.nb-options .agent-pickers');
    const search = () => h.menu('.agent-model-search input')[0];
    const key = (over) => search().dispatchEvent(new h.window.KeyboardEvent('keydown', Object.assign({ bubbles: true, cancelable: true }, over)));
    check('it opens on the search box', search() === h.doc.activeElement);
    search().value = 'hai';
    search().dispatchEvent(new h.window.Event('input', { bubbles: true }));
    check('typing filters', h.models() === 'haiku');
    key({ key: 'Enter' });
    check('Enter picks the first match, and starts nothing', h.summary() === 'Claude · Haiku' && !h.starts().length);
    key({ key: 'Escape' });
    check('Esc closes it, back on its button', box.hidden && h.doc.activeElement === h.q('.nb-options .agent-options'));
    h.menu('.agent-model-star')[1].click();
    h.menu('[data-fk="tab:star"]')[0].click();
    check('a starred model is in the first tab', h.models() === 'opus' && h.summary() === 'Claude · Haiku');
    h.q('.qs-prompt').dispatchEvent(new h.window.Event('pointerdown', { bubbles: true }));
    check('a press outside closes it', box.hidden);
    h.menu('select');
    const start = deferred();
    h.server['spawn-child'] = () => start.promise;
    h.key();
    await drain();
    check('a start in flight closes it and holds the button', box.hidden && h.q('.nb-options .agent-options').disabled);
    start.resolve({ session_id: 's-new', name: 'widgets-x', agent_started: true });
    await drain();
  }
  {
    // A model from a list crowd no longer gives stays yours, and can be let go.
    const h = load({ storage: { 'crow.newBox.options': JSON.stringify({ agent: 'codex', byAgent: { codex: { model: 'gone' } }, modes: {} }) },
      options: { agents: [agentRow(), Object.assign({}, CODEX, { models: [] })], defaults: OPTIONS.defaults } });
    await h.open();
    check('a remembered model no longer listed is still picked', h.summary() === 'Codex · gone' && h.models() === ',gone' && h.chosen('model') === 'gone');
    h.pick('model', '');
    check('and Default is the way out', h.summary() === 'Codex' && h.models() === '');
  }
  {
    // A review names no agent until you do, and crowd's word on Full access.
    const full = { value: 'bypassPermissions', label: 'Full access', description: '' };
    const h = load({ options: { agents: [agentRow({ permission_modes: MODES.concat([full]) }), CODEX], defaults: OPTIONS.defaults } });
    await h.open();
    check('Full access is never offered', !/bypassPermissions/.test(h.modes()));
    await h.paste(PR);
    check('a review with no agent picked says to pick one', !h.models() && h.pane() === 'Pick an agent to choose its model, effort and mode.');
    h.pick('agent', 'claude-code');
    check('with one, it has its models and no Plan', h.models() === ',opus,haiku' && h.modes() === ',default,acceptEdits,auto');
  }

  // A remembered choice is never dropped because crowd hasn't said yet what the
  // agents take: Start waits for it (the review of crow#2026).
  const REMEMBERED = { 'crow.newBox.options': JSON.stringify({
    agent: null, byAgent: { 'claude-code': { model: 'haiku' } }, modes: { manager: 'default' } }) };
  {
    const h = load({ storage: REMEMBERED });
    let answer;
    h.server['start-options'] = () => new Promise((resolve) => { answer = resolve; });
    await h.open();
    h.choose('.qs-repo', '/manager');
    h.type('Triage');
    check('it says it is checking the choice', /Checking the model, effort or permission mode/.test(h.plan()) && h.q('.qs-send').disabled);
    h.key();
    h.key({ metaKey: true });
    await drain();
    check('and starts nothing', h.starts().length === 0 && h.q('.qs-prompt').value === 'Triage');
    answer(OPTIONS);
    await drain();
    h.key();
    await drain();
    const p = (h.starts()[0] || {}).params || {};
    check('then the remembered model and mode go with it', h.starts().length === 1 && p.model === 'haiku' && p.permission_mode === 'default');
  }
  {
    const h = load({ storage: REMEMBERED });
    h.server['start-options'] = () => { throw new Error('rpc: down'); };
    await h.open();
    await h.paste(ISSUE);
    h.key();
    await drain();
    check('agents that failed to load hold it back, and say so', h.starts().length === 0
      && /Could not load the agents: rpc: down/.test(h.plan()) && h.q('.nb-plan').classList.contains('nb-plan-problem'));
    h.server['start-options'] = () => OPTIONS;
    Array.from(h.q('.qs-note').querySelectorAll('button')).find((b) => b.textContent === 'Try again').click();
    await drain();
    h.key();
    await drain();
    check('Try again asks for them, and it goes', h.starts().length === 1 && h.starts()[0].params.model === 'haiku');
  }
  {
    // A review's options wait for you to name its agent, so none is held back.
    const h = load({ storage: REMEMBERED });
    h.server['start-options'] = () => new Promise(() => {});
    await h.open();
    await h.paste(PR);
    h.key();
    await drain();
    check('a review with no agent named goes without them', h.starts().length === 1 && h.starts()[0].method === 'start-review');
  }

  console.log('\nA refused start keeps the text');
  for (const [what, set] of [
    ['a Manager', (h) => { h.choose('.qs-repo', '/manager'); h.type('Triage'); }],
    ['a review', (h) => h.paste(PR)],
  ]) {
    const h = load();
    await h.open();
    await set(h);
    const text = h.q('.qs-prompt').value;
    const no = () => { throw Object.assign(new Error('crowd said no'), { code: -32000 }); };
    h.server['create-manager'] = no;
    h.server['start-review'] = no;
    h.key();
    await drain();
    check(what + ': text, choice and message', h.q('.qs-prompt').value === text && h.q('.qs-error').textContent === 'crowd said no'
      && (what !== 'a Manager' || h.q('.qs-repo').value === '/manager'));
    // In the background the box is empty at once, and takes the text back.
    h.key({ metaKey: true });
    await drain();
    check(what + ': from ⌘Enter too', h.q('.qs-prompt').value === text && h.q('.qs-error').textContent === 'crowd said no');
  }

  console.log('\nA refused pull request start keeps Review or Work on it');
  for (const [what, answer, action, method] of [
    ['yours, Review picked', () => prAnswer({ mine: true, self_review: true }), 'review', 'start-review'],
    ['nobody\'s known, Work on it picked', () => prAnswer({ mine: null }), 'work', 'spawn-child'],
  ]) {
    const h = load();
    await h.open();
    h.server['start-preview'] = answer;
    h.server[method] = () => { throw Object.assign(new Error('the clone failed'), { code: -32000 }); };
    const pressed = () => h.q('.nb-pr-action[aria-pressed="true"]').dataset.action;
    const settle = async () => { h.runTimers(); await drain(); };
    await h.paste(PR);
    check(what + ': it isn\'t the default', pressed() !== action);
    h.q('.nb-pr-action[data-action="' + action + '"]').click();
    h.key();
    await drain();
    await settle();
    check(what + ': still picked after the refusal', pressed() === action && h.q('.qs-error').textContent === 'the clone failed');
    h.key({ metaKey: true });
    await drain();
    await settle();
    check(what + ': and after one in the background', pressed() === action && h.q('.qs-prompt').value === PR);
    // Something else typed meanwhile: its row brings the action back.
    const slow = deferred();
    h.server[method] = () => slow.promise;
    h.key({ metaKey: true });
    await drain();
    h.type('Something else');
    slow.reject(Object.assign(new Error('the clone failed'), { code: -32000 }));
    await drain();
    h.type('');
    h.doc.querySelector('.quick-spawn-row.qs-failed').click();
    await drain();
    await settle();
    check(what + ': and from its Couldn\'t start row', h.q('.qs-prompt').value === PR && pressed() === action);
    h.key();
    await drain();
    check(what + ': every start was the one picked', h.starts().length === 4 && h.starts().every((c) => c.method === method));
    await h.paste('https://github.com/acme/widgets/pull/8');
    check(what + ': another pull request starts from its default', pressed() !== action);
  }

  console.log('\nA Jira key starts by its address');
  {
    const BROWSE = 'https://acme.atlassian.net/browse/OPS-9';
    const h = load();
    await h.open();
    const slow = deferred();
    h.server['start-preview'] = () => slow.promise;
    await h.paste('OPS-9');
    h.key();
    h.key({ metaKey: true });
    await drain();
    check('until crowd knows it, Start waits and says so', h.starts().length === 0 && h.q('.qs-send').disabled
      && h.plan() === 'Looking at OPS-9…' && h.q('.qs-prompt').value === 'OPS-9');
    slow.resolve(issueAnswer({ url: BROWSE, repo: null, number: 9, title: 'Rotate logs' }));
    await drain();
    h.key();
    await drain();
    check('then it starts, by its address', h.starts().length === 1 && h.starts()[0].method === 'work-on-issue'
      && h.starts()[0].params.url === BROWSE);
    for (const [what, answer, says] of [
      ['a lookup that failed', () => { throw new Error('crowd is busy'); }, 'Crow couldn’t look OPS-9 up: crowd is busy.'],
      ['a key no workspace has', () => issueAnswer({ url: 'OPS-9', repo: null, workspace: null, problem: 'No workspace uses Jira.' }),
        'No workspace uses Jira.'],
    ]) {
      const k = load();
      await k.open();
      k.server['start-preview'] = answer;
      await k.paste('OPS-9');
      k.key();
      await drain();
      check(what + ' starts nothing, and says what to paste', k.starts().length === 0 && k.q('.qs-send').disabled
        && k.plan() === says + ' Paste the ticket’s link instead.');
    }
    const u = load();
    await u.open();
    u.type(BROWSE);
    check('its link needs no wait', !u.q('.qs-send').disabled);
  }

  console.log('\nAn issue link that is a pull request');
  {
    const h = load();
    await h.open();
    h.server['start-preview'] = () => issueAnswer({ kind: 'unsupported', problem: 'This link is a pull request. Paste its /pull/ link.' });
    await h.paste(ISSUE);
    h.key();
    await drain();
    check('Start is off, and says what to paste', h.q('.qs-send').disabled && h.starts().length === 0
      && h.plan() === 'This link is a pull request. Paste its /pull/ link.');
  }

  console.log('\nBy keyboard, and on a phone');
  {
    const h = load();
    await h.open();
    check('the box has the focus', h.doc.activeElement === h.q('.qs-prompt'));
    check('every control is one a keyboard reaches, with a name', Array.from(h.q('.quick-spawn').querySelectorAll('select, textarea, button, summary, a'))
      .every((n) => n.tabIndex >= 0 && (n.getAttribute('aria-label') || n.textContent.trim())));
    check('the plan is read out as it changes', h.q('.nb-plan').getAttribute('role') === 'status');
    h.T.onScreenKeyboard();
    h.choose('.qs-repo', 'widgets');
    h.type('Fix it');
    check('with an on-screen keyboard Enter is a new line', !h.key().defaultPrevented && h.starts().length === 0);
    h.q('.qs-send').click();
    await drain();
    check('and Start starts it', h.starts().length === 1);
  }

  console.log(failed ? `\n${failed} FAILED` : '\nall ok');
  process.exit(failed ? 1 : 0);
})();
