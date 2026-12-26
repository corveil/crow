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
  sdkStatusPill(s, now){ return sdkStatusPill(s, now); },
  formatElapsed(ms){ return formatElapsed(ms); },
  tickSdkElapsed(now){ return tickSdkElapsed(now); },
  get sdkTimer(){ return sdkElapsedTimer; },
  renderSidebar(){ return renderSidebar(); },
  rowSig(s){ return sessionRowSignature(s); },
  sidebarSignature(){ return sidebarSignature(); },
  set sessions(v){ sessions = v; sessionsLoaded = true; },
  get sessionsRaw(){ return sessions; },
  refreshSessions(){ return refreshSessions(); },
  // Swap module-scope functions (rpc, persistSidebarCache) for the length of a test.
  _saved: {},
  stub(o){ for (const k of Object.keys(o)) { this._saved[k] = globalThis[k]; globalThis[k] = o[k]; } },
  restoreStubs(){ for (const k of Object.keys(this._saved)) globalThis[k] = this._saved[k]; this._saved = {}; },
  prStatusInline(pr, am, enabled, ar){ return prStatusInline(pr, am, enabled, ar); },
  reviewCard(r){ return reviewCard(r); },
  ICONS,
  set live(v){ liveById = v; },
  set hideDetails(v){ uiConfig.hideSessionDetails = v; },
  set debugMode(v){ uiConfig.debugMode = v; },
  // crow#1819: the threads.inbox trial flag's pill labels.
  set inbox(v){ threadsInboxOn = v; },
  terminalStatusPill(s){ return terminalStatusPill(s); },
  // crow#1830: a parent's children, behind the threads.children trial flag.
  renderHeader(s){ return renderHeader(s); },
  childChipsView(s){ return childChipsView(s); },
  set selectionMode(v){ selectionMode = v; },
  CHILD_CHIP_LIMIT,
  __doc(){ return document; },
};
`;
const appjs = loadClientSource() + epilogue;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="sidebar"></div><div id="board"></div><div id="header"></div>
     <header id="detail-header"></header>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
// Timers are recorded, never fired: the SDK pill's ticker (#1627) is checked
// by the intervals it arms and clears, and by calling its tick by hand.
const intervals = [];
window.setInterval = (fn, ms) => { intervals.push({ fn, ms, id: intervals.length + 1, cleared: false }); return intervals.length; };
window.clearInterval = (id) => { const t = intervals.find((x) => x.id === id); if (t) t.cleared = true; };
let timeouts = 0;
window.setTimeout = () => { timeouts++; return 0; };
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
// crow#1799: the idle text comes from `last_request_at`, read when the
// tooltip is, so a row built from an older payload isn't stale.
{
  const realNow = window.Date.now;
  const t0 = Date.parse('2026-12-19T20:00:00Z');
  window.Date.now = () => t0 + 5 * 60000;
  cb = ctxBadgeOf({ tokens: 42000, large: false, cache_expired: false, last_request_at: '2026-12-19T20:00:00Z',
    idle_seconds: 1, cache_ttl_seconds: 3600 });
  check('idle text is worked out from last_request_at, not idle_seconds',
    cb && cb.title.includes('Last model call 5m ago') && cb.title.includes('warm for about 55m'));
  window.Date.now = () => t0 + 12 * 60000;
  cb.dispatchEvent(new window.Event('pointerenter'));
  check('reading the tooltip later recomputes it', cb.title.includes('Last model call 12m ago')
    && cb.getAttribute('aria-label').includes('warm for about 48m'));
  window.Date.now = realNow;
}
T.debugMode = false;

// crow#1799: `list-sessions` recomputes `context.idle_seconds` on every call.
// It must not change a row's signature (that rebuilt every row, and restarted
// every pulsing dot, on each 10 s poll), in or out of debug mode. crow#1858:
// the signature holds only what the row draws, so neither do `doing_now`, the
// exact token count or `last_request_at`; the rounded badge text and the cache
// going cold on a large context do, and only in debug mode, where it's drawn.
console.log('\nRow signature holds only what the row draws (crow#1799, crow#1858):');
{
  const ctxOf = (idle, extra) => ({ tokens: 42000, large: true, cache_expired: false,
    last_request_at: '2026-12-19T20:00:00Z', idle_seconds: idle, cache_ttl_seconds: 3600, ...(extra || {}) });
  const row = (ctx, extra) => ({ ...SESSION, context: ctx, ...(extra || {}) });
  for (const debug of [false, true]) {
    T.debugMode = debug;
    const tag = debug ? ' (debug mode)' : '';
    const a = T.rowSig(row(ctxOf(120)));
    check('two payloads differing only in idle_seconds sign the same' + tag, T.rowSig(row(ctxOf(124))) === a);
    check('a doing_now change does not change it' + tag,
      T.rowSig(row(ctxOf(120), { doing_now: 'Running the web tests' })) === a);
    check('a token count that rounds to the same text does not change it' + tag,
      T.rowSig(row(ctxOf(120, { tokens: 42300, last_request_at: '2026-12-19T20:01:00Z' }))) === a);
    check('nor does usage.used_tokens' + tag, T.rowSig(row(ctxOf(120), { usage: { used_tokens: 9001 } })) === a);
    const cold = T.rowSig(row(ctxOf(4000, { cache_expired: true })));
    const grown = T.rowSig(row(ctxOf(120, { tokens: 58000 })));
    check(debug ? 'the cache going cold changes it (debug mode)' : 'the cache going cold does not (no badge outside debug mode)',
      debug ? cold !== a : cold === a);
    check(debug ? 'a token count whose text changes changes it (debug mode)' : 'nor a bigger context (no badge)',
      debug ? grown !== a : grown === a);
  }
  T.debugMode = false;
  T.sessions = [row(ctxOf(120))];
  check('the view leaves the session data itself alone', T.sessionsRaw[0].context.idle_seconds === 120);
}


// crow#1911: how many rounds the row's PR took, debug mode only.
console.log('\nPR rounds badge (crow#1911):');
{
  const full = { review_rounds: 3, fix_rounds: 2, review_turns: 14, work_turns: 1200 };
  const setLive = (rounds) => { T.live = { 'sess-1': { pr: { has_pr: true }, pr_rounds: rounds } }; };
  const badge = (rounds, kind) => {
    setLive(rounds);
    return T.sessionRow({ ...SESSION, kind: kind || 'work' }).querySelector('.rounds-badge');
  };
  T.debugMode = false;
  check('debug mode off: no badge', !badge(full));
  setLive(full);
  const off = T.rowSig(SESSION);
  setLive({ ...full, review_rounds: 9 });
  check('debug mode off: the counts are not in the signature', T.rowSig(SESSION) === off);
  T.debugMode = true;
  for (const kind of ['work', 'review']) {
    const b = badge(full, kind);
    check('a ' + kind + ' row reads R3 · F2 on its top line', b && b.textContent === 'R3 · F2' && !!b.closest('.row-trail'));
  }
  let b = badge(full);
  check('the tooltip spells out counts and turns', b.title.includes('started on this PR: 3') && b.title.includes('to fix): 2')
    && b.title.includes('review sessions: 14') && b.title.includes('work sessions: 1,200') && !b.title.includes('not recorded'));
  setLive({ ...full, work_turns: 1201 });
  b.dispatchEvent(new window.Event('pointerenter'));
  check('hovering a kept row reads the latest turns', b.title.includes('work sessions: 1,201'));
  b = badge({ review_rounds: 4 });
  check('an unknown count is left out, and "not recorded" in the tooltip', b && b.textContent === 'R4'
    && b.title.split('not recorded').length === 4);
  b = badge({ fix_rounds: 1 });
  check('fix rounds alone', b && b.textContent === 'F1');
  check('no badge without a count', !badge(undefined) && !badge({ work_turns: 5 }));
  setLive(full);
  const sig = T.rowSig(SESSION);
  setLive({ ...full, review_turns: 15, work_turns: 1300 });
  check('turns do not change the row signature', T.rowSig(SESSION) === sig);
  setLive({ ...full, fix_rounds: 3 });
  check('a new fix round does', T.rowSig(SESSION) !== sig);
  T.debugMode = false;
  T.live = {};
}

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

// crow#1921: a review whose clone was deleted is completed, but not done.
{
  console.log('\nreview failed (crow#1921)');
  const failed = { ...SESSION, kind: 'review', status: 'completed', review_failure: 'Its checkout was deleted' };
  const badge = T.sessionRow(failed).querySelector('.review-failed-badge');
  check('a failed review says so in text', !!badge && badge.textContent === 'Review failed');
  check('its tooltip gives the reason', !!badge && badge.title.startsWith('Its checkout was deleted'));
  check('its dot is red', T.activityIndicator(failed).color === 'var(--red)');
  check('any other completed review has no badge',
    !T.sessionRow({ ...failed, review_failure: null }).querySelector('.review-failed-badge'));
}

// crow#1919: Crow stopped prompting about a review, so the row waits on you.
{
  console.log('\nreview prompts stopped (crow#1919)');
  const stop = { message: 'Crow has stopped asking.', since: '2026-12-23T00:00:00Z' };
  const stopped = { ...SESSION, status: 'inReview', activity: 'done', review_prompt_stop: stop };
  const row = T.sessionRow(stopped);
  const badge = row.querySelector('.review-stopped-badge');
  check('an in-review row says it needs you', !!badge && badge.textContent === 'Review needs you');
  check('its tooltip gives the reason', !!badge && badge.title === stop.message);
  check('its dot is orange', T.activityIndicator(stopped).color === 'var(--orange)');
  check('its accent is orange', row.style.borderLeftColor === 'var(--orange)');
  // An active SDK row draws its dot from its pill, not from activityIndicator.
  for (const unseen of [false, true]) {
    const sdk = { ...stopped, status: 'active', agent_runtime: 'sdk', activity: 'idle', unseen_completion: unseen };
    const sdkRow = T.sessionRow(sdk);
    const dot = sdkRow.querySelector('.dot');
    const which = 'an active SDK row' + (unseen ? ' with an unseen completion' : '');
    check(which + ' has the orange pulsing dot',
      dot.style.background === 'var(--orange)' && dot.classList.contains('pulse'));
    check(which + ' has the badge', !!sdkRow.querySelector('.review-stopped-badge'));
    check(which + ' without a stop does not',
      T.sessionRow({ ...sdk, review_prompt_stop: null }).querySelector('.dot').style.background !== 'var(--orange)');
  }
  check('a row with no stop has no badge',
    !T.sessionRow({ ...stopped, review_prompt_stop: null }).querySelector('.review-stopped-badge'));
  check('an exited agent is named instead',
    !T.sessionRow({ ...stopped, agent_state: 'exited' }).querySelector('.review-stopped-badge'));
}

// #1627: an active SDK session's row draws one status pill from #1621's
// `list-sessions` fields. Terminal rows keep `activityIndicator`.
{
  console.log('\nSDK status pill (#1627)');
  const NOW = new Date('2026-12-08T20:00:00Z');
  const START = new Date(NOW.getTime() - 65000).toISOString(); // 1m 05s before NOW
  const LIMIT = { since: NOW.toISOString(), resets_at: null, source: 'runtime', message: null };
  const SDK = { ...SESSION, id: 'sdk-1', links: [], agent_runtime: 'sdk', activity: 'idle',
    agent_state: 'idle', pending_request: null, doing_now: null, running_subagents: 0,
    last_error_class: null, working_since: null, latest_run_completed_at: null, unseen_completion: false };
  // Each state as the fields #1621 publishes for it, highest precedence first.
  const STATES = [
    ['Pending approval', 'var(--orange)', true, { activity: 'waiting', attention: 'permission_prompt',
      agent_state: 'waiting_permission', pending_request: { id: 'r1', kind: 'command', tool_name: 'Bash' } }],
    ['Awaiting input', 'var(--blue)', true, { activity: 'waiting', attention: 'question',
      agent_state: 'waiting_permission', pending_request: { id: 'r2', kind: 'user_input', tool_name: 'AskUserQuestion' } }],
    ['Working 1m 05s', 'var(--green)', true, { activity: 'working', agent_state: 'working', working_since: START }],
    ['Usage limit', 'var(--red)', false, { usage_limit: LIMIT, last_error_class: 'usage_limit', activity: 'waiting', agent_state: 'usage_limited' }],
    ['Failed', 'var(--red)', false, { last_error_class: 'provider_error', activity: 'waiting' }],
    ['Completed', 'var(--accent)', false, { activity: 'done', unseen_completion: true }],
  ];
  // The row as the sidebar shows it at NOW (the elapsed text is drawn from the
  // real clock at render, so tick it to NOW first).
  const sdkRow = (over) => {
    const row = T.sessionRow({ ...SDK, ...over });
    row.querySelectorAll('[data-since]').forEach((n) => {
      n.textContent = T.formatElapsed(NOW.getTime() - Date.parse(n.dataset.since));
    });
    return row;
  };
  const pills = (row) => [...row.querySelectorAll('.sdk-pill')];
  const dotOf = (row) => row.querySelector('.row-trail .dot');

  for (const [label, color, pulse, fields] of STATES) {
    const p = T.sdkStatusPill({ ...SDK, ...fields }, NOW);
    const row = sdkRow(fields);
    const only = pills(row);
    check(`${label}: one pill, labelled in text`, only.length === 1 && only[0].textContent === label);
    check(`${label}: pill and dot share the color`, p.color === color && only[0].style.color === color
      && dotOf(row).style.background === color);
    check(`${label}: ${pulse ? 'pulses' : 'steady'}`, !!p.pulse === pulse
      && dotOf(row).classList.contains('pulse') === pulse && only[0].classList.contains('pulse') === pulse);
    check(`${label}: no activity badge on an SDK row`, !row.querySelector('.activity-badge'));
  }

  console.log('\nprecedence: for each pair set at once, the higher wins');
  for (let i = 0; i < STATES.length; i++) {
    for (let j = i + 1; j < STATES.length; j++) {
      // The lower state's fields first; where both set `activity`, the higher
      // one's value is the one crowd would publish.
      const both = { ...STATES[j][3], ...STATES[i][3] };
      const row = sdkRow(both);
      // A usage limit is not Working, as in the Working section (crow#1979).
      const top = i === 2 && j === 3 ? STATES[3][0] : STATES[i][0];
      check(`${top} over ${STATES[top === STATES[i][0] ? j : i][0]}`,
        pills(row).length === 1 && pills(row)[0].textContent === top);
    }
  }
  check('a usage-limited row says it once, in the pill',
    (sdkRow(STATES[3][3]).textContent.match(/Usage limit/g) || []).length === 1
    && !sdkRow(STATES[3][3]).querySelector('.usage-limit-badge'));
  check('the usage-limit label is the existing one, reset time included',
    T.sdkStatusPill({ ...SDK, usage_limit: { ...LIMIT, resets_at: '2026-12-08T23:00:00Z' } }, NOW).label
      === T.usageLimitLabel({ ...LIMIT, resets_at: '2026-12-08T23:00:00Z' }, NOW));
  check('an approval on a usage-limited row keeps the usage-limit badge beside its pill', (() => {
    const row = sdkRow({ ...STATES[3][3], ...STATES[0][3] });
    return pills(row)[0].textContent === 'Pending approval' && !!row.querySelector('.usage-limit-badge');
  })());

  console.log('\nagent exited');
  const EXITED = { agent_state: 'exited', activity: 'idle' };
  let row = sdkRow(EXITED);
  check('an exited agent reads Agent exited, red, said once',
    pills(row).length === 1 && pills(row)[0].textContent === 'Agent exited'
    && dotOf(row).style.background === 'var(--red)' && !row.querySelector('.agent-exited-badge')
    && (row.textContent.match(/Agent exited/g) || []).length === 1);
  check('a request the exited agent left open is stale: Agent exited wins',
    pills(sdkRow({ ...STATES[0][3], ...EXITED, attention: undefined }))[0].textContent === 'Agent exited'
    && pills(sdkRow({ ...STATES[1][3], ...EXITED, attention: undefined }))[0].textContent === 'Agent exited');
  check('Agent exited over an unseen completion',
    pills(sdkRow({ ...STATES[5][3], ...EXITED }))[0].textContent === 'Agent exited');

  // crow#1818: crowd parked the idle runner. It reads `idle`, and even a row
  // that still says `exited` (an older crowd) draws no Agent exited pill.
  console.log('\nparked runner');
  const PARKED_AT = '2026-12-20T10:00:00.000Z';
  row = sdkRow({ agent_state: 'idle', activity: 'done', parked_at: PARKED_AT });
  check('a parked session shows no Agent exited pill',
    pills(row).every(p => p.textContent !== 'Agent exited') && dotOf(row).style.background !== 'var(--red)');
  check('parked_at wins over an exited agent_state',
    T.sdkStatusPill({ ...SDK, ...EXITED, parked_at: PARKED_AT }, NOW) === null
    && !T.sessionRow({ ...SESSION, ...EXITED, parked_at: PARKED_AT }).querySelector('.agent-exited-badge'));

  console.log('\nidle, interrupted and seen');
  row = sdkRow({});
  check('an idle SDK row has no pill and a plain green dot',
    pills(row).length === 0 && dotOf(row).style.background === 'var(--green)' && !dotOf(row).classList.contains('pulse'));
  check('sdkStatusPill returns null for an idle row', T.sdkStatusPill(SDK, NOW) === null);
  check('an interrupted run after a failure is idle: last_error_class alone is not Failed',
    T.sdkStatusPill({ ...SDK, last_error_class: 'provider_error', activity: 'idle' }, NOW) === null);
  row = sdkRow({ activity: 'done', unseen_completion: false });
  check('a completion already seen shows no pill and no done tint',
    pills(row).length === 0 && row.style.background !== 'var(--bg-done)');
  row = sdkRow(STATES[5][3]);
  check('an unseen completion tints the row as done', row.style.background === 'var(--bg-done)'
    && row.style.borderLeftColor === 'var(--green)');
  row = sdkRow(STATES[0][3]);
  check('a pending request takes the attention wash', row.style.background === 'var(--attention-wash)'
    && row.style.borderLeftColor === 'var(--orange)');
  check('a failed run takes the red accent', sdkRow(STATES[4][3]).style.borderLeftColor === 'var(--red)');

  console.log('\nelapsed time');
  check('formatElapsed: 45s, 1m 05s, 2h 03m, never negative',
    T.formatElapsed(45000) === '45s' && T.formatElapsed(65000) === '1m 05s'
    && T.formatElapsed((2 * 3600 + 3 * 60 + 9) * 1000) === '2h 03m' && T.formatElapsed(-5000) === '0s');
  row = sdkRow(STATES[2][3]);
  const since = row.querySelector('.sdk-pill [data-since]');
  check('the elapsed node carries the run start, not the row data', !!since && since.dataset.since === START);
  check('a working row with no start time reads plain Working',
    pills(sdkRow({ activity: 'working' }))[0].textContent === 'Working'
    && !sdkRow({ activity: 'working' }).querySelector('[data-since]'));

  console.log('\none ticker, no rebuild');
  const root = window.document.getElementById('sidebar');
  const armed = () => intervals.filter((t) => t.ms === 1000 && !t.cleared);
  T.sessions = [{ ...SDK, ...STATES[2][3] }];
  T.renderSidebar();
  const node = root.querySelector('.sdk-pill [data-since]');
  const rowNode = node && node.closest('.session-row');
  check('a working row arms one 1 s ticker', !!node && armed().length === 1);
  const sigBefore = T.rowSig(T.sessionsRaw[0]);
  T.tickSdkElapsed(NOW.getTime() + 5000);
  check('a tick rewrites the time in place', node.textContent === '1m 10s' && rowNode.isConnected);
  T.tickSdkElapsed(NOW.getTime() + 6000);
  check('the time is not row data: the signature does not change', T.rowSig(T.sessionsRaw[0]) === sigBefore);
  T.renderSidebar();
  check('so the next render keeps the same row node', root.querySelector('.session-row') === rowNode
    && node.textContent === '1m 11s');
  T.sessions = [{ ...SDK, ...STATES[2][3] }, { ...SDK, id: 'sdk-2', name: 'second', ...STATES[2][3] }];
  T.renderSidebar();
  check('two working rows still share the one ticker',
    root.querySelectorAll('[data-since]').length === 2 && armed().length === 1);
  T.tickSdkElapsed(NOW.getTime() + 5000);
  check('one tick updates both', [...root.querySelectorAll('[data-since]')].every((n) => n.textContent === '1m 10s'));

  let hidden = false;
  Object.defineProperty(window.document, 'hidden', { configurable: true, get: () => hidden });
  hidden = true;
  window.document.dispatchEvent(new window.Event('visibilitychange'));
  check('a hidden page stops the ticker', armed().length === 0);
  hidden = false;
  window.document.dispatchEvent(new window.Event('visibilitychange'));
  check('showing the page again restarts it', armed().length === 1);

  T.sessions = [{ ...SDK, ...STATES[5][3] }];
  T.renderSidebar();
  T.tickSdkElapsed(NOW.getTime());
  check('with no working row left, the next tick stops the ticker', armed().length === 0);
  T.renderSidebar();
  check('a row that is not working arms nothing', armed().length === 0);
  T.sessions = [];
  T.renderSidebar();

  console.log('\nsubagents');
  row = sdkRow({ ...STATES[2][3], running_subagents: 2 });
  const sub = row.querySelector('.subagent-badge');
  check('running subagents show the bot icon and the count',
    !!sub && iconKind(sub.querySelector('.ico')) === 'bot' && sub.textContent === '2');
  check('labelled "2 subagents running" for hover and screen readers',
    sub.title === '2 subagents running' && sub.getAttribute('aria-label') === '2 subagents running');
  check('"1 subagent running" for one',
    sdkRow({ ...STATES[2][3], running_subagents: 1 }).querySelector('.subagent-badge').getAttribute('aria-label')
      === '1 subagent running');
  check('no badge with none running', !sdkRow(STATES[2][3]).querySelector('.subagent-badge'));
  check('the badge sits on the badge line beside the pill',
    sub.parentNode === row.querySelector('.sdk-pill').parentNode && sub.parentNode.classList.contains('row-badges'));
  check('no badge once the agent exited', !sdkRow({ ...EXITED, running_subagents: 3 }).querySelector('.subagent-badge'));

  console.log('\nthe hold is crowd’s, not the browser’s');
  // crowd holds `working` for 2 s after a run ends, then publishes the next
  // state. The pill draws each payload as it comes: the payload after the
  // held one shows the next state at once, and drawing schedules nothing.
  const before = timeouts;
  // `last_error_class` outlives a failed run into the next one, so a run
  // after a failure (or crowd's hold after an interrupted one) still reads Working.
  const held = T.sdkStatusPill({ ...SDK, ...STATES[2][3], last_error_class: 'provider_error' }, NOW);
  check('a working payload reads Working, even with an earlier failure on record', held.kind === 'working');
  check('the next payload shows Completed at once',
    pills(sdkRow(STATES[5][3]))[0].textContent === 'Completed');
  check('and Failed at once', pills(sdkRow(STATES[4][3]))[0].textContent === 'Failed');
  check('a request published during a run shows at once',
    pills(sdkRow({ ...STATES[2][3], ...STATES[0][3] }))[0].textContent === 'Pending approval');
  check('drawing a row schedules no timeout (no second hold)', timeouts === before);

  console.log('\nterminal rows are unchanged');
  const term = { ...SESSION, activity: 'working' };
  row = T.sessionRow(term);
  check('a terminal working row still draws through activityIndicator',
    row.querySelector('.activity-badge')?.textContent === T.activityIndicator(term).label
    && dotOf(row).style.background === T.activityIndicator(term).color && !row.querySelector('.sdk-pill'));
  check('a terminal row ignores SDK-shaped fields',
    !T.sessionRow({ ...term, pending_request: { kind: 'command' }, running_subagents: 2, unseen_completion: true })
      .querySelector('.sdk-pill, .subagent-badge'));
  check('an SDK session in review keeps the status dot, no pill',
    !T.sessionRow({ ...SDK, ...STATES[5][3], status: 'inReview' }).querySelector('.sdk-pill'));

  console.log('\nCSS');
  const sheet = new JSDOM(`<style>${fs.readFileSync(require.resolve('../Sources/CrowDaemon/Resources/web/app.css'), 'utf8')}</style>`)
    .window.document.styleSheets[0];
  const rules = Array.from(sheet.cssRules);
  const pulseRule = rules.find((r) => r.selectorText === '.sdk-pill.pulse .sdk-pill-dot');
  check('the pill dot uses the existing pulse', !!pulseRule && /crow-pulse/.test(pulseRule.style.animation));
  const reduced = rules.filter((r) => r.media && /prefers-reduced-motion:\s*reduce/.test(r.media.mediaText))
    .flatMap((r) => Array.from(r.cssRules));
  check('no animation under prefers-reduced-motion: reduce',
    reduced.some((r) => /\.sdk-pill\.pulse \.sdk-pill-dot/.test(r.selectorText) && /\.dot\.sdk-dot\.pulse/.test(r.selectorText)
      && r.style.animation === 'none'));
  const badgeLine = rules.find((r) => r.selectorText === '.row-badges');
  check('the badge line wraps rather than truncating the pill', !!badgeLine && badgeLine.style.getPropertyValue('flex-wrap') === 'wrap'
    && !rules.some((r) => /sdk-pill|subagent-badge/.test(r.selectorText || '')
      && (r.style.getPropertyValue('text-overflow') === 'ellipsis' || r.style.getPropertyValue('white-space') === 'nowrap')));

  // crow#1819: with the threads.inbox trial flag on, the pills read as the
  // sidebar's inbox does, on SDK and terminal rows alike.
  console.log('\ninbox pills (crow#1819)');
  T.inbox = true;
  const PLAN = { activity: 'waiting', attention: 'permission_prompt', agent_state: 'waiting_permission',
    pending_request: { id: 'r9', kind: 'plan', tool_name: 'ExitPlanMode' } };
  const inboxCases = [
    ['an approval', STATES[0][3], 'Needs you', 'var(--orange)', /^Needs you: approve Bash$/],
    ['a plan', PLAN, 'Plan ready', 'var(--orange)', /plan for you to approve/],
    ['a question', STATES[1][3], 'Needs you', 'var(--orange)', /asked you a question/],
    ['a run', STATES[2][3], 'Working 1m 05s', 'var(--green)', /Working/],
    ['a failed run', STATES[4][3], 'Failed', 'var(--red)', /failed/],
    ['an unseen completion', STATES[5][3], 'Unread', 'var(--accent)', /since you last opened it/],
  ];
  for (const [what, fields, label, color, title] of inboxCases) {
    const p = T.sdkStatusPill({ ...SDK, ...fields }, NOW);
    const r = sdkRow(fields);
    check(`SDK, ${what}: "${label}"`, pills(r).length === 1 && pills(r)[0].textContent === label
      && p.color === color && dotOf(r).style.background === color && title.test(p.title));
  }
  check('a plan takes the needs-you accent and wash', (() => {
    const r = sdkRow(PLAN);
    return r.style.borderLeftColor === 'var(--orange)' && r.style.background === 'var(--attention-wash)';
  })());
  check('a plan is still an approval with the flag off', (() => {
    T.inbox = false;
    const label = pills(sdkRow(PLAN))[0].textContent;
    T.inbox = true;
    return label === 'Pending approval';
  })());
  check('Needs you over Working, Plan ready over Unread',
    pills(sdkRow({ ...STATES[2][3], ...STATES[0][3] }))[0].textContent === 'Needs you'
    && pills(sdkRow({ ...STATES[5][3], ...PLAN }))[0].textContent === 'Plan ready');

  const TERM = { ...SESSION, links: [], agent_runtime: 'terminal', activity: 'idle', last_prompt_at: START };
  const termCases = [
    ['a permission prompt', { activity: 'waiting', attention: 'permission_prompt' }, 'Needs you', /waiting for your permission/],
    ['a question', { activity: 'waiting', attention: 'question' }, 'Needs you', /asked you a question/],
    ['a turn', { activity: 'working' }, 'Working 1m 05s', /Working/],
  ];
  for (const [what, fields, label, title] of termCases) {
    const r = sdkRow({ ...TERM, ...fields });
    check(`terminal, ${what}: "${label}", no activity badge`, pills(r).length === 1
      && pills(r)[0].textContent === label && title.test(pills(r)[0].title) && !r.querySelector('.activity-badge')
      && dotOf(r).style.background === pills(r)[0].style.color && dotOf(r).classList.contains('pulse'));
  }
  check('terminal Working with no prompt time reads plain Working',
    pills(sdkRow({ ...TERM, activity: 'working', last_prompt_at: null }))[0].textContent === 'Working');
  const termDone = sdkRow({ ...TERM, activity: 'done' });
  check('terminal Done keeps its old badge, no pill',
    !pills(termDone).length && termDone.querySelector('.activity-badge').textContent === 'Done');
  const termExited = sdkRow({ ...TERM, activity: 'working', agent_state: 'exited', attention: 'question' });
  check('an exited terminal agent keeps its Agent exited badge, no pill',
    !pills(termExited).length && !!termExited.querySelector('.agent-exited-badge'));
  check('a terminal usage limit keeps its badge, no pill',
    !pills(sdkRow({ ...TERM, activity: 'working', usage_limit: LIMIT })).length);
  check('a terminal Manager keeps its dot alone',
    !pills(sdkRow({ ...TERM, kind: 'manager', activity: 'working' })).length);
  check('a terminal session in review draws no pill',
    !pills(sdkRow({ ...TERM, status: 'inReview', attention: 'question' })).length);
  T.inbox = false;
  check('flag off: a terminal row draws no pill',
    !pills(sdkRow({ ...TERM, activity: 'working', attention: 'question' })).length
    && sdkRow({ ...TERM, attention: 'question' }).querySelector('.activity-badge').textContent === 'Question');
  check('flag off: the SDK labels are the old ones',
    pills(sdkRow(STATES[5][3]))[0].textContent === 'Completed' && pills(sdkRow(STATES[1][3]))[0].textContent === 'Awaiting input');
}


// crow#1830: with the threads.children trial flag on, a parent's row carries
// `children`. The row and the session header draw one chip per child after the
// parent's own PR badge, and an SDK parent whose own run ended reads Waiting on
// N while a child is live. With the flag off there is no key.
{
  console.log('\nchildren chips (crow#1830)');
  const NOW = new Date('2026-12-08T20:00:00Z');
  const childPR = (n, state, over) => ({ label: 'PR #' + n, url: 'https://github.com/corveil/crow/pull/' + n,
    state, checks: 'passing', review: 'approved', merge: 'mergeable', ready_to_merge: state === 'open',
    has_blockers: false, failed_checks: [], ...(over || {}) });
  const MERGED = { id: 'c-merged', name: 'child-merged', status: 'completed', pill: null,
    pr: childPR(901, 'merged', { merge: 'merged', ready_to_merge: false }) };
  const FAILING = { id: 'c-failing', name: 'child-failing', status: 'active', pill: 'working',
    pr: childPR(902, 'open', { checks: 'failing', review: 'reviewRequired', ready_to_merge: false,
      has_blockers: true, failed_checks: ['lint'] }) };
  const NO_PR = { id: 'c-nopr', name: 'child-no-pr', status: 'active', pill: 'working', pr: null };
  const UNREAD = { id: 'c-unread', name: 'child-unread', status: 'active', pill: null, pr: childPR(903, null) };
  const PARENT = { ...SESSION, id: 'parent-1', name: 'parent',
    links: [{ label: '#800', url: 'https://github.com/corveil/crow/pull/800', type: 'pr' }],
    children: [MERGED, FAILING, NO_PR] };
  T.live = { 'parent-1': { pr: { has_pr: true, checks: 'passing', review: 'approved', merge: 'mergeable',
    is_merged: false, has_blockers: false, ready_to_merge: true, failed_checks: [] } } };
  const chipsOf = (root) => [...root.querySelectorAll('.child-chip')];
  const row = T.sessionRow(PARENT);
  const chips = chipsOf(row);
  check('one chip per child, oldest first as listed', chips.length === 3
    && chips.map((c) => c.dataset.childId).join(' ') === 'c-merged c-failing c-nopr');
  const badges = [...row.querySelector('.row-badges').children];
  check('the chips come after the parent\'s own PR badge', badges.indexOf(row.querySelector('.pr-badge'))
    < badges.indexOf(row.querySelector('.child-chips')));
  check('a merged child\'s chip is its badge: purple, one check', chips[0].textContent === 'PR #901'
    && chips[0].style.color === 'var(--purple)' && chips[0].querySelectorAll('.ico, .pr-ico').length === 1);
  check('a failing child\'s chip is red with its checks and review glyphs', chips[1].style.color === 'var(--red)'
    && chips[1].style.borderColor === 'var(--red)' && chips[1].querySelectorAll('.ico, .pr-ico').length === 2);
  check('a PR chip\'s tooltip names the child and says what its badge says',
    /^child-failing\nPR #902, 1 failing, Needs review\nWorking$/.test(chips[1].title));
  check('a PR chip is set apart from the parent\'s own badge', chips[1].classList.contains('child-chip-pr')
    && !chips[1].classList.contains('pr-badge'));
  check('a child with no PR yet is a plain chip with its pill', chips[2].classList.contains('child-chip-plain')
    && chips[2].textContent === 'Working' && chips[2].style.color === 'var(--green)'
    && chips[2].classList.contains('pulse') && !!chips[2].querySelector('.sdk-pill-dot')
    && /^child-no-pr\nNo PR yet · Working$/.test(chips[2].title));
  check('a chip has a spelled-out label for a screen reader',
    chips[2].getAttribute('aria-label') === 'Open child-no-pr, No PR yet · Working');
  const unread = chipsOf(T.sessionRow({ ...PARENT, children: [UNREAD] }))[0];
  check('a PR Crow hasn\'t read yet is a plain-colored PR chip', unread.textContent === 'PR #903'
    && unread.style.color === 'var(--accent)' && !unread.querySelector('.ico, .pr-ico'));
  const paused = chipsOf(T.sessionRow({ ...PARENT, children: [{ ...NO_PR, status: 'paused', pill: null }] }))[0];
  check('a child with no PR and no pill says its status', paused.textContent === 'No PR yet'
    && /Paused$/.test(paused.title));
  const nested = chipsOf(T.sessionRow({ ...PARENT, children: [{ ...NO_PR, pill: 'waiting_children' }] }))[0];
  check('a child waiting on children of its own says so', nested.textContent === 'Waiting on children'
    && nested.style.color === 'var(--text-secondary)' && /No PR yet · Waiting on children$/.test(nested.title));

  // A click opens the child, not the parent.
  let opened = [];
  T.stub({ selectSession: (id) => { opened.push(id); } });
  chips[1].click();
  check('clicking a chip opens its child, and only its child', opened.join(' ') === 'c-failing');
  opened = [];
  T.selectionMode = true;
  const selecting = T.sessionRow(PARENT);
  chipsOf(selecting)[1].click();
  T.selectionMode = false;
  check('in select mode a chip click is the row\'s, not the child\'s', !opened.includes('c-failing'));

  // Past four, the rest fold into "+N", whose menu lists them.
  const many = [1, 2, 3, 4, 5, 6].map((i) => ({ id: 'k' + i, name: 'kid-' + i, status: 'active',
    pill: i === 6 ? 'question' : null, pr: i % 2 ? childPR(910 + i, 'open') : null }));
  // The menu reads the parent from the latest poll, as a kept row's handlers do.
  T.sessions = [{ ...PARENT, children: many }];
  const big = T.sessionRow({ ...PARENT, children: many });
  const more = big.querySelector('.child-chips-more');
  check('past four children, four chips and a "+N"', chipsOf(big).length === T.CHILD_CHIP_LIMIT
    && !!more && more.textContent === '+2');
  check('"+N" names the folded children and their states', more.title === '2 more: kid-5 (Idle), kid-6 (Awaiting input)');
  opened = [];
  more.click();
  const menu = [...T.__doc().querySelectorAll('.child-chips-menu .ctx-item')];
  check('"+N" opens a menu of the rest', menu.map((n) => n.textContent).join(' | ')
    === 'kid-5 · PR #915 · Idle | kid-6 · Awaiting input');
  menu[1] && menu[1].click();
  check('picking one opens that child', opened.join(' ') === 'k6');
  T.restoreStubs();

  check('no children key, no chips', !T.sessionRow(SESSION).querySelector('.child-chips')
    && T.childChipsView(SESSION) === null);
  check('an empty list draws nothing', !T.sessionRow({ ...SESSION, children: [] }).querySelector('.child-chips'));
  check('a child\'s change is in the parent row\'s signature',
    T.rowSig(PARENT) !== T.rowSig({ ...PARENT, children: [MERGED, { ...FAILING, pill: 'question' }, NO_PR] }));

  console.log('\nWaiting on N (crow#1830)');
  const SDK_PARENT = { ...PARENT, agent_runtime: 'sdk', activity: 'idle', agent_state: 'idle',
    pending_request: null, last_error_class: null, unseen_completion: false };
  const pillOf = (over) => T.sdkStatusPill({ ...SDK_PARENT, ...over }, NOW);
  const idle = pillOf({});
  check('an idle SDK parent with live children reads Waiting on N (the completed one doesn\'t count)',
    idle && idle.kind === 'waiting_children' && idle.label === 'Waiting on 2' && !idle.pulse);
  check('its tooltip lists the live children and their states',
    /2 child sessions are still going:\nchild-failing: Working\nchild-no-pr: Working$/.test(idle.title));
  const sidebarRow = T.sessionRow({ ...SDK_PARENT });
  check('the row draws it as its pill, the dot taking its color',
    sidebarRow.querySelector('.sdk-pill').textContent === 'Waiting on 2'
    && sidebarRow.querySelector('.row-trail .dot').style.background === idle.color);
  check('it stands in for an unseen completion', pillOf({ activity: 'done', unseen_completion: true }).label === 'Waiting on 2');
  check('once the last child finishes, the unseen completion shows',
    pillOf({ activity: 'done', unseen_completion: true,
      children: [MERGED, { ...FAILING, status: 'completed' }, { ...NO_PR, status: 'archived' }] }).label === 'Completed');
  check('and an idle parent with no live child is idle', pillOf({ children: [MERGED] }) === null);
  check('one live child reads Waiting on 1', pillOf({ children: [NO_PR] }).label === 'Waiting on 1'
    && /1 child session is still going/.test(pillOf({ children: [NO_PR] }).title));
  check('a paused or in-review child is live', pillOf({ children: [{ ...NO_PR, status: 'paused' },
    { ...FAILING, status: 'inReview' }] }).label === 'Waiting on 2');
  check('its own Working wins', pillOf({ activity: 'working', agent_state: 'working' }).kind === 'working');
  check('its own approval and question win', pillOf({ activity: 'waiting',
    pending_request: { id: 'r', kind: 'command', tool_name: 'Bash' } }).kind === 'approval'
    && pillOf({ activity: 'waiting', pending_request: { id: 'r', kind: 'user_input' } }).kind === 'question');
  check('a failed run wins', pillOf({ activity: 'waiting', last_error_class: 'provider_error' }).kind === 'failed');
  check('flag off (no children key): Completed as before',
    T.sdkStatusPill({ ...SDK_PARENT, children: undefined, activity: 'done', unseen_completion: true }, NOW).label === 'Completed');
  check('a terminal parent keeps its row as it was', !T.sessionRow({ ...PARENT, activity: 'idle' })
    .querySelector('.sdk-pill'));
  check('a live child whose run finished unseen reads Run finished, not Completed',
    /\nchild-no-pr: Run finished$/.test(pillOf({ children: [{ ...NO_PR, pill: 'completed' }] }).title));

  // crowd holds an In review or Paused parent the same way, so it says so too.
  for (const [status, color] of [['inReview', 'var(--accent)'], ['paused', 'var(--yellow)']]) {
    const held = T.sessionRow({ ...SDK_PARENT, status });
    const pill = held.querySelector('.sdk-pill');
    check(status + ': an SDK parent with live children reads Waiting on N', !!pill && pill.textContent === 'Waiting on 2'
      && /still going/.test(pill.title));
    check(status + ': its dot keeps the status color', held.querySelector('.row-trail .dot').style.background === color);
    check(status + ': with its own run going, no pill', !T.sessionRow({ ...SDK_PARENT, status, activity: 'working',
      agent_state: 'working' }).querySelector('.sdk-pill'));
    check(status + ': with no live child, no pill', !T.sessionRow({ ...SDK_PARENT, status, children: [MERGED] })
      .querySelector('.sdk-pill'));
    check(status + ': a terminal parent draws none', !T.sessionRow({ ...PARENT, status }).querySelector('.sdk-pill'));
  }
  check('a completed SDK parent draws none', !T.sessionRow({ ...SDK_PARENT, status: 'completed' })
    .querySelector('.sdk-pill'));

  console.log('\nsession header chips (crow#1830)');
  T.sessions = [PARENT];
  T.renderHeader(PARENT);
  const header = T.__doc().getElementById('detail-header');
  const hchips = chipsOf(header);
  check('the header shows the same chips', hchips.length === 3
    && hchips.map((c) => c.textContent).join(' | ') === 'PR #901 | PR #902 | Working');
  const headerRow = header.querySelector('.header-row');
  const hkids = [...headerRow.children];
  check('after the parent\'s own PR status', headerRow.querySelector('.pr-inline')
    ? hkids.indexOf(headerRow.querySelector('.pr-inline')) < hkids.indexOf(headerRow.querySelector('.child-chips'))
    : hkids.indexOf(headerRow.querySelector('.link-pr')) < hkids.indexOf(headerRow.querySelector('.child-chips')));
  opened = [];
  T.stub({ selectSession: (id) => { opened.push(id); } });
  hchips[2].click();
  T.restoreStubs();
  check('a header chip opens its child', opened.join(' ') === 'c-nopr');
  T.renderHeader(SESSION);
  check('a session with no children has none in its header',
    !T.__doc().getElementById('detail-header').querySelector('.child-chips'));
  T.live = {};
}

// …and refreshSessions doesn't count an idle-only poll as a change, so it
// doesn't rewrite the sidebar cache every 10 s.
(async () => {
  console.log('\nrefreshSessions ignores idle_seconds (crow#1799):');
  const ctxOf = (idle) => ({ tokens: 42000, large: false, last_request_at: '2026-12-19T20:00:00Z', idle_seconds: idle });
  let reply = [{ ...SESSION, context: ctxOf(120) }];
  let persisted = 0;
  T.stub({
    rpc: async (method) => (method === 'list-sessions' ? { sessions: reply } : {}),
    persistSidebarCache: () => { persisted++; },
  });
  await T.refreshSessions();
  const base = persisted;
  reply = [{ ...SESSION, context: ctxOf(130) }];
  await T.refreshSessions();
  check('an idle-only poll does not rewrite the sidebar cache', persisted === base);
  check('but the session data is still the latest', T.sessionsRaw[0].context.idle_seconds === 130);
  reply = [{ ...SESSION, context: ctxOf(140), doing_now: 'Building' }];
  await T.refreshSessions();
  check('a real change does rewrite it', persisted === base + 1);
  T.restoreStubs();
})().then(finish, (e) => { console.log('FATAL', e); process.exit(2); });

function finish() {
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
}
