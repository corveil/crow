'use strict';
// Crow web UI — What a session needs you for, and which of the sidebar's four
// sections that puts it in (crow#1987): Needs you, Working, Later, Done.
//
// crowd decides what a session needs you for (`SessionNeeds`) and sends it on
// each `list-sessions` row as `needs_you`: `[{kind, message, since}]`, most
// urgent first. The page never works that out again. It only leaves out what
// you have just answered or put away here, until crowd's next row says so too.
//
// The Needs you heading, the Inbox and the Inbox's count all read
// `sessionNeeds`, so they count the same sessions.

const NEEDS_TITLE = 'Needs you';
const WORKING_TITLE = 'Working';
const LATER_TITLE = 'Later';
const DONE_TITLE = 'Done';
// The sidebar's headings, in order. There are no others.
const SECTION_TITLES = [NEEDS_TITLE, WORKING_TITLE, LATER_TITLE, DONE_TITLE];

// The kinds an open request answers for.
const REQUEST_NEEDS = new Set(['question', 'approval', 'plan']);

// Whether what `need` asks was answered or put away in this browser.
function needAnsweredHere(s, need) {
  if (REQUEST_NEEDS.has(need.kind)) return s.agent_runtime === 'sdk' && inboxRequestsAnswered(s);
  if (need.kind === 'merge_ask') return mergeSettingBusy.has(s.id);
  if (need.kind === 'second_pr') {
    const offers = inboxSessionOffers(s);
    return offers.length > 0 && offers.every((o) => inboxOfferSettled.has(inboxOfferKey(s.id, o.url)));
  }
  // An AWS sign-in the session waits on comes first. Its own entry, which is no
  // session's, names the release, so the two count once (crow#2017).
  if (need.kind === 'release') return releaseAwsWaits(s.id).length > 0;
  return false;
}

// What `s` needs you for now, most urgent first.
function sessionNeeds(s) {
  if (!s || !Array.isArray(s.needs_you)) return [];
  return s.needs_you.filter((n) => n && n.kind && !needAnsweredHere(s, n));
}

function hasNeed(s, kind) { return sessionNeeds(s).some((n) => n.kind === kind); }

// The heading `s` belongs under on its own. Its family can move it
// (groupSessions). A finished session can still need you: a review that failed,
// or a release that others wait for.
function sessionSection(s) {
  const needs = sessionNeeds(s).length > 0;
  if (isTerminal(s)) return needs ? NEEDS_TITLE : DONE_TITLE;
  if (snoozedInSidebar(s)) return LATER_TITLE;
  return needs ? NEEDS_TITLE : WORKING_TITLE;
}

function needsYou(s) { return sessionSection(s) === NEEDS_TITLE; }

// The session's state in one word, for the header's badge and the switcher's
// card. An idle session is under Working, and says Idle.
function sessionStateView(s) {
  switch (sessionSection(s)) {
    case NEEDS_TITLE: return { word: 'Needs you', color: 'var(--orange)', title: sessionNeeds(s).map((n) => n.message).join('\n') };
    case LATER_TITLE: return { word: 'Later', color: 'var(--text-secondary)', title: (snoozeBadgeView(s) || {}).title || '' };
    case DONE_TITLE: return { word: 'Done', color: 'var(--accent)', title: '' };
    default: return readsWorking(s, Date.now()) || waitingOnChildren(s)
      ? { word: 'Working', color: 'var(--green)', title: '' }
      : { word: 'Idle', color: 'var(--text-secondary)', title: 'Nothing is running, and nothing waits on you' };
  }
}

function sessionStateBadge(s) {
  const view = sessionStateView(s);
  const badge = el('span', 'status-badge', view.word);
  badge.style.color = view.color;
  if (view.title) badge.title = view.title;
  return badge;
}

// The row's `attention`, less one that only says the agent is at its prompt
// (Grok passes its own through), which asks for nothing.
function attentionOf(s) {
  const type = (s && s.attention) || null;
  return type && !/idle/i.test(type) ? type : null;
}

// The SDK request the agent waits on, unless it was answered here.
function openRequest(s) {
  return s && s.pending_request && !inboxRequestsAnswered(s) ? s.pending_request : null;
}

// The agent itself waits on you, whatever its PR does: a question, an
// approval, or a review Crow stopped prompting about (crow#1919).
function agentWaits(s) {
  return !!(attentionOf(s) || openRequest(s)) || reviewPromptStopped(s);
}

// The needs a row says in a badge of its own: the ones its pill, its PR badge
// or another badge doesn't already spell out.
const NEED_BADGE = {
  run_failed: ['Failed', 'var(--red)'],
  merge_blocked: ['Merge blocked', 'var(--red)'],
  rebase_stuck: ['Rebase stuck', 'var(--red)'],
  second_pr: ['Second PR', 'var(--orange)'],
  release: ['Release needs you', 'var(--orange)'],
};

// `[kind, text, color]` for each, given the row's pill.
function needBadgesView(s, pill) {
  return sessionNeeds(s).filter((n) => NEED_BADGE[n.kind] && !(n.kind === 'run_failed' && pill && pill.kind === 'failed'))
    .map((n) => [n.kind, ...NEED_BADGE[n.kind], n.message]);
}

function needBadge([kind, text, color, message]) {
  const b = el('span', 'badge need-badge', text);
  b.dataset.need = kind;
  b.style.color = color;
  if (message) b.title = message;
  return b;
}

// The line an In Review session's row has about its PR (crow#1987), or null.
// The status is about the PR, not about where the session sits.
function reviewLineText(s) {
  if (s.status !== 'inReview') return null;
  const live = liveFor(s.id);
  const link = (s.links || []).find((l) => l.type === 'pr') || live.pr_link;
  const pr = live.pr;
  let state = 'in review';
  if (pr && pr.is_merged) state = 'merged';
  else if (pr && pr.has_pr && pr.is_open === false) state = 'closed';
  else if (pr && pr.review === 'approved') state = 'approved';
  else if (pr && pr.review === 'changesRequested') state = 'in review: changes requested';
  const text = (link ? (link.label || 'PR') + ' ' : '') + state;
  return text.charAt(0).toUpperCase() + text.slice(1);
}

// ---------------------------------------------------------------------------
// Folded sections
// ---------------------------------------------------------------------------
// Later starts folded, the others open. This browser remembers the folded ones.
const SECTIONS_FOLDED_KEY = 'crow.sidebar.foldedSections';
const sectionsFolded = loadFoldedSections();

function loadFoldedSections() {
  try {
    const raw = localStorage.getItem(SECTIONS_FOLDED_KEY);
    if (raw) {
      const titles = JSON.parse(raw);
      return new Set(Array.isArray(titles) ? titles.filter((t) => SECTION_TITLES.includes(t)) : []);
    }
    // What the sections before crow#1987 kept: Completed is Done now, and
    // Snoozed is Later. A folded Working isn't carried over: it holds idle
    // sessions now, and they would be hidden.
    const folded = new Set();
    const old = JSON.parse(localStorage.getItem('crow.sidebar.sectionsCollapsed') || '[]');
    if (Array.isArray(old) && old.includes('Completed')) folded.add(DONE_TITLE);
    if (localStorage.getItem('crow.sidebar.snoozedExpanded') !== '1') folded.add(LATER_TITLE);
    localStorage.setItem(SECTIONS_FOLDED_KEY, JSON.stringify([...folded]));
    for (const key of ['workingCollapsed', 'sectionsCollapsed', 'snoozedExpanded']) localStorage.removeItem('crow.sidebar.' + key);
    return folded;
  } catch (_) { return new Set([LATER_TITLE]); }
}

function setSectionFolded(title, folded) {
  if (folded) sectionsFolded.add(title); else sectionsFolded.delete(title);
  try { localStorage.setItem(SECTIONS_FOLDED_KEY, JSON.stringify([...sectionsFolded])); } catch (_) { /* private mode: it holds for this page */ }
  renderSidebar();
}
