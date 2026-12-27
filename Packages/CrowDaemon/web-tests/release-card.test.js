const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { WEB, loadClientSource } = require('./load-client');

// crow#2017: the release card (release-card.js) at the top of a session, and
// the release in the Inbox and on the session's row. Runs the real client
// against the real index.html body with a stubbed rpc, and draws what crowd
// really sends in each state (fixtures/release-cards.json, which CrowEngine's
// ReleaseCardTests writes and checks). It checks:
//   - every state: four steps, each with its sign, its words and, once done,
//     its time; the headline; what the card lists before and after the tag;
//   - a repo that publishes, and a tag that starts nothing;
//   - an AWS sign-in: what waits, what doesn't, and the Inbox's own controls;
//   - no other button acts, and what an agent wrote is drawn as text;
//   - it follows crowd by itself, in place, keeping the focus;
//   - what it says when its data is old, unreadable or no longer followed;
//   - several releases in one session;
//   - one Inbox entry per waiting release, and the row that asks.
// layout.test.js has it laid out, in an SDK and in a terminal session.
const FIXTURES = JSON.parse(fs.readFileSync(path.join(__dirname, 'fixtures', 'release-cards.json'), 'utf8'));

const epilogue = `
;globalThis.__t = {
  set selectedId(v) { selectedId = v; },
  set sessionsLoaded(v) { sessionsLoaded = v; },
  selectBoard: (k) => selectBoard(k),
  renderSidebar() { lastSidebarSig = null; renderSidebar(); },
  refreshSessions: () => refreshSessions(),
  releaseOnSession: () => releaseOnSession(),
  releaseReads,
  expire() { sessionDead = true; clearPageDataOnExpiry(); },
  releaseMemory: () => ({ rows: releaseRows.length, reads: releaseReads.size, sessions: releaseSessionOf.size, picks: releasePicks.size }),
  inboxCount: () => inboxCount(),
  inboxHasItems: () => inboxHasItems(),
  groupMemberPill: (s) => groupMemberPill(s),
  stub(opened) {
    refreshLive = async function () {};
    refreshArtifacts = async function () {};
    detectSessionSounds = function () {};
    persistSidebarCache = function () {};
    selectSession = function (id) { opened.push(id); };
  },
  setRpc(fn) { rpc = fn; },
  uiConfig,
};
`;
const html = fs.readFileSync(WEB + 'index.html', 'utf8');
const BODY = html.slice(html.indexOf('<body'), html.lastIndexOf('</body>') + '</body>'.length)
  .replace(/<script[\s\S]*?<\/script>/g, '');

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
function eq(name, got, want) {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) console.log('    got ' + JSON.stringify(got) + ' want ' + JSON.stringify(want));
  check(name, ok);
}
const tick = () => new Promise((r) => setImmediate(r));
async function settle() { for (let i = 0; i < 15; i++) await tick(); }
const copy = (v) => JSON.parse(JSON.stringify(v));
const SESSION = '5e1c0a55-1613-4a7e-9c2b-0d5a6e1f3b21';
const PRIMARY = { id: '00000000-0000-0000-0000-000000000000', name: 'Manager', status: 'active', kind: 'manager',
  agent_kind: 'claude-code', agent_runtime: 'terminal', is_primary_manager: true };

// A state's row and release, `min` minutes after it was made.
function state(name, over = {}, min = 1) {
  const made = FIXTURES[name];
  const shift = Date.now() - min * 60000 - Date.parse(made.now);
  const moved = JSON.parse(JSON.stringify(made), (k, v) => (typeof v === 'string' && /^\d{4}-\d\d-\d\dT[\d:]+Z$/.test(v)
    ? new Date(Date.parse(v) + shift).toISOString() : v));
  Object.assign(moved.row, over.row);
  Object.assign(moved.release, over.release);
  return moved;
}

function load(options = {}) {
  const dom = new JSDOM(`<!doctype html><html>${BODY}</html>`,
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {}, set binaryType(v) {} };
  };
  window.WebSocket.OPEN = 1;
  window.fetch = async () => { throw new Error('offline'); };
  window.setInterval = () => 0;
  window.clearInterval = () => {};
  window.setTimeout = () => 0;
  window.clearTimeout = () => {};
  window.requestAnimationFrame = () => 0;
  window.matchMedia = (q) => ({ matches: !!options.phone && q === '(max-width: 720px)', addListener() {}, addEventListener() {} });
  window.HTMLElement.prototype.scrollIntoView = function () {};
  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  T.opened = [];
  T.stub(T.opened);
  T.window = window;
  T.doc = window.document;
  T.calls = [];
  T.session = { id: SESSION, name: 'ship-v0.6', status: 'active', kind: 'work', agent_runtime: 'sdk' };
  T.server = { sessions: [PRIMARY, T.session], releases: [], aws_waits: [], records: {} };
  T.setRpc(async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') {
      if (T.server.down) throw new Error('the connection is closed');
      return { sessions: T.server.sessions, flags: {}, releases: T.server.releases, aws_waits: T.server.aws_waits };
    }
    if (method === 'release-get') {
      const record = T.server.records[params.release];
      if (typeof record === 'function') return record();
      if (!record) throw new Error('there is no release ' + params.release);
      return { release: record };
    }
    if (typeof T.server[method] === 'function') return T.server[method](params);
    return {};
  });
  T.called = (m) => T.calls.filter((c) => c.method === m);
  T.$ = (sel) => T.doc.querySelector(sel);
  T.$$ = (sel) => [...T.doc.querySelectorAll(sel)];
  T.root = () => T.$('#detail-release');
  T.text = (sel) => (T.$('#detail-release ' + sel) || {}).textContent;
  T.steps = () => T.$$('#detail-release .release-step');
  T.facts = (within = '.release-body') => Object.fromEntries(T.$$('#detail-release ' + within + ' .release-fact').map((row) => {
    const items = [...row.querySelectorAll('li')].map((li) => li.textContent);
    return [row.querySelector('dt').textContent, items.length ? items : row.querySelector('dd').textContent];
  }));
  T.links = () => Object.fromEntries(T.$$('#detail-release .release-links a').map((a) => [a.textContent, a.href]));
  // What crowd says now, and the client's next look at it.
  T.land = async (...states) => {
    if (states.length) {
      T.server.releases = states.map((s) => s.row);
      for (const s of states) T.server.records[s.row.id] = s.release;
    }
    await T.refreshSessions();
    await settle();
  };
  T.selectedId = SESSION;
  T.sessionsLoaded = true;
  return T;
}
const aws = (steps, over) => Object.assign({
  profile: 'demo', state: 'signed_out', signed_in: false, expected_account: '111122223333', found_account: null,
  message: 'AWS profile demo is signed out.', since: new Date(Date.now() - 240000).toISOString(), signing_in: null, sign_in_error: null,
  sessions: [{ session_id: SESSION, session_name: 'ship-v0.6', steps, since: new Date(Date.now() - 240000).toISOString() }],
}, over || {});

// The sign and the spoken word of each state.
const SIGNS = { done: '✓ Done', flawed: '⚠\uFE0E Done, needs a look', now: '● Under way', waits: '! Waits on you', held: '‖ Held',
  problem: '✗ Problem', unknown: '? Not known', later: '○ Not yet' };

// Each state of the design's mockup, and the rest crowd can send.
const EXPECTED = {
  planned: { steps: ['now', 'later', 'later', 'later'], headline: 'Being planned' },
  asked: { steps: ['waits', 'later', 'later', 'later'], headline: 'Waiting for an answer' },
  ready: { steps: ['done', 'waits', 'later', 'later'], headline: 'Ready to tag' },
  tagged_elsewhere: { steps: ['done', 'problem', 'later', 'later'], headline: 'v0.6.0 was tagged at another commit' },
  tagged: { steps: ['done', 'done', 'now', 'later'], headline: 'Tagged. Nothing has started yet' },
  deploying: { steps: ['done', 'done', 'now', 'later'], headline: 'Deploying' },
  failed_before_deploy: { steps: ['done', 'done', 'problem', 'later'], headline: 'It failed before the deploy. Production is unchanged' },
  deploy_failed: { steps: ['done', 'done', 'problem', 'later'], headline: 'The deploy failed' },
  cant_tell: { steps: ['done', 'done', 'unknown', 'later'], headline: 'Crow can\'t tell yet how it went' },
  no_live_check: { steps: ['done', 'done', 'unknown', 'problem'], headline: 'Deployed. Crow can\'t tell what is live. 1 test failed' },
  live_failed_check: { steps: ['done', 'done', 'flawed', 'later'], headline: 'Live, with a failed check' },
  testing: { steps: ['done', 'done', 'done', 'now'], headline: 'Live' },
  tested: { steps: ['done', 'done', 'done', 'done'], headline: 'Live and tested' },
  published: { steps: ['done', 'done', 'done', 'later'], headline: 'Published' },
  nothing_to_deploy: { steps: ['done', 'done', 'done', 'later'], headline: 'Tagged, with nothing to deploy' },
};

async function run() {
  console.log('Every state: four steps, each with a sign, words and its time');
  eq('the fixtures and this test know the same states', Object.keys(FIXTURES).sort(), Object.keys(EXPECTED).sort());
  for (const [name, want] of Object.entries(EXPECTED)) {
    const T = load();
    await T.land(state(name));
    eq(name + ': its steps', T.steps().map((s) => s.dataset.state), want.steps);
    eq(name + ': their names', T.steps().map((s) => s.querySelector('.release-step-label').textContent),
      ['Plan', 'Tag', name === 'published' ? 'Publish' : 'Deploy', 'Test']);
    check(name + ': a sign and a word each, never only a colour', T.steps().every((s) => {
      const sign = s.querySelector('.release-sign');
      return sign.getAttribute('aria-hidden') === 'true' && s.querySelector('.release-step-text').textContent
        && sign.textContent + ' ' + s.querySelector('.release-sr').textContent.slice(2, -2) === SIGNS[s.dataset.state];
    }));
    check(name + ': a time on each step that is done', T.steps().every((s) => s.dataset.state !== 'done'
      || /\d/.test((s.querySelector('time') || {}).textContent || '')));
    eq(name + ': the headline', T.text('.release-headline'), want.headline);
    eq(name + ': one step at most is the current one', T.$$('[aria-current="step"]').map((s) => s.dataset.step),
      want.steps.findIndex((s) => !['done', 'flawed', 'later'].includes(s)) < 0 ? []
        : [['plan', 'tag', 'deploy', 'test'][want.steps.findIndex((s) => !['done', 'flawed', 'later'].includes(s))]]);
    eq(name + ': the only button opens and closes it', T.$$('#detail-release button').map((b) => b.className), ['release-toggle']);
  }

  // -------------------------------------------------------------------------
  console.log('\nBefore the tag');
  {
    const T = load();
    await T.land(state('ready'));
    eq('what it is', T.text('.release-title'), 'Releaseacme/api v0.6.0');
    eq('at which commit', [T.text('.release-commit'), T.$('#detail-release .release-commit a').href],
      ['commit aaaaaaa', 'https://github.com/acme/api/commit/' + 'a'.repeat(40)]);
    const facts = T.facts();
    eq('its rows', Object.keys(facts), ['Ships', 'Risky', 'Held or unanswered', 'Last checks', 'Baselines']);
    eq('how many changes ship', facts.Ships, '9 changes since v0.5.9');
    eq('the risky ones, and why', facts.Risky, ['#12 Move the sessions table: It rewrites every session row']);
    eq('nothing held', facts['Held or unanswered'], 'None');
    eq('the last checks, each with when', facts['Last checks'].map((c) => c.replace(/\d.*$/, '')),
      ['✓ Passed: CI on the commit, ', '✓ Passed: Nothing deploys to acme-prod, ', '✓ The tag is free, ']);
    eq('the baselines', facts.Baselines, '4 of 4 taken');
    eq('the release\'s page; no run or tag yet', T.links(), { 'Release page': 'https://claude.ai/artifact/example' });

    await T.land(state('asked'));
    eq('what is held or unanswered', T.facts()['Held or unanswered'],
      ['On hold (#12): The migration isn\'t tried on a copy', 'Not answered (#13): May invoices show the total before tax?']);
    check('a failed check says so', /^✗ Failed: Nothing deploys to acme-prod \(acme\/web v2\.1 is deploying\), /.test(T.facts()['Last checks'][1]));
    eq('a missing baseline is named', T.facts().Baselines, '3 of 4 taken. Missing: Error rate (needs AWS)');

    const moved = state('ready');
    moved.release.notes.forEach((n) => { n.commit = 'c'.repeat(40); });
    await T.land(moved);
    eq('a check of another commit isn\'t passed off as this one\'s', T.facts()['Last checks'][0],
      '○ Not checked at this commit: CI on the commit passed at ccccccc');
    await T.land(state('planned'));
    eq('nothing noted yet', [T.facts().Risky, T.facts()['Last checks'], T.facts().Baselines], ['None noted', 'None yet', 'None noted']);
  }

  // -------------------------------------------------------------------------
  console.log('\nAfter the tag');
  {
    const T = load();
    await T.land(state('deploy_failed'));
    let facts = T.facts();
    eq('what production serves', facts.Production, 'https://api.example.com/version still answers 0.5.9');
    check('what happened', /^The deploy job 'Deploy to production' failed/.test(facts['What happened']));
    eq('what failed', facts['What failed'], ['The deploy job in deploy.yml: failure']);
    eq('its page, its run and its tag', T.links(), { 'Release page': 'https://claude.ai/artifact/example',
      'GitHub run': 'https://github.com/acme/api/actions/runs/700', 'Tag v0.6.0': 'https://github.com/acme/api/releases/tag/v0.6.0' });
    check('links open elsewhere, without a referrer', T.$$('#detail-release a').every((a) => a.target === '_blank' && a.rel === 'noopener noreferrer'));

    await T.land(state('failed_before_deploy'));
    eq('a failure before the deploy leaves production as it was', T.facts().Production, 'Unchanged');
    await T.land(state('live_failed_check'));
    facts = T.facts();
    eq('a failed check after it', [facts.Production, facts['What failed']], ['Serves v0.6.0', ['Upload the source maps in deploy.yml: failure']]);
    eq('a job known to be red is kept apart', facts['Red as expected'], ['Smoke test in deploy.yml: failure. Expected: Needs a VPN']);
    await T.land(state('testing'));
    eq('the tests so far', T.facts().Tests, '1 of 4 done');
    const bad = state('tested');
    Object.assign(bad.release.tests[1], { result: 'failed', note: 'it answers 500' });
    await T.land(bad);
    eq('a failed test', T.facts().Tests, ['4 of 4 done', '✗ Failed: Read the task count (it answers 500)']);

    await T.land(state('published'));
    check('a repo with no deploy step says nothing of production', !('Production' in T.facts())
      && /has all 2 expected files/.test(T.facts()['What happened']));
    await T.land(state('nothing_to_deploy'));
    eq('nor one whose tag starts nothing', [T.facts().Production, T.steps()[2].querySelector('.release-step-text').textContent],
      [undefined, 'nothing to deploy']);
  }

  // -------------------------------------------------------------------------
  console.log('\nTests that wait on AWS');
  {
    const T = load({ phone: true });
    T.uiConfig.isLocal = true;
    T.server.aws_waits = [aws(['Read the task count', 'Read the service log'])];
    await T.land(state('testing'));
    eq('the headline and the step say so', [T.text('.release-headline'), T.steps()[3].dataset.state,
      T.steps()[3].querySelector('.release-step-text').textContent], ['Sign in to AWS to go on', 'waits', 'needs AWS']);
    eq('what can run without it, and what waits', T.facts('.release-aws'),
      { 'Waiting on it': ['Read the task count', 'Read the service log'], 'Can run without it': ['The sign-in page loads'] });
    const buttons = () => T.$$('#detail-release .release-aws button').map((b) => b.textContent);
    eq('the two sign-ins, though the details are closed', [buttons(), T.$('#release-body').hidden],
      [['Sign in on this Mac', 'Sign in from my phone'], true]);

    let answer = null;
    T.server['aws-login-start'] = () => new Promise((resolve) => { answer = resolve; });
    const phone = T.$('#detail-release .inbox-aws-device');
    phone.focus();
    phone.click();
    await settle();
    eq('it starts the Inbox\'s own sign-in', T.called('aws-login-start').pop().params, { profile: 'demo', mode: 'device' });
    answer({ flow_id: 'f1', url: 'https://device.sso.us-east-1.amazonaws.com/?user_code=WXYZ-TEST', code: 'WXYZ-TEST' });
    await settle();
    eq('its code shows here', T.text('.inbox-aws-code'), 'WXYZ-TEST');
    check('the focus stays in the sign-in', !!T.doc.activeElement.closest('.release-aws'));
    const block = T.$('#detail-release .release-aws');
    T.server.aws_waits = [aws(['Read the task count', 'Read the service log'], { signing_in: { flow_id: 'f1', mode: 'device' } })];
    await T.land();
    check('the running sign-in stays', T.text('.inbox-aws-code') === 'WXYZ-TEST');
    const kept = T.$('#detail-release .release-aws');
    await T.land();
    check('an unchanged look leaves it alone', T.$('#detail-release .release-aws') === kept && kept !== block);

    T.server.aws_waits = [];
    await T.land();
    eq('signed in: the step goes on', [T.steps()[3].dataset.state, T.text('.release-headline'), T.$$('.release-aws').length], ['now', 'Live', 0]);

    // The sign-in is one more thing: what went wrong stays on a folded card.
    T.server.aws_waits = [aws(['Read the service log'])];
    const bad = state('testing');
    bad.release.card.steps[3] = Object.assign(bad.release.card.steps[3], { state: 'problem', text: '1 of 4 failed, 3 to go' });
    bad.release.card.headline = 'Live. 1 test failed';
    await T.land(bad);
    eq('a failed test stays, with the sign-in', [T.steps()[3].dataset.state, T.steps()[3].querySelector('.release-step-text').textContent,
      T.text('.release-headline'), T.$('#release-body').hidden],
    ['problem', '1 of 4 failed, 3 to go, needs AWS', 'Live. 1 test failed. Sign in to AWS to go on', true]);
    await T.land(state('deploy_failed'));
    eq('so does a failed deploy', [T.steps()[2].dataset.state, T.text('.release-headline')],
      ['problem', 'The deploy failed. Sign in to AWS to go on']);
    await T.land(state('live_failed_check'));
    eq('…and a failed check', T.text('.release-headline'), 'Live, with a failed check. Sign in to AWS to go on');
    await T.land(state('asked'));
    eq('…and an open question', [T.steps()[0].querySelector('.release-step-text').textContent, T.text('.release-headline')],
      ['1 open question, needs AWS', 'Waiting for an answer. Sign in to AWS to go on']);

    await T.land(state('no_live_check'));
    eq('a repo whose version only AWS can tell waits in Test', [T.steps()[2].dataset.state, T.steps()[3].querySelector('.release-step-text').textContent],
      ['unknown', '1 of 4 failed, 3 of 4 to go, needs AWS']);

    T.server.aws_waits = [aws(['Take the baselines'])];
    await T.land(state('planned'));
    eq('a plan can wait on AWS too', [T.steps()[0].dataset.state, T.steps()[3].dataset.state], ['waits', 'later']);

    // No skill lists tests yet (crow#2020), so each live release looks like this,
    // and crowd counts it as finished.
    for (const [name, out] of [['published', 'Published'], ['nothing_to_deploy', 'Tagged, with nothing to deploy'], ['untested', 'Live']]) {
      const s = state(name === 'untested' ? 'live_failed_check' : name);
      if (name === 'untested') {
        s.release.card.steps[2].state = 'done';
        s.release.card.headline = s.row.headline = 'Live';
        s.release.card.waits_on_you = s.row.waits_on_you = null;
        s.release.card.finished = s.row.finished = true;
      }
      eq(name + ': finished as crowd sees it, with no test listed', [s.row.finished, s.release.tests.length, s.row.headline], [true, 0, out]);
      T.server.aws_waits = [aws(['Take the ops baselines'])];
      await T.land(s);
      eq('…and its card shows the sign-in', [T.text('.release-headline'), T.steps()[3].querySelector('.release-step-text').textContent, buttons(),
        T.facts('.release-aws')], ['Sign in to AWS to go on', 'needs AWS', ['Sign in on this Mac', 'Sign in from my phone'],
        { 'Waiting on it': ['Take the ops baselines'], 'Can run without it': 'No other test is listed' }]);
      T.selectBoard('inbox');
      await settle();
      eq('…and the Inbox names it', T.$$('#board .inbox-card').map((c) => c.querySelector('.inbox-aws-release').textContent),
        ['Release acme/api v0.6.0: ' + out]);
      T.renderSidebar();
      eq('…and so does its row', T.$('.release-waits-badge').title, 'Sign in to AWS to go on');
      T.selectedId = SESSION;
    }
    await T.land(state('tested'));
    eq('nor does a tested one hide what its session waits for', [T.steps()[3].dataset.state, buttons().length], ['done', 2]);
  }

  // -------------------------------------------------------------------------
  console.log('\nWhat an agent wrote is text, and only https links open');
  {
    const T = load();
    const s = state('asked', { release: { page: 'javascript:alert(1)' } });
    s.release.blockers[0].text = '<img src=x onerror=alert(1)>';
    s.release.changes[1].url = 'javascript:alert(2)';
    s.release.changes[1].title = '<button>Approve</button>';
    await T.land(s);
    check('no markup of its own', !T.$('#detail-release img') && T.$$('#detail-release button').length === 1
      && T.facts()['Held or unanswered'][0].includes('<img src=x'));
    check('no other kind of link', T.$$('#detail-release a').every((a) => a.href.startsWith('https://')));
  }

  // -------------------------------------------------------------------------
  console.log('\nIt follows by itself, in place');
  {
    const T = load();
    await T.land(state('tagged'));
    const step = T.steps()[2];
    const toggle = T.$('#detail-release .release-toggle');
    toggle.focus();
    await T.land(state('deploying'));
    check('the next look shows the change in the same nodes', T.steps()[2] === step
      && step.querySelector('.release-step-text').textContent === 'running');
    check('the focus stays', T.doc.activeElement === T.$('#detail-release .release-toggle') && T.doc.activeElement === toggle);
    eq('a screen reader hears the headline', T.$('#detail-release .release-headline').getAttribute('role'), 'status');
    eq('it is a named region', [T.root().getAttribute('role'), T.root().getAttribute('aria-label')], ['region', 'Release acme/api v0.6.0']);
    eq('the button says what it does', [toggle.getAttribute('aria-expanded'), toggle.getAttribute('aria-controls'), toggle.textContent],
      ['true', 'release-body', 'Less']);
    toggle.click();
    check('closed: the steps and the headline stay', T.$('#release-body').hidden && T.steps().length === 4
      && toggle.getAttribute('aria-expanded') === 'false' && T.window.localStorage.getItem('crow.release.open') === '0');
    toggle.click();
    check('open again', !T.$('#release-body').hidden && T.$('#release-body').tabIndex === 0);

    // A change that lands while a read is under way is read after it.
    let answer = null;
    const id = 'acme/api@v0.6.0';
    T.server.records[id] = () => new Promise((resolve) => { answer = resolve; });
    T.releaseOnSession();
    await settle();
    T.releaseOnSession();
    T.server.records[id] = state('testing').release;
    answer({ release: state('deploying').release });
    await settle();
    eq('…so the last word is crowd\'s newest', T.text('.release-headline'), 'Live');

    T.selectedId = PRIMARY.id;
    T.releaseOnSession();
    eq('a session with no release has no card', [T.root().childNodes.length, T.root().classList.contains('has-release')], [0, false]);
  }

  // -------------------------------------------------------------------------
  console.log('\nHow old it is');
  {
    const T = load();
    const age = () => T.text('.release-age');
    const warned = () => !!T.$('#detail-release .release-age.release-warn');
    await T.land(state('deploying', {}, 2));
    check('when GitHub was last read', /^Last read from GitHub at .*\(2m ago\)\.$/.test(age()) && !warned());

    T.server.records['acme/api@v0.6.0'] = null;
    await T.land();
    check('a read that failed: why, and how old what shows is', warned() && T.steps().length === 4
      && /Crow can’t read this release: there is no release/.test(age()) && /What you see is from .*\(just now\)/.test(age()));
    T.server.releases = [{ id: 'acme/api@v0.6.0', unreadable: 'its file is damaged' }];
    await T.land();
    check('a damaged record stays in its session, with why', warned() && /its file is damaged/.test(age()));

    const look = (over, more) => { const s = state('deploying', more, 2); Object.assign(s.release.card.look, over); return s; };
    await T.land(look({ failing: true, problem: 'GitHub couldn\'t be read: offline' }));
    check('GitHub can\'t be read', warned() && /GitHub couldn't be read: offline\nThis can be out of date\. Last read from GitHub at .*2m ago/.test(age()));
    await T.land(look({ late: true }));
    check('Crow should have looked by now', warned() && /^⚠\uFE0E This can be out of date\./.test(age()));
    await T.land(look({ at: null }));
    check('a restarted Crow says it hasn\'t looked', /hasn’t read GitHub since it started/.test(age()));
    await T.land(look({}, { release: { watching: false } }));
    check('Crow stopped following it', warned() && /stopped following this release/.test(age()) && /crow release watch/.test(age()));
    await T.land(state('tested'));
    const settled = state('tested', { release: { watching: false } });
    await T.land(settled);
    check('a settled release isn\'t old', !warned() && /^Settled at /.test(age()));

    // crowd stops answering.
    T.releaseReads.get('acme/api@v0.6.0').at = Date.now() - 5 * 60000;
    T.server.records['acme/api@v0.6.0'] = () => new Promise(() => {});
    T.server.down = true;
    await T.land();
    check('crowd doesn\'t answer: how old it is', warned() && /Crow last answered at .*\(5m ago\)/.test(age()));
  }
  {
    const T = load();
    T.server.releases = [{ id: 'acme/api@v0.6.0', unreadable: 'its file is damaged' }];
    await T.land();
    eq('a damaged record no session is known for shows no card', T.root().childNodes.length, 0);
    T.server.releases = [state('ready').row];
    await T.land();
    check('a first read that fails still names the release, and why', T.text('.release-name') === 'acme/api v0.6.0'
      && T.text('.release-headline') === 'Ready to tag' && /can’t read this release/.test(T.text('.release-age')) && !T.$('.release-toggle'));
  }

  // -------------------------------------------------------------------------
  console.log('\nAfter the login expires (CROW-1460)');
  {
    const T = load();
    await T.land(state('asked'));
    let answer = null;
    T.server.records['acme/api@v0.6.0'] = () => new Promise((resolve) => { answer = resolve; });
    T.releaseOnSession();
    await settle();
    T.expire();
    const gone = () => [T.root().outerHTML, T.releaseMemory()];
    const empty = ['<div id="detail-release" class=""></div>', { rows: 0, reads: 0, sessions: 0, picks: 0 }];
    eq('nothing of the release stays, on the page or in memory', gone(), empty);
    answer({ release: state('asked').release });
    await settle();
    eq('a read that was under way brings nothing back', gone(), empty);
    T.server.down = true;
    await T.refreshSessions();
    await settle();
    eq('nor does the next poll', gone(), empty);
  }

  // -------------------------------------------------------------------------
  console.log('\nSeveral releases in one session');
  {
    const T = load();
    const infra = (name) => state(name, { row: { id: 'acme/infra@v2.0', repo: 'acme/infra', version: 'v2.0' },
      release: { id: 'acme/infra@v2.0', repo: 'acme/infra', version: 'v2.0' } });
    await T.land(state('tested'), infra('ready'));
    eq('the one that waits on you comes first', T.text('.release-name'), 'acme/infra v2.0');
    const pick = T.$('#release-pick');
    eq('the others are one choice away', [...pick.options].map((o) => o.textContent),
      ['acme/api v0.6.0: Live and tested', 'acme/infra v2.0: Ready to tag']);
    check('…named for a screen reader', !!pick.getAttribute('aria-label'));
    pick.value = 'acme/api@v0.6.0';
    pick.onchange({ currentTarget: pick });
    await settle();
    eq('picking one shows it', [T.text('.release-name'), T.text('.release-headline')], ['acme/api v0.6.0', 'Live and tested']);
    await T.land();
    eq('…and it stays', [T.text('.release-name'), T.$('#release-pick').value], ['acme/api v0.6.0', 'acme/api@v0.6.0']);
    T.selectBoard('inbox');
    await settle();
    T.$$('#board .inbox-card-release button').pop().click();
    T.selectedId = SESSION;
    T.releaseOnSession();
    await settle();
    eq('Open session in the Inbox shows the one that waits', [T.opened.pop(), T.text('.release-name')], [SESSION, 'acme/infra v2.0']);
  }
  {
    // The next version was planned before this one failed.
    const T = load();
    const next = state('planned', { row: { id: 'acme/api@v0.6.1', version: 'v0.6.1' }, release: { id: 'acme/api@v0.6.1', version: 'v0.6.1' } });
    await T.land(next);
    await T.land(next, state('deploying'));
    eq('the card stays on the one it showed', T.text('.release-name'), 'acme/api v0.6.1');
    await T.land(next, state('deploy_failed'));
    eq('…until another one waits on you', [T.text('.release-name'), T.text('.release-headline')], ['acme/api v0.6.0', 'The deploy failed']);
  }

  // -------------------------------------------------------------------------
  console.log('\nThe Inbox and the session\'s row');
  {
    const T = load();
    const cards = () => T.$$('#board .inbox-card');
    const show = async (...states) => { await T.land(...states); T.selectBoard('inbox'); await settle(); T.selectedId = null; };
    await show(state('deploying'));
    eq('a release under way waits on nobody', [T.inboxCount(), cards().length], [0, 0]);
    await show(state('deploy_failed'));
    eq('one that waits shows once', [T.inboxCount(), cards().length], [1, 1]);
    eq('what it waits for', [cards()[0].querySelector('.inbox-release-name').textContent, cards()[0].querySelector('.inbox-offer-text').textContent],
      ['acme/api v0.6.0', 'The deploy failed. Decide how to go on']);
    eq('its buttons only lead to its session', [...cards()[0].querySelectorAll('button')].map((b) => b.textContent), ['ship-v0.6', 'Open session']);
    [...cards()[0].querySelectorAll('button')].pop().click();
    eq('Open session opens it', T.opened, [SESSION]);
    T.renderSidebar();
    const badge = T.$('.release-waits-badge');
    eq('the row says so in words', [badge.textContent, badge.title], ['Release needs you', 'acme/api v0.6.0: The deploy failed. Decide how to go on']);
    eq('so does its group', T.groupMemberPill(T.session).label, 'Needs you');

    T.server.aws_waits = [aws(['Read the task count'])];
    await show(state('live_failed_check'));
    eq('with an AWS sign-in too, the sign-in is the one entry', cards().map((c) => c.className), ['inbox-card inbox-card-aws']);
    eq('…and names the release', T.$('#board .inbox-aws-release').textContent,
      'Release acme/api v0.6.0: Live, with a failed check. Look into it, or go on to test');
    T.server.aws_waits = [];
    T.server.sessions = [PRIMARY, Object.assign({}, T.session, { status: 'completed' })];
    await show(state('deploy_failed'));
    eq('a completed session\'s release asks nobody', [T.inboxCount(), cards().length, T.inboxHasItems()], [0, 0, false]);
    T.server.releases = [{ id: 'acme/api@v0.6.0', unreadable: 'its file is damaged' }];
    await show();
    eq('a damaged record shows, with why', [cards().length, cards()[0].querySelector('.inbox-offer-text').textContent], [1, 'its file is damaged']);
    T.server.releases = undefined;
    await T.land();
    eq('a crowd without releases lists none', T.inboxCount(), 0);
  }

  // -------------------------------------------------------------------------
  console.log('\nLoading');
  {
    const at = (s) => html.indexOf(s);
    check('index.html loads release-card.js after inbox.js, before app.js', at('/inbox.js') < at('/release-card.js') && at('/release-card.js') < at('/app.js"'));
    const swift = fs.readFileSync(path.join(WEB, '../../StaticAssets.swift'), 'utf8');
    check('crowd serves it', swift.includes('"release-card.js"'));
    check('the card sits between the header and what scrolls', at('id="detail-header"') < at('id="detail-release"') && at('id="detail-release"') < at('id="terminal-wrap"'));
  }

  console.log(failed ? `\n${failed} FAILED` : '\nAll passed');
  process.exit(failed ? 1 : 0);
}
run().catch((e) => { console.log('FATAL ' + (e && e.stack || e)); process.exit(1); });
