'use strict';
// Crow web UI — the release card (crow#2017): where a release stands, at the
// top of the session that works on it. What the operator does on it, such as
// approving the tag, is in release-approve.js (crow#2018).
//
// Where it reads:
//   - `list-sessions` lists every release a session works on (`releases`):
//     its version, a few words, and what it waits on the operator for. The
//     Inbox and the session's row read the same lines. One that others wait
//     for (`holds_lane`) is there without a session too, and shows in the
//     primary Manager when its session is gone (crow#2019). So is one with a
//     later check that needs the operator (`later_waits`, crow#2021).
//   - `release-get` has the open session's release in full. crowd works out
//     its steps and words (`card`, CrowEngine's ReleaseCard); this file draws
//     them. It is read again with every `list-sessions`. crowd works it out
//     each time, and sends it again only when it changed (rpc.js).
//   - `aws_waits` (inbox.js) says whether the session waits on an AWS sign-in.
//     The sign-in buttons are the Inbox's own.
//
// It is Crow's card and not one an agent draws (agent-components.js): nothing
// an agent shows can look like it, stand in for it or change it. What an agent
// wrote into the record is drawn as text.

// The last `releases` of list-sessions, readable ones and not, and what they
// were drawn from.
let releaseRows = [];
let releaseRowsSig = '';
// release id → { data, at, error, loading, again }: `at` is when it was last
// read, `error` why the last read failed. The last good read stays.
const releaseReads = new Map();
// release id → the session it was last listed for: a record that can't be
// read any more doesn't say.
const releaseSessionOf = new Map();
// session id → the release its card shows.
const releasePicks = new Map();
// The session and release the card last drew.
let releaseDrawn = null;

// It is read every ten seconds. Later than this, crowd doesn't answer.
const RELEASE_OLD_MS = 60000;
const RELEASE_OPEN_KEY = 'crow.release.open';
let releaseOpenChoice = localStorage.getItem(RELEASE_OPEN_KEY);

// Each state's sign, and the word a screen reader hears. The step's own text
// says it too, so neither the sign nor its colour is the only one.
const RELEASE_STATES = {
  done: ['✓', 'Done'], flawed: ['⚠\uFE0E', 'Done, needs a look'], now: ['●', 'Under way'], waits: ['!', 'Waits on you'],
  held: ['‖', 'Held'], problem: ['✗', 'Problem'], unknown: ['?', 'Not known'], later: ['○', 'Not yet'],
};
const RELEASE_SIGN_IN = 'Sign in to AWS to go on';

// ---------------------------------------------------------------------------
// The releases of a session
// ---------------------------------------------------------------------------

function sameReleaseSession(a, b) { return !!a && !!b && String(a).toLowerCase() === String(b).toLowerCase(); }

// Its card is needed when its session is over, too: other releases wait for
// this one, or a check that waited for its date needs the operator.
function releaseOutlives(row) { return !!(row.holds_lane || row.later_waits); }

// The session whose page has a release's card: its own, or the primary Manager
// when that is gone and the card is needed all the same.
function releaseHome(row) {
  const id = row.session_id || releaseSessionOf.get(row.id) || null;
  const own = inboxListedSession(id);
  if (own) return own.id;
  return releaseOutlives(row) && inboxListedSession(PRIMARY_MANAGER_ID) ? PRIMARY_MANAGER_ID : id;
}

function releaseRowsOf(sessionId) { return releaseRows.filter((r) => sameReleaseSession(releaseHome(r), sessionId)); }

// The release the card shows: the operator's pick, else one that waits on the
// operator (the one it showed first), else the one it showed while that isn't
// finished, one under way, or the newest (crowd lists the newest first).
function releaseShown(sessionId) {
  const rows = releaseRowsOf(sessionId);
  const pick = releasePicks.get(sessionId);
  const held = pick && rows.find((r) => r.id === pick.id);
  if (held && (pick.chosen || held.waits_on_you)) return held;
  const row = rows.find((r) => r.waits_on_you) || (held && !held.finished && held) || rows.find((r) => !r.finished) || rows[0] || null;
  if (row) releasePicks.set(sessionId, { id: row.id, chosen: false });
  return row;
}

// The AWS sign-ins the session waits on: [{ aws, steps }].
function releaseAwsWaits(sessionId) {
  const found = [];
  for (const aws of inboxAwsWaits) {
    const mine = aws.sessions.filter((w) => sameReleaseSession(w.session_id, sessionId));
    if (mine.length) found.push({ aws, steps: [].concat(...mine.map((w) => w.steps || [])) });
  }
  return found;
}

function releaseName(row) { return row.version ? row.repo + ' ' + row.version : row.id; }

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

// After each `list-sessions`: its `releases`.
function releaseOnRows(rows) {
  const next = Array.isArray(rows) ? rows.filter((r) => r && r.id) : [];
  releaseRows = next;
  for (const r of next) if (r.session_id) releaseSessionOf.set(r.id, r.session_id);
  // A session that ended or went moves its release, too.
  const sig = JSON.stringify(next.map((r) => { const s = inboxListedSession(releaseHome(r)); return [r, s && s.id, s && s.status]; }));
  const changed = sig !== releaseRowsSig;
  releaseRowsSig = sig;
  if (changed && typeof inboxChanged === 'function') inboxChanged();
  releaseOnSession();
}

// The open session changed, or may have a newer record: draw, then read.
function releaseOnSession() {
  renderReleaseCard();
  const row = selectedId ? releaseShown(selectedId) : null;
  if (row) loadRelease(row.id);
}

// The login expired: nothing of a release stays, on the page or in memory, and
// a read that is still under way brings nothing back.
function clearReleaseData() {
  releaseRows = [];
  releaseRowsSig = '';
  releaseReads.clear();
  releaseSessionOf.clear();
  releasePicks.clear();
  releaseActs.clear();
  dropHeldReplies();
  renderReleaseCard();
}

async function loadRelease(id) {
  let read = releaseReads.get(id);
  if (!read) {
    read = { data: null, at: 0, error: null, loading: false, again: false };
    releaseReads.set(id, read);
  }
  // A read under way may have started before the change this one is about.
  if (read.loading) { read.again = true; return; }
  read.loading = true;
  try {
    const res = await rpc('release-get', { release: id });
    if (releaseReads.get(id) !== read) return;
    if (!res || !res.release || !res.release.card) throw new Error('crowd sent no card');
    read.data = res.release;
    read.at = Date.now();
    read.error = null;
  } catch (e) {
    read.error = (e && e.message) || String(e || 'error');
  }
  read.loading = false;
  renderReleaseCard();
  if (read.again) { read.again = false; loadRelease(id); }
}

// ---------------------------------------------------------------------------
// Words
// ---------------------------------------------------------------------------

// "14:02", or "Dec 26, 14:02" on another day.
function releaseWhen(value) {
  const at = new Date(value || '');
  if (isNaN(at.getTime())) return '';
  const time = { hour: '2-digit', minute: '2-digit' };
  return at.toDateString() === new Date().toDateString()
    ? at.toLocaleTimeString([], time) : at.toLocaleString([], Object.assign({ month: 'short', day: 'numeric' }, time));
}

// "14:02 (12m ago)".
function releaseWhenAgo(value) {
  const ago = relTime(new Date(value).toISOString());
  return releaseWhen(value) + (ago ? ' (' + (ago === 'just now' ? ago : ago + ' ago') + ')' : '');
}

function releaseCount(n, what) { return n + ' ' + what + (n === 1 ? '' : 's'); }

// How old what the card shows is: { warn, text }. `warn` when it can be out
// of date or couldn't be read.
function releaseAge(read) {
  if (read && read.error) {
    return { warn: true, text: 'Crow can’t read this release: ' + read.error
      + (read.data ? '\nWhat you see is from ' + releaseWhenAgo(read.at) + '.' : '') };
  }
  if (!read || !read.data) return { warn: false, text: 'Loading…' };
  if (Date.now() - read.at > RELEASE_OLD_MS) {
    return { warn: true, text: 'This can be out of date. Crow last answered at ' + releaseWhenAgo(read.at) + '.' };
  }
  const { card, watch, watching } = read.data;
  const look = card.look || {};
  const last = look.at ? 'Last read from GitHub at ' + releaseWhenAgo(look.at) + '.'
    : 'Crow hasn’t read GitHub since it started.';
  if (look.failing) return { warn: true, text: (look.problem || 'GitHub can’t be read.') + '\nThis can be out of date. ' + last };
  if (look.late) return { warn: true, text: 'This can be out of date. ' + last };
  const note = look.problem ? look.problem + '\n' : '';
  if (watching) return { warn: !!note, text: note + last };
  const settled = !!watch && ['live', 'published', 'nothing_to_deploy'].includes(watch.state);
  if (settled || !watch) return { warn: !!note, text: note + (watch ? 'Settled at ' + releaseWhen(watch.since) + '.' : last) };
  return { warn: true, text: note + 'Crow has stopped following this release, so this can be out of date. It is from '
    + releaseWhenAgo(watch.since) + '. To look again, run crow release watch.' };
}

// The card's steps and headline, with the AWS sign-in the session waits on.
// What went wrong, or waits on the operator besides, stays in both: the sign-in
// is one more thing, and a folded card shows nothing else.
function releaseView(card, waits) {
  let steps = card.steps || [];
  if (!waits.length) return { steps, headline: card.headline };
  const [plan, tag, deploy] = steps;
  const at = !deploy || ['done', 'flawed', 'unknown'].includes(deploy.state) ? 'test'
    : plan && tag && tag.state !== 'done' && plan.state !== 'done' ? 'plan' : null;
  const goingWell = (s) => ['done', 'now', 'later'].includes(s.state);
  const well = !card.waits_on_you && steps.every(goingWell);
  steps = steps.map((s) => {
    if (s.key !== at || s.state === 'done') return s;
    return Object.assign({}, s, goingWell(s) ? { state: 'waits', text: 'needs AWS', at: null } : { text: s.text + ', needs AWS' });
  });
  return { steps, headline: well ? RELEASE_SIGN_IN : card.headline + '. ' + RELEASE_SIGN_IN };
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

function releaseLink(text, url, cls) {
  const safe = typeof url === 'string' && /^https:\/\//i.test(url);
  const a = el(safe ? 'a' : 'span', cls || 'release-link', text);
  if (safe) { a.href = url; a.target = '_blank'; a.rel = 'noopener noreferrer'; }
  return a;
}

function releaseSteps(steps) {
  const list = el('ol', 'release-steps');
  list.setAttribute('aria-label', 'Steps');
  const current = steps.find((s) => !['done', 'flawed', 'later'].includes(s.state));
  for (const s of steps) {
    const [sign, word] = RELEASE_STATES[s.state] || RELEASE_STATES.unknown;
    const step = el('li', 'release-step');
    step.dataset.step = s.key;
    step.dataset.state = s.state;
    if (s === current) step.setAttribute('aria-current', 'step');
    const name = el('div', 'release-step-name');
    const mark = el('span', 'release-sign', sign);
    mark.setAttribute('aria-hidden', 'true');
    name.appendChild(mark);
    name.appendChild(el('span', 'release-step-label', s.label));
    name.appendChild(el('span', 'release-sr', ': ' + word + '. '));
    step.appendChild(name);
    step.appendChild(el('div', 'release-step-text', s.text));
    if (s.at) {
      const at = el('time', 'release-step-at', releaseWhen(s.at));
      at.dateTime = s.at;
      step.appendChild(at);
    }
    list.appendChild(step);
  }
  return list;
}

// A row of the facts: a label, and text or a list. Items past the sixth are
// counted.
const RELEASE_ITEMS = 6;
function releaseFact(facts, label, value) {
  const row = el('div', 'release-fact');
  row.appendChild(el('dt', null, label));
  const dd = el('dd');
  if (Array.isArray(value)) {
    const list = el('ul', 'release-items');
    for (const item of value.slice(0, RELEASE_ITEMS)) {
      const li = el('li');
      li.append(...[].concat(item));
      list.appendChild(li);
    }
    if (value.length > RELEASE_ITEMS) list.appendChild(el('li', 'release-more', 'and ' + (value.length - RELEASE_ITEMS) + ' more'));
    dd.appendChild(list);
  } else {
    dd.append(...[].concat(value));
  }
  row.appendChild(dd);
  facts.appendChild(row);
}

// What a test left in production stays on the card until it is cleaned up.
function releaseLeft(facts, r) {
  const left = r.objects.filter((o) => !o.cleaned_at);
  if (left.length) releaseFact(facts, 'Left in production', left.map((o) => '○ ' + o.name + (o.note ? ': ' + o.note : '')));
}

// The checks that wait for a date (crow#2021), each with its sign and where it
// stands. A late one says so.
const RELEASE_LATER = {
  waits: ['○', () => 'once the release is live'], later: ['○', (c) => 'due ' + releaseWhen(c.due_at)],
  approval: ['!', () => 'due, not approved'], person: ['!', () => 'due, for you to check'], due: ['●', () => 'due, starts soon'],
  running: ['●', () => 'being checked now'], aws: ['‖', () => 'waits for an AWS sign-in'], stuck: ['!', () => 'no session said how it went'],
  held: ['‖', () => 'held'], passed: ['✓', () => 'passed'], failed: ['✗', () => 'failed'], skipped: ['–', () => 'skipped'],
  not_needed: ['–', () => 'no longer needed'], moved: ['→', (c) => 'moved to ' + c.moved_to],
};
function releaseLater(facts, r) {
  const checks = r.card.later || [];
  if (!checks.length) return;
  releaseFact(facts, 'Later checks', checks.map((c) => {
    const [sign, words] = RELEASE_LATER[c.state] || ['?', () => c.state];
    return sign + ' ' + c.what + ': ' + words(c) + (c.at ? ', ' + releaseWhen(c.at) : '') + (c.late ? ' (' + c.late + ' late)' : '')
      + (c.note ? '. ' + c.note : '') + (c.problem ? '. ' + c.problem : '');
  }));
}

// The session that is told what the operator does here. One that is archived or
// gone isn't: crowd tells the primary Manager instead (ReleaseMessenger).
function releaseAgent(r) { const s = inboxListedSession(r.session); return s && s.status !== 'archived' ? s : null; }

function releaseShips(r) { return releaseCount(r.changes.length, 'change') + ' since ' + r.since; }

const RELEASE_BLOCKER = { hold: 'On hold', question: 'Not answered', after: 'Waits' };

function releaseBeforeTag(facts, r) {
  const notes = (kind) => r.notes.filter((n) => n.kind === kind);
  releaseFact(facts, 'Ships', releaseShips(r));
  const risky = notes('risk').map((n) => [n, r.changes.find((c) => c.id === n.name)]).filter(([, change]) => change);
  releaseFact(facts, 'Risky', risky.length
    ? risky.map(([n, c]) => [releaseLink(c.id, c.url), ' ' + c.title + ': ' + n.note]) : 'None noted');
  releaseFact(facts, 'Held or unanswered', r.blockers.length
    ? r.blockers.map((b) => (RELEASE_BLOCKER[b.kind] || b.kind) + (b.change ? ' (' + b.change + ')' : '') + ': ' + b.text) : 'None');
  if (r.no_tag) releaseFact(facts, 'Not to be tagged', r.no_tag.windows.join('; ') + ' (' + r.no_tag.time_zone + ')');
  const checks = notes('check').map((n) => (n.commit === r.commit
    ? (n.result === 'passed' ? '✓ Passed: ' : '✗ Failed: ') + n.name + (n.note ? ' (' + n.note + ')' : '') + ', ' + releaseWhen(n.at)
    : '○ Not checked at this commit: ' + n.name + ' ' + n.result + ' at ' + n.commit.slice(0, 7)));
  const look = r.card.look || {};
  if (look.at && r.watch && r.watch.state === 'planned') checks.push('✓ The tag is free, ' + releaseWhen(look.at));
  releaseFact(facts, 'Last checks', checks.length ? checks : 'None yet');
  const baselines = notes('baseline');
  const taken = baselines.filter((n) => n.result === 'taken').length;
  const missing = baselines.filter((n) => n.result !== 'taken').map((n) => n.name + (n.note ? ' (' + n.note + ')' : ''));
  releaseFact(facts, 'Baselines', !baselines.length ? 'None noted'
    : taken + ' of ' + baselines.length + ' taken' + (missing.length ? '. Missing: ' + missing.join(', ') : ''));
  releaseLater(facts, r);
}

function releaseAfterTag(facts, r) {
  if (r.card.production) releaseFact(facts, 'Production', r.card.production);
  releaseFact(facts, 'What happened', r.watch.detail);
  const red = (known) => r.watch.red_jobs.filter((j) => !!j.known === known)
    .map((j) => [releaseLink(j.job, j.url), ' in ' + j.workflow + ': ' + j.conclusion.replace(/_/g, ' ') + (known ? '. Expected: ' + j.known : '')]);
  const failed = red(false);
  const deploy = r.run && r.run.deploy_conclusion;
  if (deploy && deploy !== 'success' && deploy !== 'skipped') {
    failed.unshift([releaseLink('The deploy job', r.run.url), ' in ' + r.run.workflow + ': ' + deploy.replace(/_/g, ' ')]);
  }
  if (failed.length) releaseFact(facts, 'What failed', failed);
  const expected = red(true);
  if (expected.length) releaseFact(facts, 'Red as expected', expected);
  if (r.closed) releaseFact(facts, 'Closed', 'By ' + r.closed.by + ', ' + releaseWhen(r.closed.at) + ': ' + r.closed.reason);
  releaseLeft(facts, r);
  const tests = r.tests.filter((t) => !t.moved_to);
  const moved = r.tests.filter((t) => t.moved_to).map((t) => t.title + ' → ' + t.moved_to);
  if (moved.length) releaseFact(facts, 'Tests that moved', moved);
  const bad = tests.filter((t) => t.result === 'failed');
  if (tests.length) {
    const done = tests.filter((t) => t.result).length;
    const count = done + ' of ' + tests.length + ' done';
    releaseFact(facts, 'Tests', bad.length
      ? [count].concat(bad.map((t) => '✗ Failed: ' + t.title + (t.note ? ' (' + t.note + ')' : ''))) : count);
  }
  releaseLater(facts, r);
  releaseFact(facts, 'Changes', releaseShips(r));
}

// The sign-in the session waits on: which steps wait, which tests don't need
// it, and the Inbox's own controls. Swapped whole when anything in it changes:
// its buttons close over the sign-in they are for.
function releaseAwsBlock(waits, r) {
  const block = el('div', 'release-aws');
  block.tabIndex = -1; // holds the focus while a sign-in starts
  const waiting = new Set([].concat(...waits.map((w) => w.steps)));
  for (const { aws, steps } of waits) {
    const part = el('div', 'release-aws-profile');
    part.dataset.profile = aws.profile;
    part.appendChild(el('div', 'inbox-aws-state', aws.message || ''));
    const facts = el('dl', 'release-facts');
    releaseFact(facts, 'Waiting on it', steps);
    if (r && aws === waits[waits.length - 1].aws) {
      // `crow aws wait` keeps each step on one line, so compare them that way.
      const free = r.tests.filter((t) => !t.result && !t.moved_to && !waiting.has(t.title.split(/\s+/).join(' '))).map((t) => t.title);
      releaseFact(facts, 'Can run without it', free.length ? free : 'No other test is listed');
    }
    part.appendChild(facts);
    inboxAwsControls(part, aws);
    block.appendChild(part);
  }
  return domMorphMark(block, 'replace', JSON.stringify([
    waits, [...inboxAwsFlows], [...inboxAwsErrors], inboxLocal(), r ? r.tests : null]));
}

// Open unless the operator closed it. A phone starts with the steps, the
// headline and any sign-in, so the conversation keeps its room.
function releaseIsOpen() {
  if (releaseOpenChoice === '1' || releaseOpenChoice === '0') return releaseOpenChoice === '1';
  return !(window.matchMedia && window.matchMedia('(max-width: 720px)').matches);
}

function toggleReleaseCard() {
  releaseOpenChoice = releaseIsOpen() ? '0' : '1';
  localStorage.setItem(RELEASE_OPEN_KEY, releaseOpenChoice);
  renderReleaseCard();
}

function pickRelease(id) {
  if (!selectedId) return;
  releasePicks.set(selectedId, { id, chosen: true });
  releaseOnSession();
  const pick = document.getElementById('release-pick');
  if (pick) pick.focus();
}

function buildReleaseCard(root, rows, row, read, waits) {
  const r = read && read.data;
  const head = el('div', 'release-head');
  const title = el('h2', 'release-title');
  title.appendChild(el('span', 'release-kind', 'Release'));
  title.appendChild(el('span', 'release-name', releaseName(row)));
  head.appendChild(title);
  if (r) {
    const commit = el('span', 'release-commit', 'commit ');
    commit.appendChild(releaseLink(r.commit.slice(0, 7), 'https://github.com/' + r.repo + '/commit/' + r.commit));
    head.appendChild(commit);
  }
  if (rows.length > 1) {
    const pick = el('select', 'release-pick');
    pick.id = 'release-pick';
    pick.setAttribute('aria-label', 'Release to show');
    for (const other of rows) {
      const option = el('option', null, releaseName(other) + ': ' + (other.headline || 'can’t be read'));
      option.value = other.id;
      pick.appendChild(option);
    }
    pick.value = row.id;
    pick.onchange = (e) => pickRelease(e.currentTarget.value);
    head.appendChild(pick);
  }
  const open = releaseIsOpen();
  if (r) {
    const toggle = el('button', 'release-toggle', open ? 'Less' : 'Details');
    toggle.type = 'button';
    toggle.setAttribute('aria-expanded', String(open));
    toggle.setAttribute('aria-controls', 'release-body');
    toggle.onclick = () => toggleReleaseCard();
    head.appendChild(toggle);
  }
  root.appendChild(head);

  const view = r ? releaseView(r.card, waits) : { steps: [], headline: waits.length ? RELEASE_SIGN_IN : row.headline || 'Can’t be read' };
  if (view.steps.length) root.appendChild(releaseSteps(view.steps));
  const headline = el('div', 'release-headline', view.headline);
  headline.setAttribute('role', 'status');
  root.appendChild(headline);
  const age = releaseAge(row.unreadable ? { error: row.unreadable, data: r, at: read ? read.at : 0 } : read);
  if (age.warn || !r) root.appendChild(el('div', 'release-age' + (age.warn ? ' release-warn' : ''), (age.warn ? '⚠\uFE0E ' : '') + age.text));
  if (waits.length) root.appendChild(releaseAwsBlock(waits, r));
  if (!r) return;
  if (releaseOutlives(row) && !releaseAgent(r)) {
    const why = row.holds_lane ? 'other releases may wait for this one' : 'a later check of it needs you';
    root.appendChild(el('div', 'release-note release-orphan', inboxListedSession(r.session)
      ? 'Its session is archived, and ' + why + '. What you ask of the session goes to the Manager.'
      : (r.session ? 'Its session is gone' : 'It has no session')
        + ', and ' + why + '. It shows here until ' + (row.holds_lane ? 'they don’t' : 'that is settled')
        + ', and what you ask of its session goes to this Manager.'));
  }
  const approvals = releaseApprovalBlock(r, read);
  if (approvals) root.appendChild(approvals);

  const body = el('div', 'release-body');
  body.id = 'release-body';
  body.hidden = !open;
  // It scrolls when it is long, and the keyboard has to reach that.
  body.tabIndex = 0;
  body.setAttribute('role', 'group');
  body.setAttribute('aria-label', 'Release details');
  const facts = el('dl', 'release-facts');
  const tagged = !!(r.watch && r.watch.tag);
  if (tagged) releaseAfterTag(facts, r); else releaseBeforeTag(facts, r);
  releaseApprovalFacts(facts, r);
  body.appendChild(facts);
  const links = el('div', 'release-links');
  if (r.page) links.appendChild(releaseLink('Release page', r.page));
  if (r.run) links.appendChild(releaseLink('GitHub run', r.run.url));
  if (tagged) {
    links.appendChild(releaseLink('Tag ' + r.version, 'https://github.com/' + r.repo + '/releases/tag/' + encodeURIComponent(r.version)));
  }
  if (links.childNodes.length) body.appendChild(links);
  if (!age.warn) body.appendChild(el('div', 'release-age', age.text));
  root.appendChild(body);
}

// Updated in place, so the reader keeps their focus and their place, and a
// screen reader hears only a headline that changed.
function renderReleaseCard() {
  const root = document.getElementById('detail-release');
  if (!root) return;
  const row = selectedId ? releaseShown(selectedId) : null;
  root.classList.toggle('has-release', !!row);
  if (!row) {
    if (root.firstChild) root.textContent = '';
    root.removeAttribute('role');
    root.removeAttribute('aria-label');
    releaseDrawn = null;
    return;
  }
  const rows = releaseRowsOf(selectedId);
  const read = releaseReads.get(row.id) || null;
  // The session waits, so its card says so, whatever crowd makes of the release:
  // it can't know of a test nobody listed.
  const waits = releaseAwsWaits(selectedId);
  const fresh = el('div');
  buildReleaseCard(fresh, rows, row, read, waits);
  const key = selectedId + '\n' + row.id;
  root.setAttribute('role', 'region');
  root.setAttribute('aria-label', 'Release ' + releaseName(row));
  if (releaseDrawn !== key || !root.firstChild) {
    root.textContent = '';
    root.append(...fresh.childNodes);
  } else {
    const active = document.activeElement;
    const swapped = active && active.closest && active.closest('#detail-release .release-aws, #detail-release .release-approvals');
    const block = swapped && '.' + swapped.classList[0];
    domMorphChildren(root, fresh);
    const pick = root.querySelector('#release-pick');
    if (pick && pick.value !== row.id) pick.value = row.id;
    // The controls were swapped under the focus. Among the approvals it goes
    // to the same one or to the block itself, never to another button.
    if (block && !root.contains(active)) {
      const controls = [...root.querySelectorAll(block + ' button:not([disabled]), ' + block + ' a[href]')];
      const next = controls.find((c) => c.className === active.className && c.dataset.offer === active.dataset.offer)
        || (block === '.release-aws' && controls[0]) || root.querySelector(block);
      if (next) next.focus();
    }
  }
  releaseDrawn = key;
  releaseFollowPush();
}
