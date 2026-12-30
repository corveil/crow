'use strict';
// Crow web UI — the Inbox (crow#1714, crow#1987): everything that waits on you
// on one board, oldest first, each answered in place where it can be. It lists
// the same sessions as the sidebar's Needs you heading, from the same
// `needs_you` (session-needs.js), and has the same count.
//
// A session has a card for each thing it waits on that the Inbox can answer: a
// question or an approval of an SDK session, an approved PR to ship or hold, a
// second PR. For the rest (a terminal session's question, an agent that failed
// or exited, a review with no verdict, a blocked merge, a stuck rebase) it has
// one card with what crowd says about it and Open session. A snoozed session
// is in Later, not here.
//
// Where the SDK requests come from:
//   - `list-sessions` (sidebar.js `sessions`) says which SDK sessions wait on
//     the operator: `pending_request` (the oldest open request) and
//     `agent_runner.pending_requests` (the live ids). An exited agent's
//     requests are stale, as on its sidebar pill (session-row.js), and a
//     finished or snoozed session's aren't asked here.
//   - For each of those, `get-agent-snapshot` with `limit: 1` gives every
//     open request in full (`open_requests`: the questions and their options,
//     the decisions offered) and each one's tool call (`request_items`, or the
//     page's one item): the command, the file, the plan.
//   A session is read again when those fields of its row change, when the
//   Inbox opens and when Refresh is pressed. A session with none is dropped.
//
// Answering goes through the RPCs the session view uses (agent-requests.js):
// `approve`, `answer-question`, or `send` for a question whose runner
// restarted. It shares that file's in-flight, error, draft and dismissed
// maps, so a half-answered question carries over to the session view, and a
// question put away in one is put away in both.
//
// The question's text is the agent's ten-second brief: the runner's system
// prompt asks for one (agent-runtime/question-brief.mjs).
//
// The count (`inboxCount`) is the sessions that need you, plus the entries
// below that are no session: dispatch runs, failing jobs, merge alerts, AWS
// sign-ins and release records that can't be read. It shows on the Needs you
// heading, the sidebar's Inbox pill and, at phone width, the ☰ button that
// brings the sidebar back.
//
// Dispatch (crow#1824): while the `machines.dispatch` flag is on, each
// `list-sessions` poll also reads `machine-dispatch-get`, and every run
// another source queued for this machine that waits for the operator shows
// as a Dispatch card: who asked, from where, the workspace, the repo or URL,
// the mode, the agent, and the prompt behind the marker the session would
// get. Approve (`machine-dispatch-approve`) claims and starts it; Decline
// (`machine-dispatch-decline`) fails it.
//
// Second PRs (crow#1833): crowd offers each open PR a live work session opened
// that no session watches, on that session's `list-sessions` row (`pr_offers`).
// Each one shows as an offer card: "PR #N in owner/repo isn't watched. Give it
// its own session?" Spawn a child (`spawn-child` with the session as parent and
// the PR's URL) hands the PR to a child session; Not separate work
// (`pr-offer-dismiss`) records that the PR is never offered to that session
// again.
//
// Approved PRs (crow#1977): a session set to Ask me whose PR is approved
// carries `merge_ask` on its row. It shows as a card with Ship and Hold, the
// same `set-autonomy` as the word on its row (merge-setting.js), and leaves
// once one is picked.
//
// Failing jobs (crow#1980): `list-sessions` lists every scheduled job that
// failed at least twice in a row and is still on (`failing_jobs`). Each one
// shows as a card with its last error and Open job, until it succeeds or is
// turned off.
//
// Merge alerts (crow#1982): `list-sessions` lists every repo where a number
// of the Scorecard's Pipeline card is well above that repo's own normal, or
// where a held PR got a full suite nobody asked for (`merge_alerts`). Each
// repo shows as one card until its numbers recover.
//
// AWS sign-ins (crow#2014): `list-sessions` lists every AWS profile a session
// waits on (`crow aws wait`) that isn't signed in to its expected account
// (`aws_waits`). Each one shows as a card naming the sessions and the steps
// that wait, with Sign in on this Mac (a local browser only: it opens a window
// there) and Sign in from my phone. Both run `aws sso login` through
// `aws-login-start`, whose reply is the only place the link and the code are:
// a page that didn't start the sign-in shows that one runs, without them.
// The card goes once the account matches, and crowd tells the session.
//
// Releases (crow#2017): `list-sessions` lists the releases sessions work on
// (`releases`, release-card.js). One that waits on the operator shows as one
// card with what it waits for and Open session, where its own card is. While
// its session waits on an AWS sign-in, the sign-in's card is its one entry and
// names it. A record that can't be read shows too, with where its file is.
//
// Dismiss: a card with nothing to answer can be put away. For a merge alert, a
// failing job and a record that can't be read that is `inbox-dismiss`: crowd
// keeps it, so the card goes in every browser, and shows again only for
// something new. For a session's it is what sets a session aside anyway: a
// snooze until it needs you again, or Finish for a review with no verdict.

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

// session id → { sig, gen, loading, error, requests: [request] | null,
// items: Map(item_id → item) }. `requests` is null until a read lands.
const inboxSessions = new Map();
// request id → session id: answered here, still open in the last read.
const inboxSettled = new Map();
// card key → the answer field that had focus when its card was rebuilt
// with the field off (an answer in flight), to give back once it is on.
const inboxHeldFocus = new Map();
// Dispatch runs waiting for approval (crow#1824): the last
// `machine-dispatch-get` read while the flag is on, `[]` while it is off.
const inboxDispatch = { on: false, gen: 0, runs: [], error: null };
// run id → 'approve' | 'decline' while its answer is in flight.
const inboxDispatchBusy = new Map();
// run id → why its last answer failed.
const inboxDispatchErrors = new Map();
// run ids answered here, still listed in the last read.
const inboxDispatchSettled = new Set();
// Second-PR offers (crow#1833), by card key (inboxOfferKey): 'spawn' |
// 'dismiss' while its answer is in flight, why its last answer failed, and
// the ones answered here that the last `list-sessions` still listed.
const inboxOfferBusy = new Map();
const inboxOfferErrors = new Map();
const inboxOfferSettled = new Set();
// The offers the last `list-sessions` carried, to tell when they changed.
let inboxOfferSig = '[]';
// The same, for what every session needs you for (crow#1987).
let inboxNeedsSig = '[]';
// The failing jobs the last `list-sessions` carried (crow#1980).
let inboxJobs = [];
// The merge alerts the last `list-sessions` carried (crow#1982).
let inboxMergeAlerts = [];
// The AWS profiles sessions wait on, from the last `list-sessions` (crow#2014).
let inboxAwsWaits = [];
// profile → the sign-in this page started: { mode, flowId, url, code, missed }.
// `flowId` is null until crowd answers.
const inboxAwsFlows = new Map();
// profile → why its last start or cancel failed here.
const inboxAwsErrors = new Map();

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

// Whether a `list-sessions` row has requests for the Inbox.
function inboxSessionWaits(s) {
  return !!s && s.agent_runtime === 'sdk' && !!s.pending_request
    && !isTerminal(s) && !snoozedInSidebar(s)
    && !(typeof agentExited === 'function' && agentExited(s));
}

// What, on a row, says its open requests changed.
function inboxRowSig(s) {
  const runner = s.agent_runner || {};
  return JSON.stringify([s.pending_request, runner.runner_id || null,
    Array.isArray(runner.pending_requests) ? runner.pending_requests : []]);
}

// Whether every request the row says is open was answered or put away in this
// browser (session-needs.js). False until they have been read.
function inboxRequestsAnswered(s) {
  const held = inboxSessions.get(s.id);
  if (!held || !held.requests || held.sig !== inboxRowSig(s)) return false;
  const gone = agentDismissed.get(s.id);
  return held.requests.every((r) => inboxSettled.has(r.request_id) || !!(gone && gone.has(r.request_id)));
}

// A session's open second-PR offers (crow#1833): its row's `pr_offers`,
// none once it is completed or archived.
function inboxSessionOffers(s) {
  if (!s || s.status === 'completed' || s.status === 'archived' || !Array.isArray(s.pr_offers)) return [];
  return s.pr_offers.filter((o) => o && o.url);
}

function inboxOfferKey(sessionId, url) { return 'o:' + sessionId + ':' + url; }

// An offer answered here is done once `list-sessions` no longer lists it.
function inboxForgetSettledOffers() {
  const listed = new Set();
  for (const s of sessions) for (const o of inboxSessionOffers(s)) listed.add(inboxOfferKey(s.id, o.url));
  let changed = false;
  for (const key of [...inboxOfferSettled]) {
    if (!listed.has(key)) { inboxOfferSettled.delete(key); changed = true; }
  }
  return changed;
}

// After each `list-sessions` (sidebar.js refreshSessions): read the sessions
// whose requests changed, drop the ones with none left.
function inboxOnSessions() {
  // Second-PR offers ride on the rows themselves: a change redraws.
  inboxForgetSettledOffers();
  const offerSig = JSON.stringify(sessions.map((s) => [s.id, inboxSessionOffers(s)])
    .filter((row) => row[1].length));
  let changed = offerSig !== inboxOfferSig;
  inboxOfferSig = offerSig;
  const needsSig = JSON.stringify(sessions.filter(needsYou).map((s) => [s.id, s.name, sessionNeeds(s)]));
  if (needsSig !== inboxNeedsSig) changed = true;
  inboxNeedsSig = needsSig;
  const waiting = new Map();
  for (const s of sessions) if (inboxSessionWaits(s)) waiting.set(s.id, s);
  for (const id of [...inboxSessions.keys()]) {
    if (waiting.has(id)) continue;
    inboxSessions.delete(id);
    inboxForgetSettled(id, null);
    changed = true;
  }
  for (const [id, s] of waiting) {
    const sig = inboxRowSig(s);
    const held = inboxSessions.get(id);
    if (held && held.sig === sig) continue;
    loadInboxSession(id, sig);
    changed = true;
  }
  if (changed) inboxChanged();
}

// Read every waiting session again: the Inbox opened, or Refresh.
function refreshInbox() {
  for (const s of sessions) if (inboxSessionWaits(s)) loadInboxSession(s.id, inboxRowSig(s));
  if (inboxDispatch.on) loadInboxDispatch();
  inboxOnSessions();
  inboxChanged();
}

// One session's open requests and their calls. A read that a newer one
// overtook is dropped.
async function loadInboxSession(sessionId, sig) {
  let held = inboxSessions.get(sessionId);
  if (!held) {
    held = { sig, gen: 0, loading: false, error: null, requests: null, items: new Map() };
    inboxSessions.set(sessionId, held);
  }
  held.sig = sig;
  const gen = ++held.gen;
  held.loading = true;
  let snap = null;
  let failure = null;
  try {
    snap = await rpc('get-agent-snapshot', { session_id: sessionId, limit: 1 });
  } catch (e) {
    failure = (e && e.message) || String(e || 'error');
  }
  if (inboxSessions.get(sessionId) !== held || held.gen !== gen) return;
  held.loading = false;
  if (failure) {
    // The last read's requests, if any, stay listed.
    held.error = failure;
  } else {
    held.error = null;
    const requests = [];
    for (const r of (snap && snap.open_requests) || []) {
      const req = r && r.request ? r.request : r;
      if (req && req.request_id && (req.status || 'pending') === 'pending') requests.push(req);
    }
    const items = new Map();
    for (const row of [].concat((snap && snap.items) || [], (snap && snap.request_items) || [])) {
      const item = row && row.item ? row.item : null;
      if (item && item.item_id) items.set(item.item_id, item);
    }
    held.requests = requests;
    held.items = items;
    // What crowd couldn't carry: a change's files its card can't show.
    held.leftOut = agentLeftOutOf(snap);
    // Its harness reads its cards (crow#1873).
    const status = snap && snap.status;
    held.harness = status && typeof status.harness === 'string' && status.harness ? status.harness : null;
    inboxForgetSettled(sessionId, new Set(requests.map((r) => r.request_id)));
  }
  inboxChanged();
}

// After each `list-sessions`: the `machines.dispatch` flag's state from its
// `flags`. On, read the runs waiting for approval; off, drop them.
function inboxOnDispatchFlag(on) {
  if (!on) {
    if (!inboxDispatch.on && !inboxDispatch.runs.length) return;
    inboxDispatch.on = false;
    inboxDispatch.gen++;
    inboxDispatch.runs = [];
    inboxDispatch.error = null;
    inboxChanged();
    return;
  }
  inboxDispatch.on = true;
  loadInboxDispatch();
}

// After each `list-sessions`: the jobs that keep failing, its `failing_jobs`.
function inboxOnFailingJobs(jobs) {
  const next = Array.isArray(jobs) ? jobs.filter((j) => j && j.job_id) : [];
  if (JSON.stringify(next) === JSON.stringify(inboxJobs)) return;
  inboxJobs = next;
  inboxChanged();
}

// After each `list-sessions`: the repos whose merges cost more than usual, its
// `merge_alerts`.
function inboxOnMergeAlerts(alerts) {
  const next = Array.isArray(alerts) ? alerts.filter((a) => a && a.repo && Array.isArray(a.alerts)) : [];
  if (JSON.stringify(next) === JSON.stringify(inboxMergeAlerts)) return;
  inboxMergeAlerts = next;
  inboxChanged();
}

// After each `list-sessions`: the AWS profiles sessions wait on, its
// `aws_waits`. A sign-in started here is over once crowd no longer lists it:
// at the second read without it, since the first may have been on its way
// when the sign-in started.
function inboxOnAwsWaits(waits) {
  const next = Array.isArray(waits) ? waits.filter((w) => w && w.profile && Array.isArray(w.sessions)) : [];
  let changed = JSON.stringify(next) !== JSON.stringify(inboxAwsWaits);
  inboxAwsWaits = next;
  const listed = new Map(next.map((w) => [w.profile, w]));
  for (const [profile, flow] of [...inboxAwsFlows]) {
    if (!flow.flowId) continue;
    const wait = listed.get(profile);
    if (wait && wait.signing_in && wait.signing_in.flow_id === flow.flowId) { flow.missed = 0; flow.seen = true; continue; }
    if (wait && !flow.seen && !flow.missed) { flow.missed = 1; continue; }
    inboxAwsFlows.delete(profile);
    changed = true;
  }
  for (const profile of [...inboxAwsErrors.keys()]) if (!listed.has(profile)) inboxAwsErrors.delete(profile);
  if (changed) inboxChanged();
}

// The runs waiting for approval on this machine. A read a newer one
// overtook is dropped; a failed one keeps the last runs listed.
async function loadInboxDispatch() {
  const gen = ++inboxDispatch.gen;
  let res = null;
  try {
    res = await rpc('machine-dispatch-get', {});
  } catch (e) {
    if (gen !== inboxDispatch.gen) return;
    inboxDispatch.error = (e && e.message) || String(e || 'error');
    return;
  }
  if (gen !== inboxDispatch.gen || !inboxDispatch.on) return;
  const runs = Array.isArray(res && res.pending_approvals) ? res.pending_approvals.filter((r) => r && r.run_id) : [];
  const listed = new Set(runs.map((r) => r.run_id));
  for (const id of [...inboxDispatchSettled]) if (!listed.has(id)) inboxDispatchSettled.delete(id);
  const before = JSON.stringify(inboxDispatch.runs);
  inboxDispatch.runs = runs;
  inboxDispatch.error = null;
  if (JSON.stringify(runs) !== before) inboxChanged();
}

// The dispatch runs the Inbox lists: waiting, and not answered here.
function inboxDispatchRuns() {
  return inboxDispatch.runs.filter((r) => !inboxDispatchSettled.has(r.run_id));
}

// An answer sent here is done once crowd no longer holds its request open.
function inboxForgetSettled(sessionId, open) {
  for (const [id, sid] of [...inboxSettled]) {
    if (sid === sessionId && !(open && open.has(id))) inboxSettled.delete(id);
  }
}

// A question the Inbox can answer: live, or answered by message once its
// runner restarted (as the session view's question panel).
function inboxQuestionAnswerable(req) {
  if (!Array.isArray(req.questions) || !req.questions.length) return false;
  if (agentRequestLive(req)) return true;
  return !!req.response_capability && req.response_capability.type === 'message';
}

// Every entry the Inbox lists, oldest first: `{session, request, item}`, or
// `{session, summary}` for a session not read yet (or whose read failed),
// its row's `pending_request` standing in, or `{session, need}` for what can't
// be answered here.
function inboxEntries() {
  const list = [];
  const waiting = sessions.filter(needsYou);
  for (const s of waiting) {
    if (!inboxSessionWaits(s)) continue;
    const held = inboxSessions.get(s.id);
    if (!held) continue;
    if (!held.requests) {
      list.push({ session: s, request: null, summary: s.pending_request, created_at: s.pending_request.since,
        loading: held.loading, error: held.error });
      continue;
    }
    const gone = agentDismissed.get(s.id);
    for (const req of held.requests) {
      if (inboxSettled.has(req.request_id) || (gone && gone.has(req.request_id))) continue;
      if (agentIsQuestion(req) && !inboxQuestionAnswerable(req)) continue;
      list.push({ session: s, request: req, item: held.items.get(req.item_id) || null, created_at: req.created_at,
        harness: held.harness || agentHarnessForSession(s.id), items: held.items, leftOut: held.leftOut || null });
    }
  }
  for (const s of waiting) {
    for (const offer of inboxSessionOffers(s)) {
      if (inboxOfferSettled.has(inboxOfferKey(s.id, offer.url))) continue;
      list.push({ session: s, offer, created_at: offer.since || '' });
    }
    if (mergeAsked(s)) list.push({ session: s, ask: s.merge_ask, created_at: s.merge_ask.since || '' });
    if (hasNeed(s, 'release')) {
      for (const release of releaseRowsOf(s.id)) {
        if (!release.waits_on_you || (isTerminal(s) && !releaseOutlives(release))) continue;
        list.push({ session: s, release, created_at: release.waits_on_you.since || '' });
      }
    }
  }
  // One card for what the ones above don't cover. A session that needs you
  // always has a card, so the count never says more than the board shows.
  const covered = new Map();
  for (const e of list) covered.set(e.session.id, (covered.get(e.session.id) || new Set()).add(inboxEntryCovers(e)));
  for (const s of waiting) {
    const has = covered.get(s.id) || new Set();
    const needs = sessionNeeds(s).filter((n) => !has.has(REQUEST_NEEDS.has(n.kind) ? 'request' : n.kind));
    if (needs.length) list.push({ session: s, needs, created_at: needs.map((n) => n.since).filter(Boolean).sort()[0] || '' });
  }
  list.push(...inboxLooseEntries());
  return list.sort((a, b) => String(a.created_at || '').localeCompare(String(b.created_at || ''))
    || inboxEntryKey(a).localeCompare(inboxEntryKey(b)));
}

// The kind of need a session's card answers.
function inboxEntryCovers(entry) {
  return entry.offer ? 'second_pr' : entry.ask ? 'merge_ask' : entry.release ? 'release' : 'request';
}

// The entries that are no session.
function inboxLooseEntries() {
  const list = [];
  for (const run of inboxDispatchRuns()) list.push({ dispatch: run, created_at: run.created_at || run.seen_at || '' });
  for (const job of inboxJobs) list.push({ job, created_at: job.since || '' });
  for (const merges of inboxMergeAlerts) list.push({ merges, created_at: merges.since || '' });
  for (const aws of inboxAwsWaits) list.push({ aws, created_at: aws.since || '' });
  for (const release of releaseRows) if (release.unreadable && !release.dismissed) list.push({ release, created_at: '' });
  return list;
}

// A card's key: its request, its dispatch run, its offer, its job, its repo,
// its AWS profile, its release, its asking PR's session, or its session.
function inboxEntryKey(entry) {
  if (entry.release) return 'v:' + entry.release.id;
  if (entry.aws) return 'w:' + entry.aws.profile;
  if (entry.job) return 'j:' + entry.job.job_id;
  if (entry.merges) return 'm:' + entry.merges.repo;
  if (entry.dispatch) return 'd:' + entry.dispatch.run_id;
  if (entry.offer) return inboxOfferKey(entry.session.id, entry.offer.url);
  if (entry.ask) return 'a:' + entry.session.id;
  if (entry.needs) return 'n:' + entry.session.id;
  return entry.request ? 'r:' + entry.request.request_id : 's:' + entry.session.id;
}

// How many sessions need you, plus the entries that are no session. A session
// with two cards counts once.
function inboxCount() { return sessions.filter(needsYou).length + inboxLooseEntries().length; }

function inboxRequest(sessionId, requestId) {
  const held = inboxSessions.get(sessionId);
  return (held && held.requests && held.requests.find((r) => r.request_id === requestId)) || null;
}

// The sidebar's count, and the board when it is open.
function inboxChanged() {
  if (typeof renderSidebar === 'function') renderSidebar();
  if (selectedBoard === 'inbox' && typeof renderBoard === 'function') renderBoard();
  // The release card shows the same sign-ins (crow#2017).
  renderReleaseCard();
}

// ---------------------------------------------------------------------------
// The count: the sidebar pill and the phone's ☰
// ---------------------------------------------------------------------------

function inboxCountText(n) {
  return n + (n === 1 ? ' thing waits' : ' things wait') + ' on you';
}

function inboxPill() {
  const pill = navPill('Inbox', selectedBoard === 'inbox', () => selectBoard('inbox'));
  pill.classList.add('inbox-pill');
  const n = inboxCount();
  if (n) {
    const badge = el('span', 'pill-badge inbox-badge', String(n));
    badge.title = inboxCountText(n);
    pill.appendChild(badge);
  }
  pill.title = n ? inboxCountText(n) : 'Inbox: nothing waits on you';
  return pill;
}

// At phone width the sidebar hides behind the floating ☰ while a session or
// board is open: it carries the count, so a question elsewhere still shows.
function renderInboxBadge() {
  const btn = document.getElementById('back-to-sidebar');
  if (!btn) return;
  const n = inboxCount();
  let badge = btn.querySelector('.back-inbox-badge');
  if (!n) {
    if (badge) badge.remove();
    btn.setAttribute('aria-label', 'Show sessions');
    return;
  }
  if (!badge) {
    badge = el('span', 'back-inbox-badge');
    badge.setAttribute('aria-hidden', 'true');
    btn.appendChild(badge);
  }
  badge.textContent = n > 99 ? '99+' : String(n);
  btn.setAttribute('aria-label', 'Show sessions. ' + inboxCountText(n));
}

// ---------------------------------------------------------------------------
// The board
// ---------------------------------------------------------------------------

// "just now", "waiting 12m", "waiting 3h".
function inboxWaited(iso) {
  const rel = relTime(iso);
  if (!rel) return '';
  return rel === 'just now' ? 'just now' : 'waiting ' + rel;
}

function inboxWaitedNode(iso) {
  const node = el('span', 'inbox-waited', inboxWaited(iso));
  if (iso) {
    node.dataset.since = iso;
    const at = new Date(iso);
    if (!isNaN(at.getTime())) node.title = 'Asked ' + at.toLocaleString();
  }
  return node;
}

// The waiting times move on without a redraw (app.js's board poll).
function tickInboxWaited() {
  document.querySelectorAll('#board .inbox-waited[data-since]').forEach((node) => {
    const text = inboxWaited(node.dataset.since);
    if (node.textContent !== text) node.textContent = text;
  });
}

// The first child of `parent` with class `cls`, or null.
function inboxChild(parent, cls) {
  for (const node of parent.children) if (node.classList.contains(cls)) return node;
  return null;
}

// The empty board's note.
const INBOX_EMPTY_TEXT = 'Nothing waits on you. A question, an approval, a failed or stopped agent, a blocked merge '
  + 'and an approved PR set to Ask me show here, and under Needs you in the sidebar.';

// Kept across renders so a half-typed answer survives a poll: each card is
// rebuilt only when what it draws changed, and moved when the order did.
function renderInboxBoard(root) {
  let board = root.firstElementChild;
  if (!board || !board.classList.contains('inbox-board')) {
    root.textContent = '';
    board = el('div', 'inbox-board');
    board.__cards = new Map();
    root.appendChild(board);
  }
  const entries = inboxEntries();
  const loading = [...inboxSessions.values()].some((h) => h.loading);

  const count = inboxCount();
  const headSig = JSON.stringify([count, loading]);
  if (board.__headSig !== headSig) {
    board.__headSig = headSig;
    const head = el('div', 'board-head');
    const title = el('div', 'board-title', 'Inbox');
    if (loading) title.appendChild(el('span', 'action-spinner'));
    head.appendChild(title);
    if (count) head.appendChild(el('span', 'done-chip inbox-total', count + ' waiting'));
    const refresh = el('button', 'action-btn', 'Refresh');
    refresh.onclick = () => refreshInbox();
    head.appendChild(refresh);
    const old = inboxChild(board, 'board-head');
    if (old) board.replaceChild(head, old); else board.insertBefore(head, board.firstChild);
  }

  let list = inboxChild(board, 'inbox-list');
  if (!list) {
    board.appendChild(el('div', 'inbox-intro',
      'Everything that waits on you, oldest first: every session under Needs you, every AWS sign-in a session waits on, every release record that can\u2019t be read, every job that keeps failing, and every repo whose merges cost more than usual.'));
    list = el('div', 'inbox-list');
    list.setAttribute('role', 'list');
    board.appendChild(list);
  }
  const empty = inboxChild(board, 'inbox-empty');
  if (!entries.length) {
    if (!empty) board.appendChild(el('div', 'board-empty inbox-empty', INBOX_EMPTY_TEXT));
  } else if (empty) {
    empty.remove();
  }

  const cards = board.__cards;
  const keep = new Set();
  let cursor = list.firstChild;
  for (const entry of entries) {
    const key = inboxEntryKey(entry);
    keep.add(key);
    const sig = inboxCardSig(entry);
    let held = cards.get(key);
    if (!held || held.sig !== sig) {
      // The field being typed in keeps its focus. One whose answer was in
      // flight gets it back once it is on again, unless focus moved on.
      const active = document.activeElement;
      const idle = !active || active === document.body;
      const focus = (held && inboxFocusIn(held.node)) || (idle ? inboxHeldFocus.get(key) : null) || null;
      const node = inboxCard(entry);
      if (held && held.node.parentNode === list) {
        if (cursor === held.node) cursor = node;
        list.replaceChild(node, held.node);
      }
      if (focus && !inboxRestoreFocus(node, focus)) inboxHeldFocus.set(key, focus);
      else inboxHeldFocus.delete(key);
      held = { sig, node };
      cards.set(key, held);
    }
    if (held.node === cursor) cursor = cursor.nextSibling;
    else list.insertBefore(held.node, cursor);
  }
  for (const [key, held] of [...cards]) {
    if (keep.has(key)) continue;
    held.node.remove();
    cards.delete(key);
    inboxHeldFocus.delete(key);
  }
}

// What a card draws, besides its typed answers and its waiting time. A
// draft drawing creates reads as one with no picks, so the next render keeps
// the card.
function inboxCardSig(entry) {
  if (entry.release) return JSON.stringify(['release', entry.release, entry.session ? entry.session.name : null]);
  if (entry.aws) {
    const profile = entry.aws.profile;
    return JSON.stringify(['aws', entry.aws, inboxAwsFlows.get(profile) || null, inboxAwsErrors.get(profile) || '',
      inboxLocal(), entry.aws.sessions.map((w) => [inboxListedSession(w.session_id) != null, inboxAwsReleases(w)])]);
  }
  if (entry.merges) return JSON.stringify(['merges', entry.merges]);
  if (entry.job) return JSON.stringify(['job', entry.job, inboxJobSession(entry.job) != null]);
  if (entry.ask) return JSON.stringify(['ask', entry.session.id, entry.session.name, entry.session.ticket_title || null, entry.ask]);
  if (entry.needs) {
    return JSON.stringify(['needs', entry.session.id, entry.session.name, entry.session.ticket_title || null,
      entry.session.ticket_badge || null, entry.needs, inboxSnoozeRefused(entry.session)]);
  }
  if (entry.offer) {
    const key = inboxEntryKey(entry);
    return JSON.stringify(['offer', entry.session.id, entry.session.name, entry.offer,
      inboxOfferBusy.get(key) || null, inboxOfferErrors.get(key) || '', inboxSpawnOff()]);
  }
  if (entry.dispatch) {
    const id = entry.dispatch.run_id;
    return JSON.stringify(['dispatch', entry.dispatch, inboxDispatchBusy.get(id) || null,
      inboxDispatchErrors.get(id) || '']);
  }
  const s = entry.session;
  const req = entry.request;
  const base = [s.id, s.name, s.ticket_title || null, s.ticket_badge || null];
  if (!req) return JSON.stringify(base.concat([entry.summary, entry.loading, entry.error]));
  const id = req.request_id;
  const item = entry.item;
  const draft = agentQuestionDrafts.get(id);
  // Every file a change's approval covers (crow#1873), as the card lists them.
  const files = entry.items ? agentRequestFiles(item || null, (fid) => entry.items.get(fid) || null, entry.leftOut, req) : [];
  return JSON.stringify(base.concat([req, item ? [item.item_id, item.status, item.tool_name] : null,
    files.map((f) => [f.item_id, f.status]), files.missing || 0,
    agentResponding.has(id), agentRequestErrors.get(id) || '', (draft && draft.picks) || {}]));
}

// The answer field that has focus inside `node`, with its caret, or null.
function inboxFocusIn(node) {
  const active = document.activeElement;
  if (!active || !node.contains(active) || !active.classList.contains('inbox-other')) return null;
  const block = active.closest('.inbox-question');
  return { question: block && block.dataset.question, start: active.selectionStart, end: active.selectionEnd };
}

// A rebuilt card gives the field back its focus and caret. False when the
// field is off (or gone).
function inboxRestoreFocus(node, focus) {
  const field = [...node.querySelectorAll('.inbox-question')]
    .find((b) => b.dataset.question === focus.question);
  const input = field && field.querySelector('.inbox-other');
  if (!input || input.disabled) return false;
  input.focus();
  try { input.setSelectionRange(focus.start, focus.end); } catch (_) { /* not a text field */ }
  return true;
}

function inboxCard(entry) {
  if (entry.aws) return inboxAwsCard(entry.aws);
  if (entry.release) return inboxReleaseCard(entry.session, entry.release);
  if (entry.job) return inboxJobCard(entry.job);
  if (entry.merges) return inboxMergeCard(entry.merges);
  if (entry.dispatch) return inboxDispatchCard(entry.dispatch);
  if (entry.offer) return inboxOfferCard(entry.session, entry.offer);
  if (entry.ask) return inboxAskCard(entry.session, entry.ask);
  if (entry.needs) return inboxNeedsCard(entry);
  const s = entry.session;
  const req = entry.request;
  const card = el('article', 'inbox-card');
  card.setAttribute('role', 'listitem');
  card.dataset.sessionId = s.id;
  if (req) card.dataset.request = req.request_id;
  const asks = req ? agentIsQuestion(req) : !!entry.summary && entry.summary.kind === 'user_input';
  card.classList.add(asks ? 'inbox-card-question' : 'inbox-card-approval');
  if (!req) card.classList.add('inbox-standin');
  if (req && !agentRequestLive(req)) card.classList.add('not-live');

  const head = el('div', 'inbox-card-head');
  const title = req ? agentRequestTitle(req, entry.item, entry.harness) : asks ? 'Question' : 'Approval';
  head.appendChild(el('span', 'inbox-kind', title));
  const name = el('button', 'inbox-session', s.name);
  name.type = 'button';
  name.title = 'Open ' + s.name;
  name.onclick = (e) => { e.preventDefault(); openInboxSession(s.id); };
  head.appendChild(name);
  head.appendChild(inboxWaitedNode(entry.created_at));
  card.appendChild(head);
  if (s.ticket_title) {
    const ticket = el('div', 'inbox-ticket');
    if (s.ticket_badge) ticket.appendChild(el('span', 'inbox-ticket-badge', s.ticket_badge));
    ticket.appendChild(el('span', 'inbox-ticket-title', s.ticket_title));
    card.appendChild(ticket);
  }

  if (!req) {
    card.appendChild(inboxPendingBody(entry));
  } else if (agentIsQuestion(req)) {
    inboxQuestionBody(card, s, req);
  } else {
    inboxApprovalBody(card, s, req, entry.item, entry.harness, entry.items, entry.leftOut);
  }
  return card;
}

// A session not read yet, or whose read failed: what its row says, and the
// way to it.
function inboxPendingBody(entry) {
  const body = el('div', 'inbox-body');
  const summary = entry.summary || {};
  const what = summary.kind === 'user_input' ? 'The agent asked a question.'
    : 'The agent waits for approval' + (summary.tool_name ? ' to use ' + summary.tool_name : '') + '.';
  body.appendChild(el('div', 'inbox-note', entry.error
    ? what + ' Couldn’t load it: ' + entry.error
    : what + ' Loading…'));
  body.appendChild(inboxOpenActions(entry.session.id));
  return body;
}

// The whole request, as its row in the timeline shows it: every file of a
// change it covers too (crow#1873), from the calls the snapshot carried
// (`items`), saying how many it couldn't carry (`leftOut`).
function inboxApprovalBody(card, s, req, item, harness, items, leftOut) {
  card.appendChild(agentRequestDetails(req, item, harness, (id) => (items && items.get(id)) || null, leftOut));
  if (!agentRequestLive(req)) {
    card.appendChild(el('div', 'inbox-note',
      'The agent process is gone. Open the session to stop or restart the run.'));
  } else if (agentResponding.has(req.request_id)) {
    card.appendChild(el('div', 'inbox-note', 'Sending…'));
  }
  card.appendChild(inboxError(req.request_id));
  const actions = agentRequestLive(req)
    ? agentApprovalActions(req, (id, decision, feedback, answers) => respondFromInbox(s.id, id, decision, answers), harness)
    : el('div', 'agent-request-actions');
  actions.insertBefore(inboxOpenButton(s.id), actions.firstChild);
  const busy = agentResponding.has(req.request_id);
  actions.querySelectorAll('button[data-decision]').forEach((b) => { b.disabled = busy; });
  card.appendChild(actions);
}

// Every question of the request at once, each with its options and a field
// for an answer of the operator's own, then one Submit.
function inboxQuestionBody(card, s, req) {
  const draft = agentQuestionDraft(req);
  const busy = agentResponding.has(req.request_id);
  const many = req.questions.length > 1;
  req.questions.forEach((q, i) => {
    const block = el('div', 'inbox-question');
    block.dataset.question = q.id;
    if (many || q.header) {
      const qh = el('div', 'agent-question-head');
      if (many) qh.appendChild(el('span', 'agent-question-progress', (i + 1) + '/' + req.questions.length));
      if (q.header) qh.appendChild(el('span', 'agent-question-header', q.header));
      block.appendChild(qh);
    }
    block.appendChild(el('div', 'inbox-question-text', q.question));
    const picks = draft.picks[q.id] || [];
    const typed = String(draft.typed[q.id] || '');
    const list = el('div', 'agent-question-options');
    list.setAttribute('role', q.multi_select ? 'group' : 'radiogroup');
    list.setAttribute('aria-label', q.header || q.question);
    (q.options || []).forEach((o) => {
      // A typed answer replaces a single-select pick (agentQuestionLabels).
      const on = picks.includes(o.label) && (q.multi_select || !typed.trim());
      const b = el('button', 'agent-question-option' + (on ? ' selected' : ''));
      b.type = 'button';
      b.setAttribute('role', q.multi_select ? 'checkbox' : 'radio');
      b.setAttribute('aria-checked', String(on));
      b.dataset.label = o.label;
      b.disabled = busy;
      const text = el('span', 'agent-question-option-text');
      text.appendChild(el('span', 'agent-question-option-label', o.label));
      if (o.description) text.appendChild(el('span', 'agent-question-option-desc', o.description));
      b.appendChild(text);
      b.onclick = (e) => { e.preventDefault(); pickInboxOption(s.id, req.request_id, q.id, o.label); };
      list.appendChild(b);
    });
    block.appendChild(list);
    const other = el('input', 'inbox-other');
    other.type = 'text';
    other.value = typed;
    other.disabled = busy;
    other.placeholder = (q.options || []).length
      ? (q.multi_select ? 'Add an answer of your own' : 'Or type your own answer') : 'Type your answer';
    other.setAttribute('aria-label', 'Your own answer to: ' + (q.header || q.question));
    other.oninput = () => typeInboxAnswer(req, q, other, list);
    other.onkeydown = (e) => {
      if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
        e.preventDefault();
        submitInboxQuestion(s.id, req.request_id);
      }
    };
    block.appendChild(other);
    if (q.multi_select) block.appendChild(el('div', 'agent-question-note', 'Pick any that apply.'));
    card.appendChild(block);
  });
  if (!agentRequestLive(req)) {
    card.appendChild(el('div', 'inbox-note',
      'The agent restarted while it waited: your answer goes to it as a message.'));
  }
  card.appendChild(inboxError(req.request_id));
  const actions = el('div', 'agent-request-actions');
  actions.appendChild(inboxOpenButton(s.id));
  if (!agentRequestLive(req)) {
    const dismiss = el('button', 'agent-request-btn secondary inbox-dismiss', 'Dismiss');
    dismiss.type = 'button';
    dismiss.disabled = busy;
    dismiss.onclick = (e) => { e.preventDefault(); dismissInboxQuestion(s.id, req.request_id); };
    actions.appendChild(dismiss);
  }
  const submit = el('button', 'agent-request-btn primary inbox-submit',
    busy ? 'Sending…' : many ? 'Submit answers' : 'Submit answer');
  submit.type = 'button';
  submit.disabled = busy;
  submit.onclick = (e) => { e.preventDefault(); submitInboxQuestion(s.id, req.request_id); };
  actions.appendChild(submit);
  card.appendChild(actions);
}

function inboxError(requestId) {
  const msg = agentRequestErrors.get(requestId) || '';
  const err = el('div', 'agent-request-error', msg);
  err.setAttribute('role', 'alert');
  err.hidden = !msg;
  return err;
}

function inboxOpenButton(sessionId) {
  const b = el('button', 'agent-request-btn inbox-open', 'Open session');
  b.type = 'button';
  b.onclick = (e) => { e.preventDefault(); openInboxSession(sessionId); };
  return b;
}

function inboxOpenActions(sessionId) {
  const actions = el('div', 'agent-request-actions');
  actions.appendChild(inboxOpenButton(sessionId));
  return actions;
}

function openInboxSession(sessionId) {
  if (typeof selectSession === 'function') selectSession(sessionId);
}

// ---------------------------------------------------------------------------
// Answering
// ---------------------------------------------------------------------------

// An option clicked: a single-select pick replaces the last and clears what
// was typed for it; a multi-select pick toggles.
function pickInboxOption(sessionId, requestId, questionId, label) {
  const req = inboxRequest(sessionId, requestId);
  if (!req || agentResponding.has(requestId) || !Array.isArray(req.questions)) return;
  const q = req.questions.find((x) => x.id === questionId);
  if (!q) return;
  const draft = agentQuestionDraft(req);
  const picks = draft.picks[q.id] || [];
  if (q.multi_select) {
    draft.picks[q.id] = picks.includes(label) ? picks.filter((l) => l !== label) : picks.concat([label]);
  } else {
    draft.picks[q.id] = [label];
    draft.typed[q.id] = '';
  }
  agentRequestErrors.delete(requestId);
  inboxChanged();
}

// An answer changed elsewhere (dictated in the session): its field here follows.
function inboxShowTyped(requestId, questionId, text) {
  const card = [...document.querySelectorAll('#board .inbox-card')].find((c) => c.dataset.request === requestId);
  const block = card && [...card.querySelectorAll('.inbox-question')].find((b) => b.dataset.question === questionId);
  const field = block && block.querySelector('.inbox-other');
  if (!field || field.value === text) return;
  field.value = text;
  field.dispatchEvent(new Event('input'));
}

// Typing keeps the field (no redraw): it only updates the draft and, for a
// single-select question, unmarks the pick a typed answer replaces.
function typeInboxAnswer(req, q, input, list) {
  const draft = agentQuestionDraft(req);
  draft.typed[q.id] = input.value;
  if (q.multi_select) return;
  const picks = draft.picks[q.id] || [];
  const typed = !!input.value.trim();
  list.querySelectorAll('.agent-question-option').forEach((b) => {
    const on = !typed && picks.includes(b.dataset.label);
    b.classList.toggle('selected', on);
    b.setAttribute('aria-checked', String(on));
  });
}

// Submit: every question needs an answer. A live question is answered with
// `answer-question`; one whose runner restarted, with a message.
async function submitInboxQuestion(sessionId, requestId) {
  const req = inboxRequest(sessionId, requestId);
  if (!req || agentResponding.has(requestId) || !inboxQuestionAnswerable(req)) return false;
  const draft = agentQuestionDraft(req);
  const missing = req.questions.findIndex((q) => !agentQuestionAnswered(q, draft));
  if (missing >= 0) {
    agentRequestErrors.set(requestId, req.questions.length > 1
      ? 'Answer question ' + (missing + 1) + ' first.' : 'Pick an option or type an answer.');
    inboxChanged();
    return false;
  }
  const live = agentRequestLive(req);
  const commandId = agentNewCommandId();
  agentResponding.set(requestId, { commandId, decision: 'accept' });
  agentRequestErrors.delete(requestId);
  inboxChanged();
  let ok = false;
  try {
    if (live) {
      await rpc('answer-question', {
        session_id: sessionId, request_id: requestId,
        answers: agentQuestionAnswers(req, draft), command_id: commandId,
      });
    } else {
      await rpc('send', { session_id: sessionId, text: agentQuestionMessage(req, draft), raw: true });
    }
    ok = true;
  } catch (e) {
    agentRequestErrors.set(requestId, 'Couldn’t send: ' + ((e && e.message) || String(e)));
  } finally {
    agentResponding.delete(requestId);
  }
  if (ok) {
    if (live) inboxSettled.set(requestId, sessionId);
    else agentDismissedFor(sessionId).set(requestId, 'sent');
    agentQuestionDrafts.delete(requestId);
  }
  inboxChanged();
  return ok;
}

// An approval's button: a fresh command id through `approve`, as the session
// view sends it, with a form's `answers` (crow#1873).
async function respondFromInbox(sessionId, requestId, decision, answers) {
  const req = inboxRequest(sessionId, requestId);
  if (!req || !agentRequestLive(req) || agentResponding.has(requestId)) return false;
  if (decision !== 'decline' && decision !== 'accept'
    && !agentOfferedDecisions(req).includes(decision)) return false;
  const commandId = agentNewCommandId();
  agentResponding.set(requestId, { commandId, decision });
  agentRequestErrors.delete(requestId);
  inboxChanged();
  let ok = false;
  try {
    const params = { session_id: sessionId, request_id: requestId, decision, command_id: commandId };
    if (answers && Object.keys(answers).length) params.answers = answers;
    await rpc('approve', params);
    ok = true;
  } catch (e) {
    agentRequestErrors.set(requestId, 'Couldn’t send: ' + ((e && e.message) || String(e)));
  } finally {
    agentResponding.delete(requestId);
  }
  if (ok) { inboxSettled.set(requestId, sessionId); agentFormDrafts.delete(requestId); }
  inboxChanged();
  return ok;
}

// markdown-it arrived after a plan was drawn as plain text (agent-view.js
// onAgentMarkdownReady): draw it again.
function inboxMarkdownReady() {
  document.querySelectorAll('#board .inbox-card .agent-request-plan').forEach((plan) => {
    if (typeof plan.__planText === 'string') agentRenderMarkdown(plan, plan.__planText, false);
  });
}

// A question whose runner restarted, put away: the session view hides it too.
function dismissInboxQuestion(sessionId, requestId) {
  agentDismissedFor(sessionId).set(requestId, 'dismissed');
  inboxChanged();
}

// ---------------------------------------------------------------------------
// Dispatch (crow#1824)
// ---------------------------------------------------------------------------

const DISPATCH_MODE_TEXT = {
  work: 'Work on an issue', explore: 'Explore an issue', review: 'Review a pull request', manager: 'Start a Manager',
};

// Where a run came from, in words: Corveil names its source.
function inboxDispatchSource(run) {
  const source = run.source || 'unknown';
  const where = run.base_url ? ' via ' + run.base_url : '';
  // `interactive` is anything sent as the owner: `crow dispatch`, or an MCP
  // client signed in to Corveil as them.
  return (source === 'interactive' ? 'you (interactive)' : source) + where;
}

// A run queued for this machine whose source isn't `interactive` (a
// Corveil decision, say), or any run when approval is required.
// Everything it shows is the requester's text, drawn as text.
// A run's `autonomy` in the words the page uses. An older Crow's runs carry
// crow#1817's words.
const INBOX_MERGE_WORD = {
  ship: 'Ship', send: 'Ship', 'full-send': 'Ship', ask: 'Ask me', hold: 'Hold', stop: 'Hold', 'full-stop': 'Hold',
};

function inboxDispatchCard(run) {
  const card = el('article', 'inbox-card inbox-card-dispatch');
  card.setAttribute('role', 'listitem');
  card.dataset.dispatch = run.run_id;
  const head = el('div', 'inbox-card-head');
  head.appendChild(el('span', 'inbox-kind', 'Dispatch'));
  head.appendChild(el('span', 'inbox-session inbox-dispatch-mode', DISPATCH_MODE_TEXT[run.mode] || run.mode || 'Session'));
  head.appendChild(inboxWaitedNode(run.created_at || run.seen_at || null));
  card.appendChild(head);

  const facts = el('dl', 'inbox-dispatch-facts');
  const fact = (label, value, cls) => {
    if (value == null || value === '') return;
    facts.appendChild(el('dt', null, label));
    facts.appendChild(el('dd', cls || null, String(value)));
  };
  fact('Asked by', run.requested_by, 'inbox-dispatch-requester');
  fact('From', inboxDispatchSource(run), 'inbox-dispatch-source');
  fact('Workspace', run.workspace, 'inbox-dispatch-workspace');
  fact(run.url ? 'URL' : 'Repo', run.url || run.repo, 'inbox-dispatch-target');
  fact('Mode', run.mode, 'inbox-dispatch-kind');
  fact('Agent', run.agent, 'inbox-dispatch-agent');
  if (run.autonomy) fact('Merge setting', INBOX_MERGE_WORD[run.autonomy] || run.autonomy);
  card.appendChild(facts);
  if (run.prompt) {
    const prompt = el('pre', 'inbox-dispatch-prompt', run.prompt);
    prompt.title = 'The prompt as the new session would get it, behind its marker';
    card.appendChild(prompt);
  }
  const busy = inboxDispatchBusy.get(run.run_id);
  if (busy) card.appendChild(el('div', 'inbox-note', busy === 'approve' ? 'Starting…' : 'Declining…'));
  const msg = inboxDispatchErrors.get(run.run_id) || '';
  const err = el('div', 'agent-request-error', msg);
  err.setAttribute('role', 'alert');
  err.hidden = !msg;
  card.appendChild(err);
  const actions = el('div', 'agent-request-actions');
  const decline = el('button', 'agent-request-btn secondary inbox-dispatch-decline', 'Decline');
  decline.type = 'button';
  decline.disabled = !!busy;
  decline.onclick = (e) => { e.preventDefault(); answerInboxDispatch(run.run_id, 'decline'); };
  actions.appendChild(decline);
  const approve = el('button', 'agent-request-btn primary inbox-dispatch-approve', 'Approve');
  approve.type = 'button';
  approve.disabled = !!busy;
  approve.onclick = (e) => { e.preventDefault(); answerInboxDispatch(run.run_id, 'approve'); };
  actions.appendChild(approve);
  card.appendChild(actions);
  return card;
}

// Approve claims the run and starts its session; Decline fails it with
// "declined by the operator". Either way the card leaves once it went.
async function answerInboxDispatch(runId, answer) {
  if (inboxDispatchBusy.has(runId)) return false;
  inboxDispatchBusy.set(runId, answer);
  inboxDispatchErrors.delete(runId);
  inboxChanged();
  let ok = false;
  try {
    await rpc(answer === 'approve' ? 'machine-dispatch-approve' : 'machine-dispatch-decline', { run_id: runId });
    ok = true;
  } catch (e) {
    inboxDispatchErrors.set(runId, 'Couldn’t ' + answer + ': ' + ((e && e.message) || String(e)));
  } finally {
    inboxDispatchBusy.delete(runId);
  }
  if (ok) inboxDispatchSettled.add(runId);
  inboxChanged();
  if (ok && inboxDispatch.on) loadInboxDispatch();
  return ok;
}

// ---------------------------------------------------------------------------
// Failing jobs (crow#1980)
// ---------------------------------------------------------------------------

// A session by id, while this page lists it.
function inboxListedSession(sessionId) {
  const id = String(sessionId || '').toLowerCase();
  return (id && sessions.find((s) => String(s.id).toLowerCase() === id)) || null;
}

// The session a job last failed in.
function inboxJobSession(job) { return inboxListedSession(job.session_id); }

// "Failed 3 times in a row since …". A job retried every tick has more
// failures than its history counts.
function inboxJobStreak(job) {
  const at = new Date(job.since || '');
  const since = isNaN(at.getTime()) ? '' : ' since ' + at.toLocaleString();
  return (job.retrying ? 'Keeps failing' : 'Failed ' + job.failures + ' times in a row') + since + '.';
}

// An approved PR set to Ask me (crow#1977): Crow won't merge it until the
// operator picks Ship, and Hold puts it away.
function inboxAskCard(s, ask) {
  const card = el('article', 'inbox-card inbox-card-ask');
  card.setAttribute('role', 'listitem');
  card.dataset.sessionId = s.id;
  const head = el('div', 'inbox-card-head');
  head.appendChild(el('span', 'inbox-kind', 'Approved PR'));
  const name = el('button', 'inbox-session', s.name);
  name.type = 'button';
  name.title = 'Open ' + s.name;
  name.onclick = (e) => { e.preventDefault(); openInboxSession(s.id); };
  head.appendChild(name);
  head.appendChild(inboxWaitedNode(ask.since || null));
  card.appendChild(head);
  const body = el('div', 'inbox-body');
  body.appendChild(el('div', 'inbox-offer-text', ask.message || 'This PR is approved. Ship it?'));
  if (ask.pr_url) {
    const link = el('a', 'inbox-offer-link', ask.pr_url);
    if (/^https:\/\//.test(String(ask.pr_url))) link.href = ask.pr_url;
    link.target = '_blank';
    link.rel = 'noopener noreferrer';
    body.appendChild(link);
  }
  card.appendChild(body);
  const actions = el('div', 'agent-request-actions');
  actions.appendChild(inboxOpenButton(s.id));
  for (const [setting, cls] of [['hold', 'secondary'], ['ship', 'primary']]) {
    const b = el('button', 'agent-request-btn ' + cls + ' inbox-ask-' + setting, MERGE_SETTING_WORD[setting]);
    b.type = 'button';
    b.title = MERGE_SETTING_WORD[setting] + ': ' + MERGE_SETTING_HELP[setting] + '.';
    b.onclick = (e) => { e.preventDefault(); setMergeSetting(s.id, setting); };
    actions.appendChild(b);
  }
  card.appendChild(actions);
  return card;
}

// ---------------------------------------------------------------------------
// Dismiss
// ---------------------------------------------------------------------------

// `action` runs once at a time; when it returns, the card is gone or back.
function inboxDismissButton(title, action) {
  const b = el('button', 'agent-request-btn secondary inbox-dismiss', 'Dismiss');
  b.type = 'button';
  b.title = title;
  b.onclick = async (e) => {
    e.preventDefault();
    b.disabled = true;
    try { await action(); } finally { b.disabled = false; }
  };
  return b;
}

// Put away a card that is no session (crowd's `InboxDismissKind`).
async function dismissInboxCard(kind, id) {
  try {
    await rpc('inbox-dismiss', { kind, id });
  } catch (e) {
    alertModal('Dismiss failed: ' + ((e && e.message) || String(e)));
    return;
  }
  await refreshSessions();
}

// Whether the session's agent waits on an approval, which may be on a card of
// its own: crowd's `SessionSnoozeController.pendingApproval`, which refuses a
// snooze then.
function inboxSnoozeRefused(s) {
  return s.agent_runtime === 'sdk' ? !!s.pending_request && s.pending_request.kind !== 'user_input'
    : s.attention === 'permission_prompt';
}

// Dismiss for a session's card, or null where nothing sets it aside: the
// primary Manager, and an agent that waits for an approval.
function inboxNeedsDismiss(s, needs) {
  if (isTerminal(s)) {
    if (!needs.some((n) => n.kind === 'review_failed')) return null;
    return inboxDismissButton('You have seen it: the review moves to Done', () => finishSession(latestSession(s)));
  }
  if (isPrimaryManager(s) || inboxSnoozeRefused(s)) return null;
  return inboxDismissButton('Move the session to Later until something new needs you', async () => {
    await snoozeSession(s.id, null, []);
    inboxChanged();
  });
}

// What a card with no answer of its own is about.
const INBOX_NEED_TITLE = {
  question: 'Question', approval: 'Approval', plan: 'Plan', attention: 'Agent',
  run_failed: 'Failed run', agent_exited: 'Agent exited', review_failed: 'Review failed',
  merge_ask: 'Approved PR', merge_blocked: 'Merge blocked', rebase_stuck: 'Rebase stuck',
  review_stopped: 'Review', second_pr: 'Second PR', release: 'Release',
};

// A session that needs you for something the Inbox can't answer: what crowd
// says about it, a line for each, and the way to it.
function inboxNeedsCard({ session: s, needs, created_at }) {
  const card = el('article', 'inbox-card inbox-card-needs');
  card.setAttribute('role', 'listitem');
  card.dataset.sessionId = s.id;
  card.dataset.need = needs[0].kind;
  const head = el('div', 'inbox-card-head');
  head.appendChild(el('span', 'inbox-kind', INBOX_NEED_TITLE[needs[0].kind] || 'Needs you'));
  const name = el('button', 'inbox-session', s.name);
  name.type = 'button';
  name.title = 'Open ' + s.name;
  name.onclick = (e) => { e.preventDefault(); openInboxSession(s.id); };
  head.appendChild(name);
  head.appendChild(inboxWaitedNode(created_at || null));
  card.appendChild(head);
  if (s.ticket_title) {
    const ticket = el('div', 'inbox-ticket');
    if (s.ticket_badge) ticket.appendChild(el('span', 'inbox-ticket-badge', s.ticket_badge));
    ticket.appendChild(el('span', 'inbox-ticket-title', s.ticket_title));
    card.appendChild(ticket);
  }
  const body = el('div', 'inbox-body');
  for (const need of needs) body.appendChild(el('div', 'inbox-need-text', need.message || INBOX_NEED_TITLE[need.kind] || ''));
  const actions = inboxOpenActions(s.id);
  const dismiss = inboxNeedsDismiss(s, needs);
  if (dismiss) actions.appendChild(dismiss);
  body.appendChild(actions);
  card.appendChild(body);
  return card;
}

// What the sidebar's Needs you section shows for an entry that is no session:
// a small row that opens the Inbox.
function inboxLooseView(entry) {
  if (entry.dispatch) {
    const run = entry.dispatch;
    return { kind: 'Dispatch', text: (DISPATCH_MODE_TEXT[run.mode] || run.mode || 'Session') + (run.requested_by ? ', asked by ' + run.requested_by : '') };
  }
  if (entry.aws) return { kind: 'AWS sign-in', text: entry.aws.profile };
  if (entry.release) return { kind: 'Release', text: releaseName(entry.release) + ' can\u2019t be read' };
  if (entry.job) return { kind: 'Job failed', text: entry.job.name || '(unnamed)' };
  return { kind: 'Pipeline', text: entry.merges.repo };
}

function inboxLooseSignature(entry) {
  const view = inboxLooseView(entry);
  return JSON.stringify([view.kind, view.text]);
}

function inboxLooseRow(entry) {
  const view = inboxLooseView(entry);
  const row = el('button', 'needs-item');
  row.type = 'button';
  row.dataset.entry = inboxEntryKey(entry);
  row.title = 'Open the Inbox';
  row.appendChild(el('span', 'needs-item-kind', view.kind));
  row.appendChild(el('span', 'needs-item-text', view.text));
  row.onclick = () => selectBoard('inbox');
  return row;
}

// A scheduled job that failed at least twice in a row. It has nothing to
// answer: it goes once a run succeeds, the job is turned off or you dismiss
// it. The error is drawn as text.
function inboxJobCard(job) {
  const card = el('article', 'inbox-card inbox-card-job');
  card.setAttribute('role', 'listitem');
  card.dataset.job = job.job_id;
  const head = el('div', 'inbox-card-head');
  head.appendChild(el('span', 'inbox-kind', 'Job failed'));
  const name = el('button', 'inbox-session', job.name || '(unnamed)');
  name.type = 'button';
  name.title = 'Open this job in Settings → Jobs';
  name.onclick = (e) => { e.preventDefault(); openInboxJob(job); };
  head.appendChild(name);
  card.appendChild(head);
  const body = el('div', 'inbox-body');
  body.appendChild(el('div', 'inbox-job-error', job.error || 'It gave no reason.'));
  body.appendChild(el('div', 'inbox-note inbox-job-streak',
    inboxJobStreak(job) + ' This stays here until a run succeeds, the job is turned off or you dismiss it.'));
  card.appendChild(body);
  const actions = el('div', 'agent-request-actions');
  const session = inboxJobSession(job);
  if (session) actions.appendChild(inboxOpenButton(session.id));
  actions.appendChild(inboxDismissButton('Hide this until the job succeeds and then keeps failing again',
    () => dismissInboxCard('failing_job', job.job_id)));
  const open = el('button', 'agent-request-btn primary inbox-job-open', 'Open job');
  open.type = 'button';
  open.onclick = (e) => { e.preventDefault(); openInboxJob(job); };
  actions.appendChild(open);
  card.appendChild(actions);
  return card;
}

function openInboxJob(job) {
  if (window.openJobSettings) window.openJobSettings(job.job_id);
}

// ---------------------------------------------------------------------------
// Merge alerts (crow#1982)
// ---------------------------------------------------------------------------

// A repo whose merges cost more than usual: one card, a line per number. It
// has nothing to answer: it goes once the numbers recover or you dismiss it.
function inboxMergeCard(merges) {
  const card = el('article', 'inbox-card inbox-card-merges');
  card.setAttribute('role', 'listitem');
  card.dataset.repo = merges.repo;
  const head = el('div', 'inbox-card-head');
  head.appendChild(el('span', 'inbox-kind', 'Pipeline'));
  const name = el('button', 'inbox-session', merges.repo);
  name.type = 'button';
  name.title = 'Open the Scorecard';
  name.onclick = (e) => { e.preventDefault(); selectBoard('scorecard'); };
  head.appendChild(name);
  card.appendChild(head);
  const body = el('div', 'inbox-body');
  for (const alert of merges.alerts) body.appendChild(el('div', 'inbox-merge-line', alert.text || alert.metric));
  const at = new Date(merges.since || '');
  body.appendChild(el('div', 'inbox-note inbox-job-streak',
    (isNaN(at.getTime()) ? '' : 'Since ' + at.toLocaleString() + '. ') + 'This stays here until it recovers or you dismiss it.'));
  card.appendChild(body);
  const actions = el('div', 'agent-request-actions');
  actions.appendChild(inboxDismissButton('Hide this until another number jumps. The Scorecard still shows it',
    () => dismissInboxCard('merge_alert', merges.repo)));
  const open = el('button', 'agent-request-btn primary inbox-merge-open', 'Open Scorecard');
  open.type = 'button';
  open.onclick = (e) => { e.preventDefault(); selectBoard('scorecard'); };
  actions.appendChild(open);
  card.appendChild(actions);
  return card;
}

// ---------------------------------------------------------------------------
// AWS sign-ins (crow#2014)
// ---------------------------------------------------------------------------

const AWS_LOGIN_TIMEOUT_MS = 60000;  // crowd gives the AWS CLI 45 s to show its link
const AWS_SIGNIN_HOST = /\.(amazonaws\.com|amazonaws\.com\.cn|amazonaws\.eu|awsapps\.com|awsapps\.cn|aws)$/i;

function inboxLocal() { return typeof uiConfig !== 'undefined' && !!uiConfig && uiConfig.isLocal === true; }

// The sign-in link when it is AWS's own: crowd checks it too
// (AWSSignIn.signInURL), and this page never links anywhere else.
function inboxAwsLink(value) {
  if (typeof value !== 'string' || !value || value.length > 16384 || /\s/.test(value)) return null;
  let u;
  try { u = new URL(value); } catch (_) { return null; }
  return u.protocol === 'https:' && !u.username && !u.password && AWS_SIGNIN_HOST.test(u.hostname) ? value : null;
}

// The releases a waiting session works on, in words: those that go on, or else
// its newest. One that is live with no test listed counts as finished, and its
// session can still wait to test it.
function inboxAwsReleases(wait) {
  const rows = releaseRowsOf(wait.session_id).filter((r) => !r.unreadable);
  const open = rows.filter((r) => !r.finished);
  return (open.length ? open : rows.slice(0, 1))
    .map((r) => releaseName(r) + ': ' + (r.waits_on_you ? r.waits_on_you.text : r.headline));
}

// A profile sessions wait on: where it stands, who waits with which steps,
// and the way to sign in. Everything is drawn as text.
function inboxAwsCard(aws) {
  const card = el('article', 'inbox-card inbox-card-aws');
  card.setAttribute('role', 'listitem');
  card.dataset.profile = aws.profile;
  const head = el('div', 'inbox-card-head');
  head.appendChild(el('span', 'inbox-kind', 'AWS sign-in'));
  head.appendChild(el('span', 'inbox-aws-profile', aws.profile));
  head.appendChild(inboxWaitedNode(aws.since));
  card.appendChild(head);

  const body = el('div', 'inbox-body');
  body.appendChild(el('div', 'inbox-aws-state', aws.message || ''));
  for (const wait of aws.sessions) {
    const block = el('div', 'inbox-aws-wait');
    const line = el('div', 'inbox-aws-who');
    if (inboxListedSession(wait.session_id)) {
      const name = el('button', 'inbox-session', wait.session_name || wait.session_id);
      name.type = 'button';
      name.title = 'Open ' + (wait.session_name || wait.session_id);
      name.onclick = (e) => { e.preventDefault(); openInboxSession(wait.session_id); };
      line.appendChild(name);
    } else {
      line.appendChild(el('span', null, wait.session_name || wait.session_id));
    }
    line.appendChild(document.createTextNode(' waits to:'));
    block.appendChild(line);
    const steps = el('ul', 'inbox-aws-steps');
    for (const step of wait.steps || []) steps.appendChild(el('li', null, step));
    block.appendChild(steps);
    for (const text of inboxAwsReleases(wait)) block.appendChild(el('div', 'inbox-note inbox-aws-release', 'Release ' + text));
    body.appendChild(block);
  }
  card.appendChild(body);
  inboxAwsControls(card, aws);
  return card;
}

// The way to sign in to a profile, at the end of `card`: the sign-in that
// runs, why the last one failed, and the buttons. The release card has the
// same ones (crow#2017).
function inboxAwsControls(card, aws) {
  const flow = inboxAwsFlows.get(aws.profile) || null;
  const running = flow || aws.signing_in;
  if (running) card.appendChild(inboxAwsFlowPanel(aws, flow));
  const problem = inboxAwsErrors.get(aws.profile) || (running ? '' : aws.sign_in_error) || '';
  const err = el('div', 'agent-request-error', problem);
  err.setAttribute('role', 'alert');
  err.hidden = !problem;
  card.appendChild(err);

  const actions = el('div', 'agent-request-actions');
  const button = (label, cls, onclick) => {
    const b = el('button', 'agent-request-btn ' + cls, label);
    b.type = 'button';
    b.onclick = (e) => { e.preventDefault(); onclick(); };
    actions.appendChild(b);
    return b;
  };
  if (aws.state === 'not_added' || aws.state === 'other_account') {
    button('Open Settings', (aws.state === 'not_added' ? 'primary' : 'secondary') + ' inbox-aws-settings',
      () => { if (window.openSettings) window.openSettings('integrations'); });
  }
  if (running) {
    button('Cancel sign-in', 'secondary inbox-aws-cancel', () => cancelInboxAws(aws.profile))
      .disabled = !!flow && !flow.flowId;
  }
  if (aws.state !== 'not_added' && !flow) {
    // A window opens on the machine crowd runs on: only a browser there offers it.
    const local = inboxLocal();
    if (local) button('Sign in on this Mac', 'primary inbox-aws-browser', () => startInboxAws(aws.profile, 'browser'));
    button('Sign in from my phone', (local ? 'secondary' : 'primary') + ' inbox-aws-device',
      () => startInboxAws(aws.profile, 'device'));
  }
  if (actions.childNodes.length) card.appendChild(actions);
}

// The sign-in that runs: its link and code when this page started it.
function inboxAwsFlowPanel(aws, flow) {
  const panel = el('div', 'inbox-aws-flow');
  if (!flow) {
    panel.appendChild(el('div', 'inbox-note', 'A sign-in to this profile is running. Its link shows only on the page '
      + 'that started it. Starting another one here replaces it.'));
    return panel;
  }
  if (!flow.flowId) {
    panel.appendChild(el('div', 'inbox-note', 'Starting the sign-in…'));
    return panel;
  }
  panel.appendChild(el('div', null, flow.mode === 'browser'
    ? 'Finish signing in in the browser window that opened on this Mac. If none did, open this link there:'
    : 'Open this link on your phone or any other device' + (flow.code ? ', and check that it shows this code:' : ':')));
  const link = el('a', 'inbox-aws-link', flow.url);
  link.href = flow.url;
  link.target = '_blank';
  link.rel = 'noopener noreferrer';
  panel.appendChild(link);
  if (flow.code) panel.appendChild(el('div', 'inbox-aws-code', flow.code));
  const copy = el('button', 'agent-request-btn secondary inbox-aws-copy', 'Copy link');
  copy.type = 'button';
  copy.onclick = (e) => { e.preventDefault(); copyToClipboard(flow.url); copy.textContent = 'Copied'; };
  panel.appendChild(copy);
  panel.appendChild(el('div', 'inbox-note', 'Crow notices when you are done and tells the session.'));
  return panel;
}

async function startInboxAws(profile, mode) {
  if (inboxAwsFlows.has(profile)) return;
  const flow = { mode, flowId: null, url: null, code: null, missed: 0, seen: false };
  inboxAwsFlows.set(profile, flow);
  inboxAwsErrors.delete(profile);
  inboxChanged();
  let problem = null;
  try {
    const res = await rpc('aws-login-start', { profile, mode }, { timeoutMs: AWS_LOGIN_TIMEOUT_MS });
    const url = inboxAwsLink(res && res.url);
    if (res && res.flow_id && url) {
      flow.flowId = String(res.flow_id);
      flow.url = url;
      flow.code = typeof res.code === 'string' && res.code ? res.code : null;
    } else {
      problem = 'crowd did not return a sign-in link from AWS.';
      if (res && res.flow_id) rpc('aws-login-cancel', { flow_id: String(res.flow_id) }).catch(() => {});
    }
  } catch (e) {
    problem = (e && e.message) || String(e || 'error');
  }
  if (inboxAwsFlows.get(profile) !== flow) return;
  if (problem) {
    inboxAwsFlows.delete(profile);
    inboxAwsErrors.set(profile, problem);
  }
  inboxChanged();
}

async function cancelInboxAws(profile) {
  const flow = inboxAwsFlows.get(profile);
  const wait = inboxAwsWaits.find((w) => w.profile === profile);
  const id = flow ? flow.flowId : wait && wait.signing_in && wait.signing_in.flow_id;
  if (!id) return;
  inboxAwsErrors.delete(profile);
  try {
    await rpc('aws-login-cancel', { flow_id: id });
    if (inboxAwsFlows.get(profile) === flow) inboxAwsFlows.delete(profile);
  } catch (e) {
    inboxAwsErrors.set(profile, 'Couldn’t cancel the sign-in: ' + ((e && e.message) || String(e || 'error')));
  }
  inboxChanged();
}

// ---------------------------------------------------------------------------
// Releases (crow#2017)
// ---------------------------------------------------------------------------

// A release that waits on the operator, or a record that can't be read (then
// with no session). It has nothing to answer here: only the way to its session, or
// Dismiss for the record.
function inboxReleaseCard(s, release) {
  const card = el('article', 'inbox-card inbox-card-release');
  card.setAttribute('role', 'listitem');
  card.dataset.release = release.id;
  const head = el('div', 'inbox-card-head');
  head.appendChild(el('span', 'inbox-kind', 'Release'));
  head.appendChild(el('span', 'inbox-release-name', releaseName(release)));
  if (s) head.appendChild(inboxWaitedNode(release.waits_on_you.since));
  card.appendChild(head);
  const body = el('div', 'inbox-body');
  body.appendChild(el('div', 'inbox-offer-text', s ? release.waits_on_you.text : release.unreadable));
  if (s) {
    const line = el('div', 'inbox-aws-who', 'Session: ');
    const name = el('button', 'inbox-session', s.name);
    name.type = 'button';
    name.title = 'Open ' + s.name;
    name.onclick = (e) => { e.preventDefault(); openInboxSession(s.id); };
    line.appendChild(name);
    body.appendChild(line);
  }
  card.appendChild(body);
  if (s) card.appendChild(inboxOpenActions(s.id));
  else {
    const actions = el('div', 'agent-request-actions');
    actions.appendChild(inboxDismissButton('Hide this unless the record can\u2019t be read for another reason',
      () => dismissInboxCard('release', release.id)));
    card.appendChild(actions);
  }
  // The session may work on more than one: open it at this release.
  card.addEventListener('click', (e) => {
    if (s && e.target.closest('button')) releasePicks.set(s.id, { id: release.id, chosen: false });
  }, true);
  return card;
}

// ---------------------------------------------------------------------------
// Second PRs (crow#1833)
// ---------------------------------------------------------------------------

const OFFER_REASON_TEXT = {
  custom_link: 'linked as custom',
  worktree: 'opened from another of its worktrees',
  add_link_skip: 'add-link --type pr skipped it',
};

// Whether crowd would refuse every Spawn a child: a child runs on the SDK
// runtime, which is known to be off for work sessions here.
function inboxSpawnOff() {
  return typeof uiConfig !== 'undefined' && !!uiConfig && uiConfig.sdkWorkRuntime === false;
}

// An open PR the session opened that no session watches. Everything it
// shows is drawn as text.
function inboxOfferCard(s, offer) {
  const key = inboxOfferKey(s.id, offer.url);
  const card = el('article', 'inbox-card inbox-card-offer');
  card.setAttribute('role', 'listitem');
  card.dataset.sessionId = s.id;
  card.dataset.offer = offer.url;
  const head = el('div', 'inbox-card-head');
  head.appendChild(el('span', 'inbox-kind', 'Second PR'));
  const name = el('button', 'inbox-session', s.name);
  name.type = 'button';
  name.title = 'Open ' + s.name;
  name.onclick = (e) => { e.preventDefault(); openInboxSession(s.id); };
  head.appendChild(name);
  head.appendChild(inboxWaitedNode(offer.since || null));
  card.appendChild(head);

  const body = el('div', 'inbox-body');
  body.appendChild(el('div', 'inbox-offer-text',
    'PR #' + offer.number + ' in ' + offer.repo + ' isn\u2019t watched. Give it its own session?'));
  const link = el('a', 'inbox-offer-link', offer.url);
  if (/^https:\/\//.test(String(offer.url))) link.href = offer.url;
  link.target = '_blank';
  link.rel = 'noopener noreferrer';
  body.appendChild(link);
  const why = (Array.isArray(offer.reasons) ? offer.reasons : []).map((r) => OFFER_REASON_TEXT[r] || r);
  if (offer.branch || why.length) {
    body.appendChild(el('div', 'inbox-note inbox-offer-why',
      (offer.branch ? 'Branch ' + offer.branch : 'This session') + (why.length ? ': ' + why.join(', ') + '.' : '.')
      + ' Crow watches one PR per session.'));
  }
  if (inboxSpawnOff()) {
    body.appendChild(el('div', 'inbox-note inbox-offer-sdk-off',
      'A child runs on the SDK runtime, which is off for work sessions. Turn it on in Settings \u2192 Experimental first.'));
  }
  card.appendChild(body);

  const busy = inboxOfferBusy.get(key);
  if (busy) card.appendChild(el('div', 'inbox-note', busy === 'spawn' ? 'Starting a child\u2026' : 'Dismissing\u2026'));
  const msg = inboxOfferErrors.get(key) || '';
  const err = el('div', 'agent-request-error', msg);
  err.setAttribute('role', 'alert');
  err.hidden = !msg;
  card.appendChild(err);

  const actions = el('div', 'agent-request-actions');
  actions.appendChild(inboxOpenButton(s.id));
  if (inboxSpawnOff()) {
    const settings = el('button', 'agent-request-btn secondary inbox-offer-settings', 'Open Settings');
    settings.type = 'button';
    settings.onclick = (e) => { e.preventDefault(); if (window.openSettings) window.openSettings('experimental'); };
    actions.appendChild(settings);
  }
  const dismiss = el('button', 'agent-request-btn secondary inbox-offer-dismiss', 'Not separate work');
  dismiss.type = 'button';
  dismiss.disabled = !!busy;
  dismiss.title = 'This PR belongs with the session\u2019s own work: never offer it to this session again';
  dismiss.onclick = (e) => { e.preventDefault(); answerInboxOffer(s.id, offer.url, 'dismiss'); };
  actions.appendChild(dismiss);
  const spawn = el('button', 'agent-request-btn primary inbox-offer-spawn', 'Spawn a child');
  spawn.type = 'button';
  spawn.disabled = !!busy;
  spawn.title = 'Start a child session that owns this PR and watches it';
  spawn.onclick = (e) => { e.preventDefault(); answerInboxOffer(s.id, offer.url, 'spawn'); };
  actions.appendChild(spawn);
  card.appendChild(actions);
  return card;
}

// Spawn a child runs `spawn-child` with the session as parent and the PR;
// Not separate work runs `pr-offer-dismiss`. Either way the card leaves once
// it went, and an error keeps it, under the reason.
async function answerInboxOffer(sessionId, url, answer) {
  const key = inboxOfferKey(sessionId, url);
  if (inboxOfferBusy.has(key)) return false;
  inboxOfferBusy.set(key, answer);
  inboxOfferErrors.delete(key);
  inboxChanged();
  let ok = false;
  let notice = '';
  try {
    if (answer === 'spawn') {
      // `notify_takeover`: the parent's agent didn't run this spawn, so crowd
      // tells it itself when the child takes over one of its worktrees.
      const res = await rpc('spawn-child', { parent_session_id: sessionId, pr_url: url, notify_takeover: true });
      notice = inboxSpawnNotice(res);
    } else {
      await rpc('pr-offer-dismiss', { session_id: sessionId, url });
    }
    ok = true;
  } catch (e) {
    inboxOfferErrors.set(key, (answer === 'spawn' ? 'Couldn\u2019t spawn a child: ' : 'Couldn\u2019t dismiss: ')
      + ((e && e.message) || String(e)));
  } finally {
    inboxOfferBusy.delete(key);
  }
  if (ok) inboxOfferSettled.add(key);
  inboxChanged();
  // The card is gone, so what the operator still needs to know (a worktree
  // taken over, an agent that didn't start) goes in a dialog, as the session
  // menu shows an RPC's `warning`.
  if (notice && typeof alertModal === 'function') alertModal(notice, { title: 'Child session started' });
  return ok;
}

// What a Spawn a child answer leaves the operator to know: spawn-child's
// `warning` (a takeover of the parent's worktree, an agent that didn't
// start and how to start it), and what became of crowd's notice to the
// parent's agent about the takeover (`parent_notice`): sent, queued for an
// SDK agent that can't take a message yet, or not sent. Empty for a clean
// spawn.
function inboxSpawnNotice(res) {
  const warning = res && typeof res.warning === 'string' ? res.warning.trim() : '';
  if (!warning) return '';
  switch (res.parent_notice) {
    case 'sent':
      return warning + ' Crow told the parent session\u2019s agent.';
    case 'queued':
      return warning + ' Crow queued the notice for the parent session\u2019s agent, which can\u2019t take a '
        + 'message right now: it gets it as soon as it can.';
    case 'not_sent':
      return warning + ' Crow couldn\u2019t tell the parent session\u2019s agent (it isn\u2019t running or can\u2019t '
        + 'take a message): tell it before it works there again.';
    default:
      return warning;
  }
}
