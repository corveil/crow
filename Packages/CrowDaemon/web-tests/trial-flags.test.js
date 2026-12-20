const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, loadSettingsSource } = require('./load-client');

// crow#1810: trial flags in Settings → Experimental → Trials. Runs the real
// client + Settings scripts under jsdom against a stubbed rpc, and checks:
//   - the Trials group renders each flag from flag-list: its toggle, owner,
//     metric, start, days left and verdict, with a "Needs a verdict" badge
//     past expiry (and "Expires soon" within 2 days);
//   - the toggle round-trips through flag-set (the RPC behind `crow flag
//     on|off`) and re-reads flag-list, so the new state shows;
//   - Keep / Kill call flag-verdict with the note;
//   - a Settings save never writes `experiments`, and the Chat view, SDK
//     runtime and CI queue groups are still there;
//   - an empty registry and a failed read say so.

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

const flag = (over) => Object.assign({
  key: 'threads.idlePark', summary: 'Park idle threads.', owner: 'dgershman',
  metric: 'Manager turns per merged PR', scope: 'global', issue: 1818,
  issue_url: 'https://github.com/corveil/crow/issues/1818', state: 'off', enabled: false,
  started_at: null, expires_at: null, days_left: null, expiring_soon: false, waiting: false,
  verdict: null, verdict_at: null, verdict_by: null, note: null, overrides: [],
}, over);

const LIST = {
  now: '2026-12-20T15:00:00Z', waiting: 2, needs_verdict: 1,
  flags: [
    flag({ earlier_verdicts: [
      { started_at: '2026-12-01T09:00:00Z', expires_at: '2026-12-08T09:00:00Z', verdict: 'kill',
        verdict_at: '2026-12-08T10:00:00Z', verdict_by: 'Ada', note: null },
      { started_at: '2026-12-10T09:00:00Z', expires_at: '2026-12-17T09:00:00Z', verdict: 'keep',
        verdict_at: '2026-12-17T10:00:00Z', verdict_by: null, note: 'kept' },
    ] }),
    flag({ key: 'threads.inbox', summary: 'One inbox.', owner: 'dhilgaertner', scope: 'perSession',
      state: 'needs_verdict', enabled: true, started_at: '2026-12-10T09:00:00Z', expires_at: '2026-12-17T09:00:00Z',
      days_left: 0, waiting: true,
      overrides: [{ session_id: 'S1', session_name: 'crow-1819', on: false }] }),
    flag({ key: 'session.autonomy', state: 'on', enabled: true, started_at: '2026-12-14T09:00:00Z',
      expires_at: '2026-12-21T09:00:00Z', days_left: 1, expiring_soon: true, waiting: true }),
    flag({ key: 'threads.lineage', state: 'killed', enabled: false, started_at: '2026-12-01T09:00:00Z',
      expires_at: '2026-12-08T09:00:00Z', verdict: 'kill', verdict_at: '2026-12-09T10:00:00Z',
      verdict_by: 'Ada Lovelace', note: 'no movement' }),
  ],
};

function load(listing) {
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 0;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.fetch = () => Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) });
  window.HTMLElement.prototype.scrollIntoView = function () {};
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
  const state = { config: { chatView: { enabled: false } }, saved: [], calls: [], list: listing };
  T.setRpc((method, params) => {
    state.calls.push([method, params]);
    if (method === 'get-config') return Promise.resolve({ config: JSON.stringify(state.config), dev_root: '/dev' });
    if (method === 'set-config') { state.saved.push(JSON.parse(params.config)); return Promise.resolve({ config: params.config }); }
    if (method === 'flag-list') {
      return state.list instanceof Error ? Promise.reject(state.list) : Promise.resolve(state.list);
    }
    if (method === 'flag-set') {
      if (state.failSet) return Promise.reject(state.failSet);
      // The server's answer: the trial starts (or ends), and the list moves.
      state.list = JSON.parse(JSON.stringify(state.list));
      const f = state.list.flags.find((x) => x.key === params.key);
      if (f.verdict) {
        f.earlier_verdicts = (f.earlier_verdicts || []).concat([{ started_at: f.started_at, expires_at: f.expires_at,
          verdict: f.verdict, verdict_at: f.verdict_at, verdict_by: f.verdict_by, note: f.note }]);
        Object.assign(f, { verdict_at: null, verdict_by: null, note: null });
      }
      if (params.enabled) Object.assign(f, { state: 'on', enabled: true, started_at: '2026-12-20T15:00:00Z',
        expires_at: '2026-12-27T15:00:00Z', days_left: 7, verdict: null });
      else Object.assign(f, { state: 'off', enabled: false, started_at: null, expires_at: null, days_left: null, verdict: null });
      return Promise.resolve({ flag: f });
    }
    if (method === 'flag-verdict') return Promise.resolve({ flag: {} });
    if (method === 'get-ci-queue') return Promise.resolve({ enabled: false, repos: [] });
    return Promise.reject(new Error('not stubbed: ' + method));
  });
  return { T, window, doc: window.document, state };
}

const settle = () => new Promise((r) => setImmediate(r));
const body = (doc) => doc.querySelector('.settings-body');
const trial = (doc, key) => doc.querySelector('.st-trial[data-key="' + key + '"]');
const button = (root, label) => Array.from(root.querySelectorAll('button')).find((b) => b.textContent === label);
const facts = (box) => {
  const out = {};
  const dts = Array.from(box.querySelectorAll('.st-trial-facts dt'));
  for (const dt of dts) out[dt.textContent] = dt.nextElementSibling ? dt.nextElementSibling.textContent : '';
  return out;
};

(async () => {
  console.log('Settings → Experimental → Trials renders each flag');
  {
    const { T, doc, state } = load(LIST);
    await T.openSettings('experimental');
    await settle(); await settle();
    const groups = Array.from(doc.querySelectorAll('.settings-body .st-group')).map((g) => g.textContent);
    check('a Trials group', groups.includes('Trials'));
    check('the other groups are unchanged',
      ['Chat view', 'Agent SDK runtime', 'Agent SDK host check', 'CI queue'].every((g) => groups.includes(g)));
    check('Trials comes last', groups[groups.length - 1] === 'Trials');
    check('flag-list was read', state.calls.some(([m]) => m === 'flag-list'));
    check('every flag is listed, in order',
      Array.from(doc.querySelectorAll('.st-trial')).map((b) => b.dataset.key).join(' ')
        === 'threads.idlePark threads.inbox session.autonomy threads.lineage');
    check('the help names the CLI', /crow flag verdict <key> keep\|kill/.test(body(doc).textContent));

    const off = trial(doc, 'threads.idlePark');
    const offFacts = facts(off);
    check('an off flag: toggle off, owner, metric, no verdict',
      !off.querySelector('.st-trial-toggle').checked && offFacts.Owner === '@dgershman'
      && offFacts.Metric === 'Manager turns per merged PR' && offFacts.Verdict === 'none yet' && offFacts.State === 'Off');
    check('an off flag offers no Keep / Kill', !button(off, 'Keep') && !button(off, 'Kill'));
    check('an off flag has no badge', !off.querySelector('.st-trial-badge'));
    check('earlier verdicts are listed, newest first',
      offFacts['Earlier verdicts'] === 'Keep (trial from 2026-12-10) on 2026-12-17; Kill (trial from 2026-12-01) by Ada on 2026-12-08');
    check('…and the toggle says a verdict stays on record',
      /A verdict already given stays on record/.test(off.querySelector('.st-trial-toggle').title));

    const due = trial(doc, 'threads.inbox');
    const dueFacts = facts(due);
    const badge = due.querySelector('.st-trial-badge');
    check('past expiry: a "Needs a verdict" badge', !!badge && badge.textContent === 'Needs a verdict');
    check('…the toggle is still on', due.querySelector('.st-trial-toggle').checked);
    check('…its start and days left', dueFacts.Started === '2026-12-10' && /^0 \(expires 2026-12-17\)$/.test(dueFacts['Days left']));
    check('…its session overrides', dueFacts.Sessions === 'crow-1819: off' && dueFacts.Scope === 'per session');
    check('…and no Earlier verdicts row when there are none', !('Earlier verdicts' in dueFacts));
    check('…and Keep / Kill', !!button(due, 'Keep') && !!button(due, 'Kill'));
    check('the state line counts it', /1 trial needs a verdict/.test(doc.querySelector('.st-trials-state').textContent));

    const soon = trial(doc, 'session.autonomy');
    check('within 2 days: "Expires soon"', !!soon.querySelector('.st-trial-badge-soon'));
    check('…with days left', /^1 /.test(facts(soon)['Days left']));

    const killed = trial(doc, 'threads.lineage');
    check('a killed flag: off, with its verdict, by and note',
      !killed.querySelector('.st-trial-toggle').checked
      && facts(killed).Verdict === 'Kill by Ada Lovelace on 2026-12-09: no movement' && facts(killed).State === 'Killed');
    check('…and no days left', !('Days left' in facts(killed)));
  }

  console.log('\nThe toggle round-trips through flag-set');
  {
    const { T, doc, state } = load(LIST);
    await T.openSettings('experimental');
    await settle(); await settle();
    state.calls.length = 0;
    const toggle = trial(doc, 'threads.idlePark').querySelector('.st-trial-toggle');
    toggle.checked = true;
    toggle.onchange();
    await settle(); await settle();
    const set = state.calls.find(([m]) => m === 'flag-set');
    check('turning it on calls flag-set with the key', !!set && set[1].key === 'threads.idlePark' && set[1].enabled === true);
    check('…then re-reads flag-list', state.calls.some(([m]) => m === 'flag-list'));
    const after = trial(doc, 'threads.idlePark');
    check('…and shows the new trial', after.querySelector('.st-trial-toggle').checked
      && facts(after).State === 'On' && facts(after).Started === '2026-12-20' && /^7 /.test(facts(after)['Days left']));
    check('…now with Keep / Kill', !!button(after, 'Keep'));

    state.calls.length = 0;
    const again = after.querySelector('.st-trial-toggle');
    again.checked = false;
    again.onchange();
    await settle(); await settle();
    check('turning it off calls flag-set enabled false',
      state.calls.some(([m, p]) => m === 'flag-set' && p.key === 'threads.idlePark' && p.enabled === false));
    check('…and it reads off again', facts(trial(doc, 'threads.idlePark')).State === 'Off');

    // Turning a killed flag back on starts a new trial; the kill stays on record.
    const killedToggle = trial(doc, 'threads.lineage').querySelector('.st-trial-toggle');
    killedToggle.checked = true;
    killedToggle.onchange();
    await settle(); await settle();
    const revived = facts(trial(doc, 'threads.lineage'));
    check('a killed flag turned on starts a new trial', revived.State === 'On' && revived.Verdict === 'none yet');
    check('…and its kill is still listed', revived['Earlier verdicts'] === 'Kill (trial from 2026-12-01) by Ada Lovelace on 2026-12-09');

    // A Settings save never carries the trial state.
    const chat = doc.querySelector('.st-chat-view-toggle');
    chat.checked = true;
    chat.onchange();
    const save = Array.from(doc.querySelectorAll('button')).find((b) => /^Save/.test(b.textContent));
    if (save) save.click();
    await settle(); await settle();
    const last = state.saved[state.saved.length - 1];
    check('a Settings save writes no experiments block', !!last && last.chatView.enabled === true && !('experiments' in last));
  }

  console.log('\nA failed flag-set puts the toggle back');
  {
    const { T, doc, state } = load(LIST);
    await T.openSettings('experimental');
    await settle(); await settle();
    state.failSet = new Error('crowd says no');
    state.calls.length = 0;
    const toggle = trial(doc, 'threads.idlePark').querySelector('.st-trial-toggle');
    toggle.checked = true;
    toggle.onchange();
    check('…while the call runs, the toggle is disabled', toggle.disabled);
    await settle(); await settle();
    check('flag-set was called', state.calls.some(([m, p]) => m === 'flag-set' && p.enabled === true));
    check('…the toggle shows the state the server kept (off)', !toggle.checked);
    check('…is usable again', !toggle.disabled);
    check('…and the failure is shown', /Failed: crowd says no/.test(doc.querySelector('.st-trials-state').textContent));
    check('…with no reload in between', !state.calls.some(([m]) => m === 'flag-list'));
    const on = trial(doc, 'threads.inbox').querySelector('.st-trial-toggle');
    on.checked = false;
    on.onchange();
    await settle(); await settle();
    check('a running flag the server failed to turn off shows on again', on.checked);
  }

  console.log('\nKeep / Kill call flag-verdict');
  {
    const { T, doc, state } = load(LIST);
    await T.openSettings('experimental');
    await settle(); await settle();
    state.calls.length = 0;
    const due = trial(doc, 'threads.inbox');
    due.querySelector('.st-trial-note').value = '  moved the metric ';
    button(due, 'Keep').click();
    await settle(); await settle();
    const v = state.calls.find(([m]) => m === 'flag-verdict');
    check('Keep sends the key, keep and the trimmed note',
      !!v && v[1].key === 'threads.inbox' && v[1].verdict === 'keep' && v[1].note === 'moved the metric');
    check('…then re-reads flag-list', state.calls.some(([m]) => m === 'flag-list'));

    state.calls.length = 0;
    button(trial(doc, 'session.autonomy'), 'Kill').click();
    await settle();
    const k = state.calls.find(([m]) => m === 'flag-verdict');
    check('Kill with no note sends none', !!k && k[1].verdict === 'kill' && !('note' in k[1]));
  }

  console.log('\nAn empty registry and a failed read');
  {
    const { T, doc } = load({ now: '2026-12-20T15:00:00Z', waiting: 0, needs_verdict: 0, flags: [] });
    await T.openSettings('experimental');
    await settle(); await settle();
    check('no flags: says none are registered',
      /No trial flags are registered/.test(doc.querySelector('.st-trials-state').textContent)
      && !doc.querySelector('.st-trial'));
  }
  {
    const { T, doc } = load(new Error('crowd is older'));
    await T.openSettings('experimental');
    await settle(); await settle();
    check('a failed read says so', /Trial flags unavailable: crowd is older/.test(doc.querySelector('.st-trials-state').textContent));
    check('…and the rest of the section still renders', !!doc.querySelector('.st-ci-queue-toggle'));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
