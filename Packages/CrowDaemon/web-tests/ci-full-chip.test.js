const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// The CI chip (crow#2007): the live row's `ci_full`, drawn as one part of the
// session header's PR status and as one icon in the sidebar row's PR pill.
const epilogue = `
;globalThis.__t = {
  row(s){ return sessionRow(s); },
  sig(s){ return sessionRowSignature(s); },
  header(s){ renderHeader(s); return document.getElementById('detail-header'); },
  headerIfChanged(s){ renderHeaderIfChanged(s); },
  children(s){ return childChipsView(s); },
  set live(v){ liveById = v; },
  ICONS, PR_CI_GLYPH,
};`;
const dom = new JSDOM('<!doctype html><html><body><div id="sidebar"></div><div id="board"></div>'
  + '<header id="detail-header"></header></body></html>',
{ runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.requestAnimationFrame = () => 0;
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }

let pass = 0, fail = 0;
const check = (name, cond, got) => {
  if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name + (got === undefined ? '' : ' — got ' + JSON.stringify(got))); }
};

const S = { id: 'sess-1', name: 'r-1', status: 'active', kind: 'work', agent_kind: 'claude-code', activity: 'idle',
  links: [{ label: '#1', url: 'https://github.com/o/r/pull/1', type: 'pr' }] };
const PR = { has_pr: true, is_open: true, is_merged: false, checks: 'unknown', review: 'reviewRequired',
  merge: 'mergeable', failed_checks: [] };
const icons = (row) => [...row.querySelectorAll('.pr-badge .ico')].map((n) => n.querySelector('svg').innerHTML);
// jsdom writes `<path/>` out as `<path></path>`.
const drawn = (name) => { const d = window.document.createElement('div'); d.innerHTML = '<svg>' + T.ICONS[name] + '</svg>'; return d.querySelector('svg').innerHTML; };

function draw(pr, ci) {
  T.live = { 'sess-1': Object.assign({ pr: Object.assign({}, PR, pr) }, ci ? { ci_full: ci } : {}) };
  const row = T.row(S);
  const badge = row.querySelector('.pr-badge');
  const stats = [...T.header(S).querySelectorAll('.pr-stat')];
  return { row, badge, aria: badge.getAttribute('aria-label'), title: badge.title,
    labels: stats.map((n) => n.querySelector('.pr-stat-label').textContent),
    titles: Object.fromEntries(stats.map((n) => [n.querySelector('.pr-stat-label').textContent, n.title])), sig: T.sig(S) };
}
const unlabeled = (queue, awaits = true) => ({ label: false, suite: null, awaits_label: awaits, queue: queue || null });
const labeled = (suite) => ({ label: true, suite, awaits_label: false, queue: null });

console.log('Flag off (no ci_full):');
let d = draw({});
check('the header is as it was', d.labels.join('|') === 'No checks|Needs review', d.labels);
check('so is the pill', d.aria === '#1, No checks, Needs review', d.aria);

console.log('\nEach state:');
const CASES = [
  ['waiting, no queue', {}, unlabeled(), 'waiting', 'Waiting for ci:full', ''],
  ['waiting, with the queue’s reasons', {}, unlabeled({ phase: 'waiting', reasons: ['not approved yet', 'held by the operator'] }),
    'waiting', 'Waiting for ci:full', 'CI queue: not approved yet, held by the operator.'],
  ['next', {}, unlabeled({ phase: 'next', reasons: [] }), 'next', 'CI queue: next', ''],
  ['updating', {}, unlabeled({ phase: 'updating', reasons: ['updating it from its base'] }),
    'updating', 'CI queue: updating', 'CI queue: updating it from its base.'],
  ['running', { checks: 'pending' }, labeled('running'), 'running', 'ci:full · running', ''],
  ['labeled, no result yet', {}, labeled('pending'), 'running', 'ci:full · running', 'The suite has no result on this commit yet.'],
  ['passed', { checks: 'passing' }, labeled('passed'), 'passed', 'ci:full · passed', ''],
  ['failed', { checks: 'failing', failed_checks: ['Lint', 'CI Gate'] }, labeled('failed'),
    'failed', 'ci:full · failed', 'Failed checks: Lint, CI Gate.'],
];
for (const [name, pr, ci, state, label, detail] of CASES) {
  d = draw(pr, ci);
  const glyph = T.PR_CI_GLYPH[state];
  check(name + ': one chip in the header, in place of the checks part',
    d.labels.join('|') === label + '|Needs review', d.labels);
  check(name + ': its tooltip', d.titles[label] === detail, d.titles[label]);
  check(name + ': its icon on the row', icons(d.row)[0] === drawn(glyph.icon)
    && d.badge.querySelector('.ico').style.color === glyph.color);
  check(name + ': the row says it in words', d.aria.startsWith('#1, ' + (glyph.a11yLabel || label) + ', Needs review')
    && d.aria.includes(detail) && d.title.includes(detail), d.aria);
}

console.log('\nOn the merge train (crow#1978):');
const onTrain = (state, over = {}) => ({ phase: over.phase || 'waiting', reasons: over.reasons || [],
  train: Object.assign({ place: 2, of: 5, state, stop: null, shadow: true }, over.train) });
const PLANS = ' The train only plans; it changes nothing yet.';
const TRAIN_CASES = [
  ['queued', {}, unlabeled(onTrain('queued', { reasons: ['not approved yet'] })), 'waiting', 'Train 2 of 5 · queued',
    'Merge train, place 2 of 5: queued (not approved yet).' + PLANS],
  ['its turn', {}, unlabeled(onTrain('updating', { phase: 'updating', reasons: ['it is 1 commit behind main'] })), 'updating',
    'Train 2 of 5 · updating', 'Merge train, place 2 of 5: updating (it is 1 commit behind main).' + PLANS],
  ['needs you', {}, unlabeled(onTrain('needs_you', { train: { stop: 'stale_approval' } })), 'needsYou',
    'Train 2 of 5 · needs you: stale approval', 'Merge train, place 2 of 5: needs you: stale approval.' + PLANS],
  ['labeled', { checks: 'pending' }, Object.assign(labeled('running'), { queue: onTrain('testing') }), 'running',
    'ci:full · running · train 2 of 5', 'Merge train, place 2 of 5: testing.' + PLANS],
  ['labeled and red', { checks: 'failing', failed_checks: ['Lint'] },
    Object.assign(labeled('failed'), { queue: onTrain('needs_you', { train: { stop: 'red_checks', shadow: false } }) }), 'failed',
    'ci:full · failed · train 2 of 5', 'Failed checks: Lint. Merge train, place 2 of 5: needs you: red checks.'],
];
for (const [name, pr, ci, state, label, detail] of TRAIN_CASES) {
  d = draw(pr, ci);
  check(name + ': still one chip', d.labels.join('|') === label + '|Needs review', d.labels);
  check(name + ': says why', d.titles[label] === detail, d.titles[label]);
  check(name + ': its icon on the row', icons(d.row)[0] === drawn(T.PR_CI_GLYPH[state].icon));
  check(name + ': opens the page', window.document.querySelector('#detail-header a.pr-stat').getAttribute('href') === '#/merge-train');
}
d = draw({}, unlabeled());
check('with no place there is nothing to open', !window.document.querySelector('#detail-header a.pr-stat'));

console.log('\nWhat keeps its own checks part:');
d = draw({ checks: 'failing', failed_checks: ['Quick checks'] }, unlabeled());
check('a red check on an unlabeled PR', d.labels.join('|') === '1 failing|Waiting for ci:full|Needs review', d.labels);
d = draw({ checks: 'failing', failed_checks: ['Deploy preview'] }, labeled('passed'));
check('a red check outside a passed suite', d.labels.join('|') === '1 failing|ci:full · passed|Needs review', d.labels);
d = draw({ checks: 'pending' }, labeled('passed'));
check('something else still running', d.labels[0] === 'Checks running', d.labels);
d = draw({}, unlabeled(null, false));
check('"No checks" the label doesn’t explain', d.labels[0] === 'No checks' && d.labels[1] === 'Waiting for ci:full', d.labels);

console.log('\nNo chip:');
d = draw({ is_merged: true, is_open: false }, labeled('passed'));
check('a merged PR', d.labels.join('|') === 'Merged', d.labels);
d = draw({ is_open: false }, unlabeled());
check('a closed PR', !d.labels.some((l) => /ci:full|CI queue/.test(l)), d.labels);

console.log('\nOther payloads:');
d = draw({}, unlabeled({ phase: 'boarding' }));
check('an unknown phase reads as waiting', d.labels[0] === 'Waiting for ci:full', d.labels);

console.log('\nFollowing a change:');
const sigs = CASES.map(([, pr, ci]) => draw(pr, ci).sig);
check('each state redraws the row', new Set(sigs).size === sigs.length);
draw({}, unlabeled({ phase: 'next' }));
T.live = { 'sess-1': { pr: PR, ci_full: unlabeled({ phase: 'updating' }) } };
T.headerIfChanged(S);
check('a queue change redraws the header', /CI queue: updating/.test(window.document.getElementById('detail-header').textContent));

console.log('\nA child’s chip:');
T.live = { kid: { ci_full: labeled('running') } };
const kids = T.children(Object.assign({}, S, { children: [{ id: 'kid', name: 'kid', status: 'active',
  pr: { label: '#2', state: 'open', checks: 'pending', review: 'approved', merge: 'mergeable' } }] }));
check('reads as its own row does', !!kids && /ci:full label, suite running/.test(kids.shown[0].title), kids);

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
