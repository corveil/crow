const crypto = require('crypto');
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
//   - one Inbox entry per waiting release, and the row that asks. The session's
//     `needs_you` is made here as crowd's `SessionNeeds` makes it;
//   - a release that others wait for whose session is gone (crow#2019): the
//     Inbox leads to the Manager, and its card is answered there.
//   - with the trial release.approvals on (crow#2018, release-approve.js): what
//     each dialog lists, that Enter doesn't tag, what is sent back, a refusal
//     and a second click, the countdown and its Cancel, the locks, holding and
//     stopping, and nothing of it with the trial off;
//   - after a failure (crow#2019): running it again, cancelling, the commands of
//     a roll-back, choosing how to go on, and closing without tests;
//   - the checks that wait for a date (crow#2021): where each stands, what the
//     operator answers, and the card and the Inbox once the session is gone.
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
  releaseMemory: () => ({ rows: releaseRows.length, reads: releaseReads.size, sessions: releaseSessionOf.size, picks: releasePicks.size,
    acts: releaseActs.size }),
  releaseTick: () => releaseTick(),
  inboxCount: () => inboxCount(),
  needsYou: (s) => needsYou(s),
  groupMemberPill: (s) => groupMemberPill(s),
  stub(opened) {
    refreshLive = async function () {};
    refreshArtifacts = async function () {};
    detectSessionSounds = function () {};
    persistSidebarCache = function () {};
    selectSession = function (id) { opened.push(id); };
  },
  setRpc(fn) { rpc = fn; },
  reconnect() { rpcState.ready = null; },
  held: () => (rpcState.ws ? rpcState.ws.heldReplies.size : 0),
  pickRelease: (id) => pickRelease(id),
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

// What crowd adds to a session's row for its newest release that waits on you.
// One that others wait for, or with a later check that needs you, asks when its
// session is over too, and with the primary Manager when that is gone.
function needing(s, releases, sessions) {
  const same = (a, b) => a.toLowerCase() === b.toLowerCase();
  const open = s.status !== 'completed' && s.status !== 'archived';
  const row = (releases || []).find((r) => {
    const outlives = r.holds_lane || r.later_waits;
    if (!r.waits_on_you || !(open || outlives)) return false;
    const own = r.session_id && (sessions || [s]).find((o) => same(o.id, r.session_id));
    return own ? same(own.id, s.id) : !!outlives && s.id === PRIMARY.id;
  });
  return Object.assign({}, s, { needs_you: row
    ? [{ kind: 'release', message: row.repo + ' ' + row.version + ': ' + row.waits_on_you.text, since: row.waits_on_you.since }] : [] });
}

// A /rpc socket with crowd behind it: it runs every read, and says `unchanged`
// when the reply has the digest that came with the call, for the methods in
// `digests` (RPCReplyDigest.swift). `sent` has what went over the wire.
function fakeCrowd(crowd, sockets) {
  const ws = { readyState: 1, sent: [], close() { ws.onclose && ws.onclose({ code: 1006 }); },
    async send(text) {
      const { id, method, params } = JSON.parse(text);
      let msg;
      try {
        const result = JSON.parse(JSON.stringify(await crowd.answer(method, params)));
        msg = { result };
        if (crowd.digests.includes(method) && 'if_digest' in params) {
          msg.digest = crypto.createHash('sha256').update(JSON.stringify(result)).digest('hex').slice(0, 32);
          if (msg.digest === params.if_digest) Object.assign(msg, { unchanged: true, result: {} });
        }
      } catch (e) { msg = { error: { code: -32602, message: e.message } }; }
      ws.sent.push({ method, release: params.release, unchanged: !!msg.unchanged, error: !!msg.error });
      if (ws.onmessage) ws.onmessage({ data: JSON.stringify({ jsonrpc: '2.0', id, ...msg }) });
    } };
  Object.defineProperty(ws, 'onopen', { set(open) { open(); } });
  sockets.push(ws);
  return ws;
}

function load(options = {}) {
  const dom = new JSDOM(`<!doctype html><html>${BODY}</html>`,
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  const sockets = [];
  window.WebSocket = function (url) {
    if (options.crowd && /\/rpc$/.test(url)) return fakeCrowd(options.crowd, sockets);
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
  const answer = async (method, params) => {
    T.calls.push({ method, params });
    if (method === 'list-sessions') {
      if (T.server.down) throw new Error('the connection is closed');
      return { sessions: T.server.sessions.map((s) => needing(s, T.server.releases, T.server.sessions)), flags: {}, releases: T.server.releases, aws_waits: T.server.aws_waits };
    }
    if (method === 'release-get') {
      const record = T.server.records[params.release];
      if (typeof record === 'function') return record();
      if (!record) throw new Error('there is no release ' + params.release);
      return { release: record };
    }
    if (typeof T.server[method] === 'function') return T.server[method](params);
    return {};
  };
  // With `crowd`, the client's own rpc.js talks to a socket that answers so.
  if (options.crowd) Object.assign(options.crowd, { answer }); else T.setRpc(answer);
  T.sockets = sockets;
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
  eq('the fixtures and this test know the same states', Object.keys(FIXTURES).filter((k) => !k.startsWith('approve_')).sort(),
    Object.keys(EXPECTED).sort());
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
    // Just after midnight these are from yesterday, and read "Dec 31, 11:58 PM".
    eq('the last checks, each with when', facts['Last checks'].map((c) => c.replace(/, .*\d\d:\d\d.*$/, ', ')),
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
      eq('…and Needs you has the sign-in, once', [T.inboxCount(), T.$$('.needs-item').length, T.$('.need-badge[data-need="release"]')], [1, 1, null]);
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
  console.log('\nRead over /rpc, where crowd sends a release again only when it changed');
  const API = 'acme/api@v0.6.0';
  const BOARDS = ['list-sessions', 'list-sessions-live', 'list-tickets', 'list-reviews', 'version-update-get'];
  const reads = (T) => T.sockets.flatMap((s) => s.sent).filter((m) => m.method === 'release-get')
    .map((m) => (m.error ? 'error' : m.unchanged ? 'unchanged' : 'whole'));
  const age = (T) => T.text('.release-age');
  {
    const T = load({ crowd: { digests: [...BOARDS, 'release-get'] } });
    const at = state('approve_tag');
    await T.land(at);
    await T.land();
    await T.land();
    eq('it is asked each time, and sent once', reads(T), ['whole', 'unchanged', 'unchanged']);
    check('an unchanged one still shows, and counts as read just now', T.text('.release-headline') === 'Ready to tag'
      && !!T.$('[data-offer^="tag"]:not([disabled])') && Date.now() - T.releaseReads.get(API).at < 5000);

    // Each of these lands right after an unchanged read, with the row as it was.
    await T.land(Object.assign(state('approve_locked'), { row: at.row }));
    check('a tag that is locked now can\'t be pressed', T.$('[data-offer^="tag"]').disabled && /isn't tried on a copy/.test(T.text('.release-locks')));
    await T.land();
    await T.land(Object.assign(state('approve_stopped'), { row: at.row }));
    check('a stop shows at once', /^Stopped by Sam Doe/.test(T.text('.release-approvals .release-note')) && !T.$('[data-offer^="tag"]'));
    await T.land();
    await T.land(Object.assign(state('no_live_check'), { row: at.row }));
    check('so does a test that failed', /^✗ Failed: /.test(T.facts().Tests[1]));
    await T.land();
    eq('…and only those were sent', reads(T).slice(3), ['whole', 'unchanged', 'whole', 'unchanged', 'whole', 'unchanged']);

    const good = T.server.records[API];
    T.server.records[API] = () => { throw new Error('its file is damaged'); };
    await T.land();
    check('a read that fails says so, over what is held', /^⚠\uFE0E Crow can’t read this release: its file is damaged/.test(age(T)));
    await T.land();
    check('…for as long as it does', /its file is damaged/.test(age(T)));
    T.server.records[API] = good;
    await T.land();
    check('…and stops once it can be read', reads(T).slice(-3).join() === 'error,error,unchanged' && !/damaged/.test(T.root().textContent));

    // The link drops, and the release changes meanwhile.
    T.sockets[0].close();
    await settle();
    T.reconnect();
    await T.land(state('approve_deploy_failed'));
    eq('after a reconnect it is read whole', [T.sockets.length, T.sockets[1].sent.filter((m) => m.method === 'release-get').map((m) => m.unchanged),
      T.text('.release-headline')], [2, [false], 'The deploy failed']);
  }
  {
    // Two releases, one at a time.
    const T = load({ crowd: { digests: [...BOARDS, 'release-get'] } });
    const two = { row: { id: 'acme/infra@v2.0', repo: 'acme/infra', version: 'v2.0' }, release: { id: 'acme/infra@v2.0', repo: 'acme/infra', version: 'v2.0' } };
    const other = state('deploying', two);
    await T.land(state('tested'), other);
    const shows = async (id) => { T.pickRelease(id); await settle(); return [T.text('.release-name'), T.text('.release-headline')]; };
    eq('one', await shows(API), ['acme/api v0.6.0', 'Live and tested']);
    eq('the other', await shows(other.row.id), ['acme/infra v2.0', 'Deploying']);
    eq('the first again, from what is held', [await shows(API), reads(T).pop()], [['acme/api v0.6.0', 'Live and tested'], 'unchanged']);
    T.server.records[other.row.id] = state('deploy_failed', two).release;
    eq('one that changed while the other showed', [await shows(other.row.id), reads(T).pop()], [['acme/infra v2.0', 'The deploy failed'], 'whole']);

    check('something is held', T.held() > 0);
    T.expire();
    eq('the login expires: nothing stays, in rpc.js either', [T.held(), T.releaseMemory().reads, T.root().childNodes.length], [0, 0, 0]);
  }
  for (const [what, digests] of [['knows no digest at all', []], ['has none for a release', BOARDS]]) {
    const T = load({ crowd: { digests } });
    await T.land(state('ready'));
    await T.land();
    await T.land(state('deploying'));
    eq('a crowd that ' + what + ' sends it whole each time', [reads(T), T.text('.release-headline')], [['whole', 'whole', 'whole'], 'Deploying']);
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
    const empty = ['<div id="detail-release" class=""></div>', { rows: 0, reads: 0, sessions: 0, picks: 0, acts: 0 }];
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
    const badge = T.$('.need-badge[data-need="release"]');
    eq('the row says so in words', [badge.textContent, badge.title], ['Release needs you', 'acme/api v0.6.0: The deploy failed. Decide how to go on']);
    eq('so does its group', T.groupMemberPill(needing(T.session, T.server.releases)).label, 'Needs you');

    T.server.aws_waits = [aws(['Read the task count'])];
    await show(state('live_failed_check'));
    eq('with an AWS sign-in too, the sign-in is the one entry', cards().map((c) => c.className), ['inbox-card inbox-card-aws']);
    eq('…and names the release', T.$('#board .inbox-aws-release').textContent,
      'Release acme/api v0.6.0: Live, with a failed check. Look into it, or go on to test');
    T.server.aws_waits = [];
    T.server.sessions = [PRIMARY, Object.assign({}, T.session, { status: 'completed' })];
    await show(state('deploy_failed'));
    eq('a completed session\'s release asks nobody', [T.inboxCount(), cards().length, T.needsYou(T.server.sessions[1])], [0, 0, false]);

    // Unless other releases wait for it: only its card frees them (crow#2019).
    const held = () => state('approve_deploy_failed');
    const cardOf = async (id) => { T.selectedId = id; T.releaseOnSession(); await settle(); return T.text('.release-headline'); };
    await show(held());
    eq('…but one that others wait for asks all the same', [T.inboxCount(), cards().length], [1, 1]);
    eq('…in its own session', [await cardOf(SESSION), await cardOf(PRIMARY.id), T.$('.release-orphan')], ['The deploy failed', undefined, null]);
    for (const [what, gone, why] of [['was deleted', held(), 'Its session is gone'],
      ['never was', state('approve_deploy_failed', { row: { session_id: null }, release: { session: null } }), 'It has no session']]) {
      const U = load();
      U.server.sessions = [PRIMARY];
      await U.land(gone);
      U.selectBoard('inbox');
      await settle();
      const entry = U.$$('#board .inbox-card');
      eq('its session ' + what + ': it is in the Inbox, with the Manager', [entry.length, entry[0].querySelector('.inbox-session').textContent],
        [1, 'Manager']);
      [...entry[0].querySelectorAll('button')].pop().click();
      eq('…which opens there', U.opened, [PRIMARY.id]);
      U.selectedId = PRIMARY.id;
      U.releaseOnSession();
      await settle();
      eq('…with its card, and why', [U.text('.release-name'), U.text('.release-headline'), U.text('.release-orphan').split(',')[0]],
        ['acme/api v0.6.0', 'The deploy failed', why]);
      U.server['release-choose'] = () => ({ chosen: true, refused: null, release: gone.release });
      U.$('[data-offer^="next_version"]').click();
      await settle();
      check('…and says nothing of telling a session', !U.$('.modal-dialog-backdrop').textContent.includes('session is told'));
      U.$('.modal-dialog-backdrop .text-prompt-btn.primary').click();
      await settle();
      eq('…where it is answered', U.called('release-choose').map((c) => c.params.release), ['acme/api@v0.6.0']);
      // Nobody waits any more.
      U.server.releases = [];
      await U.land();
      eq('…and then it is gone from there', [U.text('.release-headline'), U.inboxCount()], [undefined, 0]);
    }
    {
      const U = load();
      await U.land(held());
      U.server.sessions = [PRIMARY];
      U.selectedId = PRIMARY.id;
      await U.land();
      eq('a session deleted while the page is open hands its card over', U.text('.release-headline'), 'The deploy failed');
      await U.land(state('approve_in_test'));
      eq('a release nobody waits for doesn\'t move', U.text('.release-headline'), undefined);
    }
    T.selectedId = null;
    T.server.releases = [{ id: 'acme/api@v0.6.0', unreadable: 'its file is damaged' }];
    await show();
    T.renderSidebar();
    eq('a damaged record has its own row under Needs you', [T.inboxCount(), T.$$('.needs-item').map((r) => r.textContent)], [1, ['Releaseacme/api@v0.6.0 can\u2019t be read']]);
    eq('a damaged record shows, with why', [cards().length, cards()[0].querySelector('.inbox-offer-text').textContent], [1, 'its file is damaged']);
    T.server.releases = undefined;
    await T.land();
    eq('a crowd without releases lists none', T.inboxCount(), 0);
  }

  // -------------------------------------------------------------------------
  console.log('\nApproving (crow#2018)');
  const ID = 'acme/api@v0.6.0';
  const labels = (T) => T.$$('#detail-release .release-approvals button').map((b) => b.textContent + (b.disabled ? ' (off)' : ''));
  const dialog = (T) => T.$('.modal-dialog-backdrop');
  const listed = (T) => [...dialog(T).querySelectorAll('.release-dialog-items li')].map((li) => li.textContent);
  const press = async (T, sel) => { const b = T.$(sel); b.focus(); b.click(); await settle(); };
  const answerDialog = async (T, ok) => { dialog(T).querySelector('.text-prompt-btn' + (ok ? '.primary' : ':not(.primary)')).click(); await settle(); };
  const key = (T, name) => T.doc.activeElement.dispatchEvent(new T.window.KeyboardEvent('keydown', { key: name, bubbles: true, cancelable: true }));
  {
    const want = {
      approve_start: [['Approve the recipe…', 'Approve 2 checks…', 'Tag and deploy… (off)', 'Hold…', 'Stop…'], 'Waiting for your approval'],
      approve_locked: [['End hold', 'Tag and deploy… (off)', 'Hold…', 'Stop…'], 'On hold'],
      approve_tag: [['Tag and deploy…', 'Hold…', 'Stop…'], 'Ready to tag'],
      approve_counting: [['Cancel', 'Hold…', 'Stop…'], 'Approved. Tagging in a few seconds'],
      approve_stopped: [['Take back the stop'], 'Stopped'],
      approve_tests: [['Approve 2 tests…', 'File 1 finding…', 'Close without testing…'], 'Live'],
      approve_outside: [['Approve the recipe…', 'Approve 1 check…', 'Close without testing… (off)'], 'Tagged. Nothing has started yet'],
      approve_waiting: [['Tag and deploy… (off)', 'Hold…', 'Stop…'], 'Waiting for acme/api@v0.5.10'],
      approve_quiet: [['Keep it', 'Tag and deploy…', 'Hold…', 'Stop…'], 'Ready to tag'],
      approve_deploying: [['Cancel the run…', 'Close without testing… (off)'], 'Deploying'],
      approve_failed_before_deploy: [['Run again…', 'Fix it in the next version…'], 'It failed before the deploy. Production is unchanged'],
      approve_deploy_failed: [['Run again…', 'Fix it in the next version…', 'Roll back…'], 'The deploy failed'],
      approve_rollback: [['Run again…', 'Roll back…', 'Fix it in the next version…'], 'The deploy failed'],
      approve_failed_check: [['Look into it', 'Go on to Test'], 'Live, with a failed check'],
      approve_cant_tell: [['Keep waiting', 'Close without testing…'], 'Crow can\'t tell yet how it went'],
      approve_in_test: [['Approve 1 check…', 'Close without testing…'], 'Live'],
      approve_closed: [[], 'Closed without testing. 1 test object to clean up'],
      approve_later: [['I’ve seen it', 'It passed', 'It failed…', 'Skip it…', 'Close without testing…'], 'Live. 1 later check failed'],
      approve_tested: [[], 'Live and tested. Closed'],
    };
    eq('every state with approvals is checked', Object.keys(FIXTURES).filter((k) => k.startsWith('approve_')).sort(), Object.keys(want).sort());
    for (const [name, [buttons, headline]] of Object.entries(want)) {
      const T = load({ phone: true });
      await T.land(state(name));
      eq(name + ': its buttons, on a folded card', [labels(T), T.$('#release-body').hidden], [buttons, true]);
      eq(name + ': its headline', T.text('.release-headline'), headline);
    }
  }
  {
    const T = load();
    await T.land(state('approve_start'));
    eq('why the tag is locked', T.$$('#release-locks li').map((l) => l.textContent), ['The recipe isn\'t approved', 'No checks yet']);
    eq('…is read with its button', T.$('[data-offer="tag-1"]').getAttribute('aria-describedby'), 'release-locks');
    await press(T, '[data-offer="reads-1"]');
    eq('its dialog lists every check', listed(T), ['Read https://api.example.com/version', 'The new version answers: Reads /version']);
    eq('nothing is sent yet', T.called('release-approve').length, 0);
    await answerDialog(T, false);
    eq('Cancel sends nothing, and the focus is back', [T.called('release-approve').length, T.doc.activeElement.dataset.offer], [0, 'reads-1']);

    let answer = null;
    T.server['release-approve'] = () => new Promise((resolve) => { answer = resolve; });
    await press(T, '[data-offer="reads-1"]');
    const offer = T.server.records[ID].card.approvals.offers.find((o) => o.id === 'reads-1');
    // The list changes while the dialog is open: what it showed is what goes.
    const showed = copy(offer.shown);
    const next = state('approve_start');
    next.release.card.approvals.offers.find((o) => o.id === 'reads-1').shown.items.push('Read the logs');
    await T.land(next);
    await answerDialog(T, true);
    eq('it sends what the dialog showed', T.called('release-approve').pop().params, { release: ID, id: 'reads-1', shown: showed });
    check('no button works while it is under way', T.$$('#detail-release .release-approvals button').every((b) => b.disabled)
      && !!T.doc.activeElement.closest('.release-approvals'));
    answer({ approved: false, already: false, refused: 'Something changed since the card showed it, so nothing was approved',
      difference: ['New step: Read the logs'], approval: null, release: next.release });
    await settle();
    eq('a refusal shows the difference', [T.$('.release-refused').getAttribute('role'), T.text('.release-refused > div'),
      T.$$('.release-refused li').map((l) => l.textContent)],
    ['alert', 'Something changed since the card showed it, so nothing was approved.', ['New step: Read the logs']]);
    check('…and the card as it is now', !T.$('[data-offer="reads-1"]').disabled);

    T.server['release-approve'] = () => ({ approved: false, already: true, refused: null, difference: [],
      approval: { id: 'reads-1', by: 'Sam Doe', at: new Date().toISOString(), state: 'In force', items: [] }, release: next.release });
    await press(T, '[data-offer="reads-1"]');
    await answerDialog(T, true);
    check('a second click shows the first one\'s state', /^This was approved already, by Sam Doe at .*\. In force\.$/.test(T.text('.release-refused')));

    T.server['release-approve'] = () => { throw new Error('the connection is closed'); };
    const reads = T.called('release-get').length;
    await press(T, '[data-offer="reads-1"]');
    await answerDialog(T, true);
    check('a lost reply says so, and the card is read again', /connection is closed/.test(T.text('.release-refused'))
      && T.called('release-get').length > reads);
  }
  {
    const T = load();
    await T.land(state('approve_tag'));
    await press(T, '[data-offer="tag-1"]');
    const facts = Object.fromEntries([...dialog(T).querySelectorAll('.release-fact')].map((f) => [f.querySelector('dt').textContent, f.querySelector('dd').textContent]));
    eq('the tag\'s dialog: the repo, the version and the whole commit', [facts.Repo, facts.Version, facts.Commit],
      ['acme/api', 'v0.6.0', 'a'.repeat(40)]);
    check('…and what the tag starts', listed(T).some((l) => /^The tag starts deploy\.yml: /.test(l)) && /10 seconds/.test(dialog(T).textContent));
    eq('it is a named dialog that opens on Cancel', [dialog(T).querySelector('[role="dialog"]').getAttribute('aria-label'), T.doc.activeElement.textContent],
      ['Tag acme/api v0.6.0?', 'Cancel']);
    key(T, 'Enter');
    await settle();
    check('Enter alone tags nothing', !!dialog(T) && T.called('release-approve').length === 0);
    key(T, 'Escape');
    await settle();
    check('Escape closes it', !dialog(T) && T.called('release-approve').length === 0);
    T.server['release-approve'] = () => ({ approved: true, already: false, refused: null, difference: [], release: state('approve_counting').release });
    T.server.records[ID] = state('approve_counting', {}, 0).release;
    await press(T, '[data-offer="tag-1"]');
    await answerDialog(T, true);
    eq('it sends one approval', T.called('release-approve').map((c) => c.params.id), ['tag-1']);
    check('and the countdown shows at once', /^Crow tags v0\.6\.0 in \d+ seconds\.$/.test(T.text('.release-countdown-text')));
  }
  {
    const T = load();
    await T.land(state('approve_counting'));
    eq('the seconds are crowd\'s', T.text('.release-countdown-text'), 'Crow tags v0.6.0 in 7 seconds.');
    const cancel = T.$('.release-cancel');
    cancel.focus();
    T.releaseReads.get(ID).at -= 5000;
    T.releaseTick();
    eq('they go down here', T.text('.release-countdown-text'), 'Crow tags v0.6.0 in 2 seconds.');
    check('…without moving the focus', T.doc.activeElement === cancel && T.$('.release-countdown-text').getAttribute('role') === 'timer');
    await T.land();
    check('a new look keeps the focus on Cancel', T.doc.activeElement.classList.contains('release-cancel'));
    T.releaseReads.get(ID).at -= 9000;
    const reads = T.called('release-get').length;
    T.releaseTick();
    await settle();
    check('at the end it asks how it went', T.called('release-get').length > reads);
    T.server['release-tag-cancel'] = () => ({ cancelled: true, refused: null, release: state('approve_tag').release });
    T.server.records[ID] = state('approve_tag').release;
    await press(T, '.release-cancel');
    eq('Cancel names the approval', T.called('release-tag-cancel').pop().params, { release: ID, id: 'tag-1' });
    check('and nothing counts any more', !T.$('.release-countdown') && !T.$('.release-refused'));
    T.server['release-tag-cancel'] = () => ({ cancelled: false, refused: 'Too late to cancel: the push had started', release: state('approve_counting').release });
    await T.land(state('approve_counting'));
    await press(T, '.release-cancel');
    eq('too late says so', T.text('.release-refused'), 'Too late to cancel: the push had started.');
    check('leaving the page calls nothing', T.called('release-tag-cancel').length === 2 && T.called('release-stop').length === 0);
  }
  {
    const T = load();
    await T.land(state('approve_locked'));
    eq('a failed check and a hold lock the tag', T.$$('#release-locks li').map((l) => l.textContent),
      ['A check failed: Nothing deploys to acme-prod', 'On hold (#12): The migration isn\'t tried on a copyEnd hold']);
    await press(T, '.release-end-hold');
    eq('a hold can be ended here', T.called('release-clear').pop().params, { release: ID, id: 'h1' });

    await press(T, '.release-hold-btn');
    const change = T.$('#release-hold-change'), reason = T.$('#release-hold-reason');
    eq('a hold names a change or the whole release', [change.options.length, change.options[0].textContent, T.doc.activeElement.id],
      [10, 'The whole release', 'release-hold-reason']);
    await answerDialog(T, true);
    check('without a reason nothing is held', T.called('release-hold').length === 0 && /say why/.test(T.text('.release-refused')));
    await press(T, '.release-hold-btn');
    T.$('#release-hold-change').value = '#13';
    T.$('#release-hold-reason').value = ' Wait for legal ';
    await answerDialog(T, true);
    eq('the hold goes as typed', T.called('release-hold').pop().params, { release: ID, reason: 'Wait for legal', change: '#13' });

    await press(T, '.release-stop-btn');
    key(T, 'Enter');
    await settle();
    eq('Enter alone doesn\'t stop it', T.called('release-stop').length, 0);
    await answerDialog(T, true);
    eq('Stop asks first', T.called('release-stop').pop().params, { release: ID, stopped: true });
    await T.land(state('approve_stopped'));
    check('who stopped it', /^Stopped by Sam Doe, /.test(T.text('.release-note')));
    await press(T, '.release-unstop');
    eq('and it can be taken back', T.called('release-stop').pop().params, { release: ID, stopped: false });
  }
  {
    const T = load();
    await T.land(state('approve_tests'));
    await press(T, '[data-offer="tests-1"]');
    eq('a test says what it changes', listed(T), ['Buy a plan: Buys the cheapest plan with the test card [writes data, spends money]',
      'Invite someone: Mails an invitation to the test inbox [writes data, reaches people]']);
    await answerDialog(T, false);
    const facts = T.facts();
    // As above: a date comes before the time just after midnight.
    eq('what was approved, by whom and when', facts.Approved.map((a) => a.replace(/, .*?\d\d:\d\d.*?\. /, '. ')),
      ['The recipe: Sam Doe. In force', 'Checks that only read (1): Sam Doe. In force', 'The tag: Sam Doe. Used: the tag was pushed']);
    eq('what was found', facts.Found, ['○ Not filed: The total is off by a cent (File it in acme/web)']);
    eq('what ran without an approval', facts['Not approved'], ['Ran without your approval: The new version answers']);
    await T.land(state('approve_closed'));
    eq('closed: why, what moved, and what is still in production', [/^By Sam Doe, .*: The next one is due today$/.test(T.facts().Closed),
      T.facts()['Tests that moved'], T.facts()['Left in production']],
    [true, ['The new version answers → acme/api@v0.6.1'], ['○ Test customer 42: Delete it in the admin page']]);
    await T.land(state('approve_outside'));
    eq('a tag from elsewhere', T.text('.release-note'), 'Tagged outside this card');
  }
  {
    // crow#2019: going on after a failure.
    const T = load();
    await T.land(state('approve_rollback'));
    await press(T, '[data-offer="rollback-1"]');
    eq('a roll-back lists its commands to the letter', [...dialog(T).querySelectorAll('.release-commands code')].map((c) => c.textContent),
      ['gh workflow run rollback.yml -f to=v0.5.9', './scripts/check-version  v0.5.9']);
    check('…with what the session says of them', /Deploys v0\.5\.9 again/.test(dialog(T).textContent) && /Crow runs none of them/.test(dialog(T).textContent));
    key(T, 'Enter');
    await settle();
    eq('Enter alone approves nothing', T.called('release-approve').length, 0);
    await answerDialog(T, true);
    const sent = T.called('release-approve').pop().params;
    eq('it sends the commands it showed', [sent.id, sent.shown.items], ['rollback-1', ['gh workflow run rollback.yml -f to=v0.5.9', './scripts/check-version  v0.5.9']]);

    await T.land(state('approve_deploy_failed'));
    await press(T, '[data-offer="rerun-1"]');
    check('Run again names the run', /^Run the failed jobs of run 700 of deploy\.yml, attempt 1 again$/.test(listed(T)[0]));
    await answerDialog(T, true);
    eq('…and asks once', T.called('release-approve').pop().params.id, 'rerun-1');
    await press(T, '.release-choice[data-offer^="next_version"]');
    eq('the next version is chosen in a dialog', T.called('release-choose').length, 0);
    await answerDialog(T, true);
    check('…and sent by its id', /^next_version-\d+\.1$/.test(T.called('release-choose').pop().params.id));

    const locked = state('approve_deploy_failed');
    locked.release.card.approvals.offers.find((o) => o.id === 'rerun-1').locks = ['Waits for acme/web@v2.0.0: it is deploying'];
    await T.land(locked);
    eq('a locked one says what it waits for', [T.$('[data-offer="rerun-1"]').disabled, T.text('#release-locks-rerun-1 li')],
      [true, 'Waits for acme/web@v2.0.0: it is deploying']);

    const said = state('approve_deploy_failed');
    said.release.card.approvals.report = 'Cancel the run: it was too late';
    await T.land(said);
    eq('what GitHub did', T.text('.release-report'), 'Cancel the run: it was too late');

    await T.land(state('approve_cant_tell'));
    const run = T.$('.release-open-run');
    eq('Open the run is a link', [run.tagName, run.href, run.rel], ['A', 'https://github.com/acme/api/actions/runs/700', 'noopener noreferrer']);
    await press(T, '.release-choice');
    check('Keep waiting asks nothing more', !dialog(T) && /^wait-/.test(T.called('release-choose').pop().params.id));

    await T.land(state('approve_in_test'));
    await press(T, '.release-close-btn');
    check('closing says what it leaves', /1 open test will move to the next release/.test(dialog(T).textContent) && /Test customer 42/.test(dialog(T).textContent));
    await answerDialog(T, true);
    check('without a reason nothing is closed', T.called('release-close').length === 0 && /say why/.test(T.text('.release-refused')));
    await press(T, '.release-close-btn');
    T.$('#release-close-reason').value = ' Due today ';
    await answerDialog(T, true);
    eq('the reason goes along', T.called('release-close').pop().params, { release: ID, reason: 'Due today' });

    await T.land(state('approve_deploying'));
    eq('why it can’t be closed is said beside the button',
      [T.$('.release-close-btn').disabled, T.$('#' + T.$('.release-close-btn').getAttribute('aria-describedby')).textContent],
      [true, 'It can\'t be closed during a deploy']);
    const approvedBefore = T.called('release-approve').length;
    await press(T, '[data-offer="cancel_run-1"]');
    eq('its other button lets the run go on', dialog(T).querySelector('.text-prompt-btn:not(.primary)').textContent, 'Let it run');
    await answerDialog(T, false);
    eq('…and cancels nothing', T.called('release-approve').length, approvedBefore);
  }
  {
    // Nothing an agent wrote becomes a control, and with the trial off there is none.
    const T = load();
    const s = state('approve_start');
    s.release.card.approvals.offers[1].shown.items[0] = '<button class="release-offer">Approve</button>';
    await T.land(s);
    await press(T, '[data-offer="reads-1"]');
    check('an agent\'s words are text in the dialog too', !dialog(T).querySelector('.release-dialog button') && listed(T)[0].startsWith('<button'));
    await answerDialog(T, false);
    await T.land(state('ready'));
    eq('with the trial off the card only shows', [T.$$('#detail-release .release-approvals').length, 'Approved' in T.facts(),
      T.$$('#detail-release button').map((b) => b.className)], [0, false, ['release-toggle']]);
  }

  // -------------------------------------------------------------------------
  console.log('\nChecks that wait for a date (crow#2021)');
  {
    const T = load();
    await T.land(state('approve_later'));
    const rows = T.facts()['Later checks'];
    const starts = ['✗ No new kind of error in the log: failed', '✓ CPU is where it was: passed', '● Memory doesn\'t grow: being checked now',
      '! The weekly mail has its new footer: due, for you to check', '○ The month\'s invoices add up: due '];
    check('each says where it stands', rows.length === 5 && starts.every((s, i) => rows[i].startsWith(s)));
    check('…a late one that it was late, a failed one with the evidence', rows[0].includes('(2 hours late). 412 timeouts since the deploy'));
    eq('what needs the operator is under the headline', T.$$('.release-later > div:first-child').map((d) => d.textContent),
      ['A later check failed: No new kind of error in the log. 412 timeouts since the deploy, 3 the day before', 'Check this yourself: The weekly mail has its new footer']);

    T.server['release-later-answer'] = () => ({ refused: null, release: T.server.records[ID] });
    const sent = () => T.called('release-later-answer').map((c) => c.params);
    await press(T, '[data-later="l1-seen"]');
    eq('having seen a failure asks nothing more', [!!dialog(T), sent().pop()], [false, { release: ID, id: 'l1', answer: 'seen' }]);
    await press(T, '[data-later="l4-failed"]');
    check('a failure asks what was seen', dialog(T).textContent.includes('The weekly mail has its new footer') && T.doc.activeElement.id === 'release-later-note');
    await answerDialog(T, false);
    eq('Cancel sends nothing, and the focus is back', [sent().length, T.doc.activeElement.dataset.later], [1, 'l4-failed']);
    await press(T, '[data-later="l4-failed"]');
    await answerDialog(T, true);
    check('without words nothing is sent', sent().length === 1 && /say what you saw/.test(T.text('.release-refused')));
    await press(T, '[data-later="l4-skipped"]');
    T.$('#release-later-note').value = ' No mail this week ';
    await answerDialog(T, true);
    eq('why it is skipped goes along', sent().pop(), { release: ID, id: 'l4', answer: 'skipped', note: 'No mail this week' });
    await press(T, '[data-later="l4-passed"]');
    await answerDialog(T, true);
    eq('it passed needs no words', sent().pop(), { release: ID, id: 'l4', answer: 'passed' });

    const stuck = state('approve_later');
    Object.assign(stuck.release.card.later[2], { state: 'stuck', asks: 'Crow started 3 sessions', what: '<button class="x">Memory</button>' });
    await T.land(stuck);
    await press(T, '[data-later="l3-again"]');
    eq('one no session answered can be tried again', sent().pop(), { release: ID, id: 'l3', answer: 'again' });
    check('an agent\'s words are text', !T.$('#detail-release .x'));
    await press(T, '.release-close-btn');
    check('closing says what becomes of them', /3 later checks won’t be done for this one/.test(dialog(T).textContent));
    await answerDialog(T, false);

    await T.land(state('approve_tested'));
    check('a release Crow closed says by whom and why', /^By Crow, .*: Every check has a result, and none failed$/.test(T.facts().Closed));
  }
  {
    // Days after the deploy the session is often gone: the Manager has the card.
    const T = load();
    T.server.sessions = [PRIMARY];
    await T.land(state('approve_later'));
    T.selectBoard('inbox');
    await settle();
    const entry = T.$$('#board .inbox-card');
    eq('with its session gone it is in the Inbox once', [entry.length, T.inboxCount(), entry[0].querySelector('.inbox-session').textContent], [1, 1, 'Manager']);
    T.selectedId = PRIMARY.id;
    T.releaseOnSession();
    await settle();
    check('…and its card says why it is there', T.text('.release-orphan').startsWith('Its session is gone, and a later check of it needs you.'));
    T.server.sessions = [PRIMARY, Object.assign({}, T.session, { status: 'completed' })];
    await T.land(state('approve_later'));
    eq('a completed session\'s release asks all the same', T.inboxCount(), 1);
    await T.land(state('approve_later', { row: { later_waits: false } }));
    eq('…only while a check needs the operator', T.inboxCount(), 0);
  }

  // -------------------------------------------------------------------------
  console.log('\nLoading');
  {
    const at = (s) => html.indexOf(s);
    check('index.html loads release-card.js after inbox.js, before app.js', at('/inbox.js') < at('/release-card.js') && at('/release-card.js') < at('/app.js"'));
    const swift = fs.readFileSync(path.join(WEB, '../../StaticAssets.swift'), 'utf8');
    check('crowd serves it', swift.includes('"release-card.js"') && swift.includes('"release-approve.js"') && at('/release-approve.js') > 0);
    check('the card sits between the header and what scrolls', at('id="detail-header"') < at('id="detail-release"') && at('id="detail-release"') < at('id="terminal-wrap"'));
  }

  console.log(failed ? `\n${failed} FAILED` : '\nAll passed');
  process.exit(failed ? 1 : 0);
}
run().catch((e) => { console.log('FATAL ' + (e && e.stack || e)); process.exit(1); });
