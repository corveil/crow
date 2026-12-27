'use strict';
// Crow web UI — PR status glyph vocabulary shared by the sidebar pill and the
// detail header (CROW-773). Extracted from sidebar.js (CROW-1238).

function prBadgeColor(pr) {
  if (!pr || !pr.has_pr) return 'var(--accent)';
  if (pr.is_merged) return 'var(--purple)';
  if (pr.has_blockers) return 'var(--red)';
  if (pr.ready_to_merge) return 'var(--green)';
  return 'var(--accent)';
}

// What a session row's PR pill draws, for its signature (crow#1898): its color,
// its parts, and who is reviewing. Not the raw `live.pr`: GitHub reports
// `merge` as `unknown` while it recomputes, which draws nothing different.
function prBadgeView(pr, am, autoMergeEnabled, ar, ci) {
  return [prBadgeColor(pr),
    prBadgeParts(pr, am, autoMergeEnabled, ar, ci)
      .map((p) => [p.icon || p.glyph, p.color, p.a11yLabel || p.label, p.detail || null]),
    (pr && pr.reviewing_by) || null];
}

// ---------------------------------------------------------------------------
// PR status glyphs — ONE vocabulary shared by the sidebar row pill
// (`sessionRow`) and the detail header (`prStatusInline`), so the two can never
// disagree about the same PR (CROW-773).
// ---------------------------------------------------------------------------
// `icon` names an entry in ICONS: those glyphs render as monochrome SVGs that
// inherit `currentColor`, so the checkmarks tint with their label instead of
// staying black (Apple emoji ✔/✕/⚠ ignore CSS `color` — CROW-802). The
// in-progress states (checks running / needs review) carry an `icon:` too, so
// they render as crisp SVGs at the same size as the check/X instead of the
// thin unicode ◷ (CROW-863). Only the
// "none/unknown" geometric glyphs (○/?) stay text — they're already
// color-faithful and read fine faint.
// `label` is the chip text in the detail header AND the sidebar pill's
// aria-label/title; an optional `a11yLabel` overrides the latter when the
// concise chip text would be ambiguous without its (unannounced) glyph
// (CROW-846). Add it only where the two channels must diverge.
const PR_CHECKS_GLYPH = {
  passing: { glyph: '✔', icon: 'check', color: 'var(--green)', label: 'Checks pass' },
  failing: { glyph: '✕', icon: 'close', color: 'var(--red)', label: 'Checks failing' },
  pending: { glyph: '◷', icon: 'clock', color: 'var(--orange)', label: 'Checks running' },
  unknown: { glyph: '?', color: 'var(--text-muted)', label: 'No checks' },
};
const PR_REVIEW_GLYPH = {
  approved: { glyph: '✔', icon: 'check', color: 'var(--green)', label: 'Approved' },
  changesRequested: { glyph: '✕', icon: 'close', color: 'var(--red)', label: 'Changes requested' },
  reviewRequired: { glyph: '◷', icon: 'eye', color: 'var(--orange)', label: 'Needs review' },
  unknown: { glyph: '○', color: 'var(--text-muted)', label: 'No reviews' },
};
const PR_MERGED_GLYPH = { glyph: '✔', icon: 'check', color: 'var(--purple)', label: 'Merged' };
const PR_CONFLICT_GLYPH = { glyph: '⚠', icon: 'warning', color: 'var(--red)', label: 'Conflicts' };
// Auto-merge lifecycle — one FAMILY (the ⛙ merge mark), five COLORS for the
// five outcomes. Before #888 the row drew the same untinted ⛙ whether Crow was
// about to merge the PR or had permanently given up on it, so "armed" and
// "dead" were indistinguishable. Here the mark says "this is about auto-merge"
// and the color says which way it went.
// `detail` is the daemon's full sentence: too long for the chip, so it rides
// the tooltip/aria channel only (CROW-846).
const PR_AUTOMERGE_GLYPH = {
  enabled: { glyph: '⛙', icon: 'merge', color: 'var(--green)', label: 'Auto-merge on', a11yLabel: 'Auto-merge enabled' },
  merged: { glyph: '⛙', icon: 'merge', color: 'var(--purple)', label: 'Merged by Crow', a11yLabel: 'Merged by Crow' },
  stalled: { glyph: '⛙', icon: 'merge', color: 'var(--orange)', label: 'Auto-merge waiting', a11yLabel: 'Auto-merge waiting to retry' },
  blocked: { glyph: '⛙', icon: 'merge', color: 'var(--red)', label: 'Auto-merge blocked', a11yLabel: 'Auto-merge blocked' },
  off: { glyph: '⛙', icon: 'merge', color: 'var(--text-muted)', label: 'Auto-merge off', a11yLabel: 'Auto-merge watcher is off' },
};

// The auto-merge part for one row, or null when there's nothing to say.
// `am` is the live `auto_merge_state` object (absent on pre-#888 daemons);
// `enabled` is the persisted `session.auto_merge` bool, which is ALL an older
// daemon sends — so it stays the fallback rather than the primary source.
function prAutoMergeGlyph(am, enabled) {
  let base = am && am.phase && PR_AUTOMERGE_GLYPH[am.phase];
  // Crow couldn't put the PR's merge setting in force on GitHub (crow#1977).
  // On Hold that isn't a merge waiting, so it gets its own words.
  if (base && am.reason === 'setting-not-applied') {
    base = Object.assign({}, base, { label: 'Setting not applied', a11yLabel: 'Merge setting not applied on GitHub' });
  }
  if (base) return am.message ? Object.assign({}, base, { detail: am.message }) : base;
  return enabled ? PR_AUTOMERGE_GLYPH.enabled : null;
}

// Auto-rebase lifecycle (#944) — the ⟲ U-turn mark, two colors. Distinct from
// the ⛙ auto-merge family by ICON, not tint: color is the severity scale and
// both watchers share it, while the mark says which one is speaking.
//
// The reason this exists at all: `prStatusJSON` never ships `mergeStateStatus`,
// so a PR that is BEHIND its base renders as a fully green pill. Before #944 a
// worktree wedged in `out-of-sync-diverged` backed off forever with no surface
// but crowd-automation.log.
//
// No `enabled`/`off` phase on purpose — no PR opts into auto-rebase the way
// Ship opts into auto-merge, so silence is the default and a chip only
// ever means "Crow tried and couldn't".
const PR_AUTOREBASE_GLYPH = {
  stalled: { glyph: '⟲', icon: 'uturn', color: 'var(--orange)', label: 'Rebase waiting', a11yLabel: 'Auto-rebase waiting to retry' },
  blocked: { glyph: '⟲', icon: 'uturn', color: 'var(--red)', label: 'Rebase stuck', a11yLabel: 'Auto-rebase stuck — needs you' },
};

// The auto-rebase part for one row, or null when there's nothing to say. No
// persisted-bool fallback twin of `prAutoMergeGlyph`'s `session.auto_merge`:
// there is no per-PR auto-rebase opt-in, and an older daemon simply sends no key.
function prAutoRebaseGlyph(ar) {
  const base = ar && ar.phase && PR_AUTOREBASE_GLYPH[ar.phase];
  if (!base) return null;
  return ar.message ? Object.assign({}, base, { detail: ar.message }) : base;
}

function prChecksGlyph(pr) {
  const base = PR_CHECKS_GLYPH[pr.checks] || PR_CHECKS_GLYPH.unknown;
  // Failing checks carry their count when the daemon sent the names.
  if (pr.checks === 'failing' && pr.failed_checks && pr.failed_checks.length) {
    return { ...base, label: pr.failed_checks.length + ' failing' };
  }
  return base;
}

// The CI chip (crow#2007, trial flag ci.fullChip): whether the PR has ci:full
// and how its suite is doing, or where it waits for the label. Each state has
// its own icon as well as its color, since the sidebar draws only the icon.
const PR_CI_GLYPH = {
  waiting: { glyph: '⧗', icon: 'hourglass', color: 'var(--text-muted)', label: 'Waiting for ci:full' },
  next: { glyph: '≡', icon: 'queue', color: 'var(--accent)', label: 'CI queue: next' },
  updating: { glyph: '≡', icon: 'queue', color: 'var(--orange)', label: 'CI queue: updating' },
  needsYou: { glyph: '!', icon: 'warning', color: 'var(--red)', label: 'Needs you' },
  running: { glyph: '▷', icon: 'playCircle', color: 'var(--orange)', label: 'ci:full · running', a11yLabel: 'ci:full label, suite running' },
  passed: { glyph: '✔', icon: 'checkCircle', color: 'var(--green)', label: 'ci:full · passed', a11yLabel: 'ci:full label, suite passed' },
  failed: { glyph: '✕', icon: 'closeCircle', color: 'var(--red)', label: 'ci:full · failed', a11yLabel: 'ci:full label, suite failed' },
};

// A queue place ({ phase, reasons, train }) as [chip state, tooltip, words].
// The one spot that knows a queue's words. crowd's CIQueuePlace comes from the
// CI queue, or, with `train`, from the merge train (crow#1978): then the words
// are the PR's place and state on it. An unknown phase, from a newer crowd,
// reads as waiting.
function ciQueueChipState(queue) {
  const state = queue && (queue.phase === 'next' || queue.phase === 'updating') ? queue.phase : 'waiting';
  const reasons = queue && Array.isArray(queue.reasons) ? queue.reasons.filter(Boolean).join(', ') : '';
  const train = queue && queue.train;
  if (!train) return [state, reasons ? 'CI queue: ' + reasons + '.' : '', ''];
  const says = trainStateText(train.state, train.stop);
  return [train.state === 'needs_you' ? 'needsYou' : state,
    'Merge train, place ' + train.place + ' of ' + train.of + ': ' + says.toLowerCase() + (reasons ? ' (' + reasons + ')' : '')
      + '.' + (train.shadow ? ' The train only plans; it changes nothing yet.' : ''),
    'Train ' + train.place + ' of ' + train.of];
}

// The CI chip for one PR, or null. `ci` is the live row's `ci_full`, which
// crowd sends only with the flag on, for an open PR in a repo that follows the
// CI Gate convention. The label wins over the queue.
function prCIGlyph(pr, ci) {
  if (!pr || !ci || pr.is_merged || pr.is_open === false) return null;
  let state;
  let detail = '';
  const [place, placeDetail, train] = ciQueueChipState(ci.queue);
  const extra = {};
  if (!ci.label) {
    [state, detail] = [place, placeDetail];
    if (train) extra.label = train + ' · ' + trainStateText(ci.queue.train.state, ci.queue.train.stop).toLowerCase();
  } else if (ci.suite === 'passed') {
    state = 'passed';
  } else if (ci.suite === 'failed') {
    state = 'failed';
    const failed = pr.failed_checks || [];
    if (failed.length) detail = 'Failed checks: ' + failed.join(', ') + '.';
  } else {
    state = 'running';
    if (ci.suite !== 'running') detail = 'The suite has no result on this commit yet.';
  }
  const glyph = PR_CI_GLYPH[state];
  // The label's own words come first, then the place.
  if (ci.label && train) {
    extra.label = glyph.label + ' · ' + train.toLowerCase();
    extra.a11yLabel = glyph.a11yLabel + ', ' + train.toLowerCase();
    detail = [detail, placeDetail].filter(Boolean).join(' ');
  }
  if (ci.queue) extra.href = MERGE_TRAIN_ROUTE;
  if (detail) extra.detail = detail;
  return Object.assign({}, glyph, extra);
}

// Whether the CI chip already says what the checks part would: "No checks"
// that is only the missing label, or the labeled suite's own result. A red or
// pending check the suite doesn't explain keeps its part.
function ciChipCoversChecks(pr, ci) {
  if (!ci.label) return pr.checks === 'unknown' && ci.awaits_label === true;
  if (pr.checks === 'failing') return ci.suite === 'failed';
  if (pr.checks === 'pending') return ci.suite === 'running' || ci.suite === 'pending';
  return true;
}

// The checks part, the CI chip, or both: what the sidebar pill and the header
// each start with.
function prChecksParts(pr, ci) {
  const chip = prCIGlyph(pr, ci);
  if (!chip) return [prChecksGlyph(pr)];
  return ciChipCoversChecks(pr, ci) ? [chip] : [prChecksGlyph(pr), chip];
}

function prReviewGlyph(pr) {
  return PR_REVIEW_GLYPH[pr.review] || PR_REVIEW_GLYPH.unknown;
}

// "being reviewed by @x" — who set the crow/reviewing status or, from an
// older Crow, added the crow:reviewing label (CROW-1310, crow#1975).
// Shared by the sidebar row, the session header, and the review board so the
// three can't disagree about who is reviewing.
function reviewingBadge(login) {
  if (!login) return null;
  const b = el('span', 'reviewing-badge', 'being reviewed by @' + login);
  b.title = 'being reviewed by @' + login;
  return b;
}

// The ordered glyphs for a session-row PR pill, mirroring native `PRBadge`:
// merged collapses to a single check, otherwise checks + review, plus the
// conflict marker the native pill folded into its tint, then what Crow's watchers did about it. The two watcher parts go LAST so the
// pill reads left-to-right as "state of the PR, then what Crow did about it",
// with auto-rebase before auto-merge because that is the order the work
// happens in — a branch gets current, then it merges. A merged PR
// short-circuits both, because their state is history.
function prBadgeParts(pr, am, autoMergeEnabled, ar, ci) {
  if (!pr || !pr.has_pr) return [];
  if (pr.is_merged) return [PR_MERGED_GLYPH];
  const parts = [...prChecksParts(pr, ci), prReviewGlyph(pr)];
  if (pr.merge === 'conflicting') parts.push(PR_CONFLICT_GLYPH);
  const rebase = prAutoRebaseGlyph(ar);
  if (rebase) parts.push(rebase);
  const auto = prAutoMergeGlyph(am, autoMergeEnabled);
  if (auto) parts.push(auto);
  return parts;
}
