const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

// Sidebar session-row regression tests (CROW-773) — PR-pill status glyphs,
// the crow:merge indicator, and ticket-label pills. Same loader shape as
// board.test.js: run the REAL app.js in a jsdom VM and drive `sessionRow`
// directly, with an epilogue exposing the module-scope state it reads.
const epilogue = `
;globalThis.__t = {
  sessionRow(s){ return sessionRow(s); },
  activityIndicator(s){ return activityIndicator(s); },
  usageLimitLabel(l, now){ return usageLimitLabel(l, now); },
  prStatusInline(pr, am, enabled, ar){ return prStatusInline(pr, am, enabled, ar); },
  reviewCard(r){ return reviewCard(r); },
  ICONS,
  set live(v){ liveById = v; },
  set hideDetails(v){ uiConfig.hideSessionDetails = v; },
  set debugMode(v){ uiConfig.debugMode = v; },
};
`;
const appjs = loadClientSource() + epilogue;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="sidebar"></div><div id="board"></div><div id="header"></div>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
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
try { vm.runInContext(appjs, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run (app.js threw before it)'); process.exit(2); }

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };

const SESSION = {
  id: 'sess-1', name: 'crow-773', status: 'active', kind: 'work',
  agent_kind: 'claude-code', activity: 'idle', repo: 'corveil/crow', branch: 'feature/x',
  links: [{ label: '#800', url: 'https://github.com/corveil/crow/pull/800', type: 'pr' }],
};

// Render a row with the given live `pr` entry, returning { row, glyphs }.
// `autoMergeState` populates the live `auto_merge_state` sibling of `pr` (#888);
// `autoRebaseState` does the same for `auto_rebase_state` (#944).
function render(pr, overrides, autoMergeState, autoRebaseState) {
  const live = pr === undefined ? {} : { 'sess-1': { pr } };
  if (autoMergeState && live['sess-1']) live['sess-1'].auto_merge_state = autoMergeState;
  if (autoRebaseState && live['sess-1']) live['sess-1'].auto_rebase_state = autoRebaseState;
  T.live = live;
  const row = T.sessionRow({ ...SESSION, ...(overrides || {}) });
  // Text-only `.pr-ico` leftovers (unknown `?` / none `○`). Named glyphs after
  // CROW-802 / CROW-863 render as SVG `.ico` spans — identify those via
  // `pillKinds`, not this list.
  return { row, glyphs: [...row.querySelectorAll('.pr-badge .pr-ico')].map((n) => n.textContent) };
}
const badge = (row) => row.querySelector('.pr-badge');
// Every icon child of the pill, in order. Parts with an `icon` render as SVG
// `.ico` spans and only glyph-only parts (unknown `?` / none `○`) as `.pr-ico`
// text. The auto-merge part is appended last, so its presence is a count delta
// and its tint is the last child's color; both are real structural assertions
// rather than a restatement of the aria-label.
const pillIcons = (row) => [...row.querySelectorAll('.pr-badge .ico, .pr-badge .pr-ico')];
// Identify an SVG `.ico` by the ICONS path it contains; `.pr-ico` by its text.
// jsdom serializes self-closing SVG tags as `<path …></path>`, so expand both
// sides before comparing.
function expandSelfClosing(html) {
  return html.replace(/<([a-z]+)([^>]*)\/>/gi, '<$1$2></$1>');
}
function iconKind(node) {
  if (node.classList.contains('pr-ico')) return node.textContent;
  const markup = expandSelfClosing((node.querySelector('svg') || node).innerHTML);
  for (const [name, path] of Object.entries(T.ICONS)) {
    if (path && markup.includes(expandSelfClosing(path))) return name;
  }
  return null;
}
const pillKinds = (row) => pillIcons(row).map(iconKind);
const autoIco = (row) => {
  const icons = pillIcons(row);
  return icons.length ? icons[icons.length - 1] : null;
};
// checks ✔ + review ✔ + 🏷 = three icons before any auto-merge chip.
const GREEN_PR = { has_pr: true, checks: 'passing', review: 'approved', merge: 'mergeable',
  is_merged: false, has_blockers: false, ready_to_merge: true, failed_checks: [], has_merge_label: true };
const GREEN_PR_ICONS = 3;
const hasAutoChip = (row) => pillIcons(row).length === GREEN_PR_ICONS + 1;
// The auto-rebase chip is inserted BEFORE the auto-merge one (#944), so when
// both are present it is the second-to-last icon and `autoIco` keeps meaning
// "the auto-merge chip" for every pre-existing assertion above.
const hasRebaseChip = (row, withAutoMerge) =>
  pillIcons(row).length === GREEN_PR_ICONS + (withAutoMerge ? 2 : 1);
const rebaseIco = (row, withAutoMerge) => {
  const icons = pillIcons(row);
  const i = icons.length - (withAutoMerge ? 2 : 1);
  return i >= 0 ? icons[i] : null;
};

console.log('Failing checks + changes requested:');
let r = render({ has_pr: true, checks: 'failing', review: 'changesRequested', merge: 'MERGEABLE',
  is_merged: false, has_blockers: true, ready_to_merge: false, failed_checks: ['build', 'lint'] });
check('two glyphs rendered', pillIcons(r.row).length === 2);
check('both are close SVGs', pillKinds(r.row).join(',') === 'close,close');
check('glyphs are red', pillIcons(r.row).every((n) => n.style.color === 'var(--red)'));
check('pill itself is red', badge(r.row).style.color === 'var(--red)');
check('aria-label names the failing count and review', (() => {
  const a = badge(r.row).getAttribute('aria-label');
  return /#800/.test(a) && /2 failing/.test(a) && /Changes requested/.test(a);
})());

console.log('\nPassing checks + approved:');
r = render({ has_pr: true, checks: 'passing', review: 'approved', merge: 'mergeable',
  is_merged: false, has_blockers: false, ready_to_merge: true, failed_checks: [] });
check('two check SVGs', pillKinds(r.row).join(',') === 'check,check');
check('glyphs green', pillIcons(r.row).every((n) => n.style.color === 'var(--green)'));
check('pill green', badge(r.row).style.color === 'var(--green)');

console.log('\nPending checks + review required:');
r = render({ has_pr: true, checks: 'pending', review: 'reviewRequired', merge: 'unknown',
  is_merged: false, has_blockers: false, ready_to_merge: false, failed_checks: [] });
check('clock then eye SVGs', pillKinds(r.row).join(',') === 'clock,eye');
check('glyphs orange', pillIcons(r.row).every((n) => n.style.color === 'var(--orange)'));

console.log('\nMerged PR collapses to a single purple check:');
r = render({ has_pr: true, checks: 'passing', review: 'approved', merge: 'merged',
  is_merged: true, has_blockers: false, ready_to_merge: false, failed_checks: [] });
check('exactly one glyph', pillIcons(r.row).length === 1);
check('glyph is check SVG', pillKinds(r.row)[0] === 'check');
check('glyph purple', pillIcons(r.row)[0].style.color === 'var(--purple)');

console.log('\nConflicting PR adds a warning:');
r = render({ has_pr: true, checks: 'passing', review: 'approved', merge: 'conflicting',
  is_merged: false, has_blockers: true, ready_to_merge: false, failed_checks: [] });
check('three glyphs (checks, review, conflict)', pillIcons(r.row).length === 3);
check('third glyph is warning SVG', pillKinds(r.row)[2] === 'warning');

console.log('\ncrow:merge label vs auto-merge enabled (two independent signals):');
r = render(GREEN_PR);
check('tag present when has_merge_label', pillKinds(r.row).includes('tag'));
check('no ⛙ when auto_merge is false and no verdict', !hasAutoChip(r.row));
r = render({ has_pr: true, checks: 'passing', review: 'approved', merge: 'mergeable',
  is_merged: false, has_blockers: false, ready_to_merge: true, failed_checks: [] });
check('no 🏷 when has_merge_label absent', !pillKinds(r.row).includes('tag'));
r = render(GREEN_PR, { auto_merge: true });
check('🏷 and ⛙ can both show',
  hasAutoChip(r.row) && /crow:merge label/.test(badge(r.row).getAttribute('aria-label')));
// CROW-846: the visible chip dropped the redundant trailing "label", but the
// sidebar pill is glyph-only — its aria-label/title is the sole screen-reader
// channel, so the noun must survive there via PR_MERGE_LABEL_GLYPH.a11yLabel.
// Pin BOTH halves of that split so a later `p.a11yLabel || p.label` → `p.label`
// (or reverting `label` to `'crow:merge label'`) can't silently unwind either.
check('sidebar aria keeps the unambiguous "crow:merge label" noun',
  /crow:merge label/.test(badge(r.row).getAttribute('aria-label')));
const mergeChips = [...T.prStatusInline(GREEN_PR).querySelectorAll('.pr-stat-label')].map((n) => n.textContent);
check('detail chip reads the concise "crow:merge"', mergeChips.includes('crow:merge'));
check('detail chip drops the redundant "crow:merge label"', !mergeChips.includes('crow:merge label'));

// #888 — the whole point: a labeled PR that will never merge must not look like
// a healthy pending one. The ⛙ mark is shared; the TINT carries the verdict.
console.log('\nAuto-merge verdict (#888):');
const BLOCKED = { phase: 'blocked', reason: 'repo-disallows-auto-merge', permanent: true,
  message: 'corveil/corveil has GitHub\'s "Allow auto-merge" setting turned off.' };
r = render(GREEN_PR, {}, BLOCKED);
check('blocked verdict adds a ⛙ to the pill', hasAutoChip(r.row));
check('blocked ⛙ is red', autoIco(r.row).style.color === 'var(--red)');
check('the human sentence rides the pill tooltip', badge(r.row).title.includes(BLOCKED.message));
check('the human sentence is not sighted-only',
  badge(r.row).getAttribute('aria-label').includes(BLOCKED.message));
check('aria still names the blocked state itself',
  /Auto-merge blocked/.test(badge(r.row).getAttribute('aria-label')));

r = render(GREEN_PR, {}, { phase: 'stalled', reason: 'not-in-viewer-prs', permanent: false, message: 'Not in the last fetch.' });
check('stalled verdict is orange, not red', autoIco(r.row).style.color === 'var(--orange)');
r = render(GREEN_PR, {}, { phase: 'off', reason: 'watcher-off', permanent: false, message: 'The watcher is off.' });
check('watcher-off verdict is muted', autoIco(r.row).style.color === 'var(--text-muted)');
r = render(GREEN_PR, {}, { phase: 'enabled', reason: 'already-enabled', permanent: false, message: 'Waiting on GitHub.' });
check('enabled verdict is green', autoIco(r.row).style.color === 'var(--green)');
r = render(GREEN_PR, {}, { phase: 'merged', reason: 'direct-merge', permanent: false, message: 'Crow merged it directly.' });
check('direct-merge verdict is purple', autoIco(r.row).style.color === 'var(--purple)');

// The suppression contract: reasons the pill already renders (conflicts, review
// state) must never be re-reported as an auto-merge verdict, or the two
// surfaces start disagreeing about one PR — the exact thing CROW-773 fixed.
r = render({ ...GREEN_PR, merge: 'conflicting' }, {});
check('a conflicting PR gets no auto-merge chip of its own',
  !/Auto-merge/.test(badge(r.row).getAttribute('aria-label')));

r = render({ ...GREEN_PR, is_merged: true }, {}, BLOCKED);
check('merged PR drops the auto-merge chip',
  pillIcons(r.row).length === 1 && !/Auto-merge/.test(badge(r.row).getAttribute('aria-label')));

r = render(GREEN_PR, { auto_merge: true });
check('older daemon falls back to the persisted auto_merge flag',
  hasAutoChip(r.row) && autoIco(r.row).style.color === 'var(--green)');
r = render(GREEN_PR, { auto_merge: false });
check('no chip at all when there is nothing to report', !hasAutoChip(r.row));

check('the trailing ⛙ is gone — folded into the pill',
  !render(GREEN_PR, { auto_merge: true }).row.querySelector('.automerge'));

const blockedChips = [...T.prStatusInline(GREEN_PR, BLOCKED).querySelectorAll('.pr-stat')];
const blockedLabels = blockedChips.map((n) => n.querySelector('.pr-stat-label').textContent);
check('detail chip labels the blocked state', blockedLabels.includes('Auto-merge blocked'));
check('detail chip carries the sentence as a title',
  blockedChips.some((c) => c.title === BLOCKED.message));

// #944 — the auto-rebase verdict. Distinct from auto-merge by ICON (⟲ vs ⛙),
// sharing the severity TINT scale. It exists because `prStatusJSON` never ships
// `mergeStateStatus`: a PR that is BEHIND its base renders as a fully green
// pill, so a worktree wedged in `out-of-sync-diverged` had no surface at all.
console.log('\nAuto-rebase verdict (#944):');
const STUCK = { phase: 'blocked', reason: 'out-of-sync-diverged', permanent: true,
  message: 'Crow has tried to rebase this branch 5 times; reconcile it by hand.' };
r = render(GREEN_PR, {}, undefined, STUCK);
check('stuck verdict adds a ⟲ to the pill', hasRebaseChip(r.row, false));
check('stuck ⟲ is red', rebaseIco(r.row, false).style.color === 'var(--red)');
check('the human sentence rides the pill tooltip', badge(r.row).title.includes(STUCK.message));
check('the human sentence is not sighted-only',
  badge(r.row).getAttribute('aria-label').includes(STUCK.message));
check('aria names the stuck state itself',
  /Auto-rebase stuck/.test(badge(r.row).getAttribute('aria-label')));

r = render(GREEN_PR, {}, undefined,
  { phase: 'stalled', reason: 'dirty-worktree', permanent: false, message: 'Uncommitted changes.' });
check('stalled verdict is orange, not red',
  rebaseIco(r.row, false).style.color === 'var(--orange)');
check('aria distinguishes waiting from stuck',
  /Auto-rebase waiting/.test(badge(r.row).getAttribute('aria-label')));

// Both watchers can speak at once. Order is chronological — get the branch
// current, THEN merge it — which is also what keeps `autoIco` (last icon)
// meaning "auto-merge" for every assertion above.
r = render(GREEN_PR, {}, BLOCKED, STUCK);
check('both chips render together', hasRebaseChip(r.row, true));
check('rebase chip precedes the merge chip',
  rebaseIco(r.row, true).style.color === 'var(--red)'
  && autoIco(r.row).style.color === 'var(--red)'
  && rebaseIco(r.row, true) !== autoIco(r.row));
check('aria names both verdicts', (() => {
  const a = badge(r.row).getAttribute('aria-label');
  return /Auto-rebase stuck/.test(a) && /Auto-merge blocked/.test(a);
})());

r = render({ ...GREEN_PR, is_merged: true }, {}, undefined, STUCK);
check('merged PR drops the auto-rebase chip',
  pillIcons(r.row).length === 1 && !/Auto-rebase/.test(badge(r.row).getAttribute('aria-label')));

// Silence is the default: nothing opts a PR into auto-rebase, so an absent key
// (every pre-#944 daemon, and every healthy PR) must render nothing at all.
r = render(GREEN_PR, {});
check('no ⟲ when the daemon sends no verdict', !/Auto-rebase/.test(badge(r.row).getAttribute('aria-label')));

const stuckChips = [...T.prStatusInline(GREEN_PR, undefined, false, STUCK).querySelectorAll('.pr-stat')];
check('detail chip labels the stuck state',
  stuckChips.map((n) => n.querySelector('.pr-stat-label').textContent).includes('Rebase stuck'));
check('detail chip carries the rebase sentence as a title',
  stuckChips.some((c) => c.title === STUCK.message));

console.log('\nGraceful degradation (older daemon payload / no PR status):');
r = render(undefined);
check('pill still rendered from the link', !!badge(r.row) && /#800/.test(badge(r.row).textContent));
check('no glyphs without live PR state', r.glyphs.length === 0);
r = render({ has_pr: false });
check('has_pr:false renders no glyphs', r.glyphs.length === 0);
check('has_pr:false pill uses the accent', badge(r.row).style.color === 'var(--accent)');
r = render({ has_pr: true, is_merged: false, has_blockers: false, ready_to_merge: false });
check('missing checks/review fall back to ? and ○ as .pr-ico',
  r.glyphs.join('') === '?○' && r.row.querySelectorAll('.pr-badge .ico').length === 0);

console.log('\nSession label pills:');
const LABELS = [{ name: 'bug', color: 'd73a4a' }, { name: 'web' }, { name: 'p1' }, { name: 'infra' }];
T.hideDetails = false;
r = render({ has_pr: false }, { labels: LABELS });
let pills = [...r.row.querySelectorAll('.label-pill')];
check('capped at 2 + a "+N" pill', pills.length === 3);
check('first two label names shown', pills[0].textContent === 'bug' && pills[1].textContent === 'web');
check('overflow pill reads +2', pills[2].textContent === '+2');
check('overflow pill lists the rest in its title', pills[2].getAttribute('title') === 'p1, infra');
// jsdom normalizes a hex color to rgb(); the second pill has no color and
// keeps the stylesheet default, so an empty inline color proves it wasn't set.
check('color applied when provided', pills[0].style.color === 'rgb(215, 58, 74)');
check('no inline color when the label has none', pills[1].style.color === '');
r = render({ has_pr: false }, { labels: [{ name: 'bug' }] });
check('no "+N" when nothing is hidden', r.row.querySelectorAll('.label-pill').length === 1);
r = render({ has_pr: false }, {});
check('no label row when the session has no labels', !r.row.querySelector('.label-row'));

console.log('\nExploring badge (CROW-1149):');
r = render({ has_pr: false }, { is_explore: true, ticket_badge: 'Issue #42' });
check('Exploring badge on explore session', [...r.row.querySelectorAll('.explore-badge')].some((b) => b.textContent === 'Exploring'));
r = render({ has_pr: false }, { is_explore: false, ticket_badge: 'Issue #42' });
check('no Exploring badge on a work session', r.row.querySelectorAll('.explore-badge').length === 0);

T.hideDetails = true;
r = render({ has_pr: false }, { labels: LABELS });
check('hidden under hideSessionDetails', !r.row.querySelector('.label-row'));
check('PR pill still shown under hideSessionDetails', !!badge(r.row));
T.hideDetails = false;

console.log('\nBeing reviewed badge (CROW-1310):');
r = render({ ...GREEN_PR, reviewing_by: 'ada' });
const reviewing = r.row.querySelector('.reviewing-badge');
check('sidebar row names who is reviewing', reviewing && reviewing.textContent === 'being reviewed by @ada');
r = render(GREEN_PR);
check('sidebar row omits the badge when nobody is reviewing', !r.row.querySelector('.reviewing-badge'));
const card = T.reviewCard({
  url: 'https://github.com/corveil/crow/pull/1310', repo: 'corveil/crow', pr_number: 1310,
  title: 'Label PRs', author: 'bob', kickoff_action: 'create', reviewing_by: 'ada',
});
const cardBadge = card.querySelector('.reviewing-badge');
check('review card names who is reviewing', cardBadge && cardBadge.textContent === 'being reviewed by @ada');

console.log('\nContext badge (CROW-1493):');
const ctxBadgeOf = (context, overrides) => render({ has_pr: false }, { context, ...(overrides || {}) }).row.querySelector('.ctx-badge');
// A debug-mode feature (CROW-1515): hidden while debug mode is off (the default).
T.debugMode = false;
check('debug mode off: no badge, even for a large cold context',
  !ctxBadgeOf({ tokens: 704000, max_tokens: 1000000, large: true, cache_expired: true, idle_seconds: 7200, cache_ttl_seconds: 3600 })
  && !ctxBadgeOf({ tokens: 42000, large: false }) && !ctxBadgeOf({ tokens: null, compacted_at: '2026-11-20T10:00:00Z' }));
T.debugMode = true;
check('no badge without a context', !ctxBadgeOf(null) && !ctxBadgeOf(undefined));
let cb = ctxBadgeOf({ tokens: 42000, max_tokens: 1000000, large: false, cache_expired: false, idle_seconds: 120, cache_ttl_seconds: 3600 });
check('small context reads in k, muted', cb && cb.textContent === '42k' && !cb.classList.contains('ctx-large'));
check('badge sits on the top line', cb && !!cb.closest('.row-trail'));
check('tooltip says how long the cache stays warm', cb && cb.title.includes('warm for about 58m'));
cb = ctxBadgeOf({ tokens: 512000, large: true, cache_expired: false, idle_seconds: 60, cache_ttl_seconds: 3600 });
check('large warm context is amber without "cold"', cb && cb.textContent === '512k' && cb.classList.contains('ctx-large') && !cb.classList.contains('ctx-cold'));
cb = ctxBadgeOf({ tokens: 1250000, large: true, cache_expired: true, idle_seconds: 7200, cache_ttl_seconds: 3600 });
check('large expired context says cold in its text (no hover on a phone)', cb && cb.textContent === '1.3M · cold' && cb.classList.contains('ctx-cold'));
check('aria-label carries the rebuild warning', cb && cb.getAttribute('aria-label').includes('re-writes the whole context'));
cb = ctxBadgeOf({ tokens: 30000, large: false, cache_expired: true, idle_seconds: 7200, cache_ttl_seconds: 3600 });
check('a small cold context is not flagged cold', cb && cb.textContent === '30k');
cb = ctxBadgeOf({ tokens: null, large: false, compacted_at: '2026-11-20T10:00:00Z' });
check('compacted with unknown size reads "compacted"', cb && cb.textContent === 'compacted');
cb = ctxBadgeOf({ tokens: 700000, large: true, cache_expired: true }, { kind: 'manager' });
check('Manager rows show it too', !!cb);
T.debugMode = false;

// CROW-1541: a session at its usage limit says so, and never reads as Done.
{
  const local = (h, m, dayOffset) => {
    const d = new Date(2026, 11, 2 + (dayOffset || 0), h, m, 0);
    return d;
  };
  const now = local(14, 49);
  const today = { since: local(14, 49).toISOString(), resets_at: local(18, 6).toISOString(), source: 'transcript' };
  const tomorrow = { since: today.since, resets_at: local(18, 6, 1).toISOString(), source: 'transcript' };
  const unknown = { since: today.since, resets_at: null, source: 'pane' };
  check('reset today shows only the time',
    /^Usage limit until 6:06\s?PM$/i.test(T.usageLimitLabel(today, now)));
  check('reset on another day shows the date too',
    /^Usage limit until Dec 3 6:06\s?PM$/i.test(T.usageLimitLabel(tomorrow, now)));
  check('no reset time reads just "Usage limit"', T.usageLimitLabel(unknown, now) === 'Usage limit');

  const limited = { ...SESSION, activity: 'done', usage_limit: unknown };
  const ind = T.activityIndicator(limited);
  check('indicator is the usage limit, not Done', ind.label === 'Usage limit' && ind.color === 'var(--red)');
  const row = T.sessionRow(limited);
  const ub = row.querySelector('.usage-limit-badge');
  check('row carries a usage-limit badge (text, not just color)', !!ub && ub.textContent === 'Usage limit');
  check('the usage limit is said once, not again as an activity badge',
    !row.querySelector('.activity-badge')
    && (row.textContent.match(/Usage limit/g) || []).length === 1);
  const asking = T.sessionRow({ ...limited, attention: 'permission_prompt' });
  check('a permission prompt on a limited row still gets its activity badge',
    asking.querySelector('.activity-badge')?.textContent === 'Permission'
    && !!asking.querySelector('.usage-limit-badge'));
  check('row is not tinted as done', row.style.background !== 'var(--bg-done)');
  check('row accent is not the done green', row.style.borderLeftColor !== 'var(--green)');
  check('a permission prompt still wins over the usage limit',
    T.activityIndicator({ ...limited, attention: 'permission_prompt' }).label === 'Permission');
  const plain = T.sessionRow({ ...SESSION, activity: 'done' });
  check('without usage_limit, done rows keep their tint and no badge',
    !plain.querySelector('.usage-limit-badge') && plain.style.background === 'var(--bg-done)');
}

// CROW-1540: an agent that exited to a shell reads as exited on the card —
// dot, badge and accent — instead of the last hook's Done/Working.
{
  console.log('\nagent exited (CROW-1540)');
  const exited = { ...SESSION, activity: 'done', agent_state: 'exited' };
  const ind = T.activityIndicator(exited);
  check('indicator says Agent exited, not Done', ind.label === 'Agent exited' && ind.color === 'var(--red)');
  check('an exited agent wins over a stale permission prompt',
    T.activityIndicator({ ...exited, attention: 'permission_prompt' }).label === 'Agent exited');
  const row = T.sessionRow(exited);
  const badge = row.querySelector('.agent-exited-badge');
  check('row carries an Agent exited badge (text, not just color)', !!badge && badge.textContent === 'Agent exited');
  check('it is said once, not again as an activity badge',
    !row.querySelector('.activity-badge') && (row.textContent.match(/Agent exited/g) || []).length === 1);
  check('row is not tinted as done', row.style.background !== 'var(--bg-done)');
  check('row accent is red', row.style.borderLeftColor === 'var(--red)');
  const inReview = T.sessionRow({ ...exited, status: 'inReview' });
  check('a session in review shows the badge too (auto-respond acts on those)',
    !!inReview.querySelector('.agent-exited-badge'));
  const completed = T.sessionRow({ ...exited, status: 'completed' });
  check('a completed session shows no badge', !completed.querySelector('.agent-exited-badge'));
  const idle = T.sessionRow({ ...SESSION, activity: 'done', agent_state: 'idle' });
  check('an idle agent shows no badge', !idle.querySelector('.agent-exited-badge'));
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
