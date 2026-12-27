'use strict';
// Crow web UI — what the operator does on a release's card (crow#2018): approve,
// tag, cancel, hold, stop. Only while the trial `release.approvals` is on: then
// crowd puts `approvals` on the card (CrowEngine's ReleaseApprovals), and
// without it nothing here draws anything.
//
// Each approval opens a dialog that lists all it covers. Confirming sends back
// what the dialog showed (`shown`), and crowd refuses it when that is no longer
// how things are. crowd counts the ten seconds before a push, too: this file
// only shows them, so closing the page neither stops nor hurries the tag.
//
// Nothing an agent shows can do any of this: these calls answer only this page.

// release id → { busy, error, lines, at }: a call under way, or why the last one
// came to nothing. That shows for a while, or until the next one.
const releaseActs = new Map();
const RELEASE_ERROR_MS = 120000;
let releaseTimer = null;

const RELEASE_APPROVED = { recipe: 'The recipe', reads: 'Checks that only read', tag: 'The tag', tests: 'Tests', filing: 'Filing what was found' };

function releaseAct(id) {
  const act = releaseActs.get(id);
  return act && (act.busy || Date.now() - act.at < RELEASE_ERROR_MS) ? act : { busy: false, error: '', lines: [], at: 0 };
}

function setReleaseAct(id, act) { releaseActs.set(id, Object.assign({ busy: false, error: '', lines: [], at: Date.now() }, act)); }

// A dialog took the focus: back to its button, or to the block while a call runs.
function focusReleaseControl(selector) {
  const node = document.querySelector('#detail-release .release-approvals ' + (selector || ''))
    || document.querySelector('#detail-release .release-approvals');
  if (node) node.focus();
}

function releaseOfferLabel(offer) {
  const n = offer.shown.items.length;
  switch (offer.kind) {
    case 'recipe': return 'Approve the recipe';
    case 'reads': return 'Approve ' + releaseCount(n, 'check');
    case 'tag': return 'Tag and deploy';
    case 'tests': return 'Approve ' + releaseCount(n, 'test');
    case 'filing': return 'File ' + releaseCount(n, 'finding');
    default: return offer.title;
  }
}

// ---------------------------------------------------------------------------
// Asking crowd
// ---------------------------------------------------------------------------

// Runs one call for a release and shows what came of it. A reply that was lost
// isn't a failure: the next read says how things are.
async function releaseCall(id, method, params) {
  if (releaseAct(id).busy) return null;
  setReleaseAct(id, { busy: true });
  renderReleaseCard();
  focusReleaseControl();
  let res = null, error = '';
  try {
    res = await rpc(method, Object.assign({ release: id }, params));
  } catch (e) {
    error = (e && e.message) || String(e || 'error');
  }
  if (!releaseActs.has(id)) return null; // the login expired meanwhile
  if (res && res.already) {
    const was = res.approval;
    error = 'This was approved already' + (was ? ', by ' + was.by + ' at ' + releaseWhen(was.at) + '. ' + was.state : '') + '.';
  } else if (res && res.refused) error = res.refused + '.';
  setReleaseAct(id, { error, lines: (res && res.difference) || [] });
  const read = releaseReads.get(id);
  if (read && res && res.release && res.release.card) {
    read.data = res.release;
    read.at = Date.now();
    read.error = null;
  }
  renderReleaseCard();
  // Also after an error: it may have been done.
  loadRelease(id);
  return res;
}

function releaseList(items, cls) {
  const list = el('ul', cls || 'release-dialog-items');
  for (const item of items) list.appendChild(el('li', null, item));
  return list;
}

// What a dialog says about an offer: everything it covers, however long.
function releaseOfferBody(r, offer) {
  const body = el('div', 'release-dialog');
  const items = offer.shown.items;
  if (offer.kind === 'tag') {
    const facts = el('dl', 'release-facts');
    releaseFact(facts, 'Repo', r.repo);
    releaseFact(facts, 'Version', r.version);
    releaseFact(facts, 'Commit', offer.shown.commit);
    releaseFact(facts, 'Ships', releaseShips(r));
    body.appendChild(facts);
    body.appendChild(el('div', 'release-dialog-lead', 'What happens'));
    body.appendChild(releaseList(items));
    body.appendChild(el('div', null, 'Crow waits 10 seconds before it pushes, and you can cancel until then. '
      + 'Closing this page doesn’t cancel it. A tag that was pushed stays.'));
  } else {
    const lead = {
      recipe: 'It says what a tag starts and how Crow tells what is live. It counts for this repo’s later releases too, until it changes.',
      reads: 'The session may run these. They change nothing.',
      tests: 'The session may run these. Each says what it changes.',
      filing: 'The session may file these as issues.',
    }[offer.kind];
    if (lead) body.appendChild(el('div', null, lead));
    body.appendChild(releaseList(items));
  }
  if (offer.warnings.length) {
    body.appendChild(el('div', 'release-dialog-lead', 'Before you go on'));
    body.appendChild(releaseList(offer.warnings));
  }
  return body;
}

async function approveRelease(r, offer) {
  const ok = await modalDialog({
    title: offer.kind === 'tag' ? 'Tag ' + releaseName(r) + '?' : offer.title + ': ' + releaseName(r),
    body: releaseOfferBody(r, offer), okLabel: offer.kind === 'tag' ? 'Tag ' + r.version : 'Approve', careful: true,
  });
  if (!ok) return focusReleaseControl('[data-offer="' + offer.id + '"]');
  await releaseCall(r.id, 'release-approve', { id: offer.id, shown: offer.shown });
}

function cancelReleaseTag(r, approval) { return releaseCall(r.id, 'release-tag-cancel', { id: approval }); }

async function stopRelease(r, stopped) {
  if (stopped) {
    const ok = await modalDialog({
      title: 'Stop ' + releaseName(r) + '?', okLabel: 'Stop it', danger: true, careful: true,
      body: 'It isn’t tagged, and its approvals end. The session is told to stop. You can take this back here, and approve again.',
    });
    if (!ok) return focusReleaseControl('.release-stop-btn');
  }
  await releaseCall(r.id, 'release-stop', { stopped });
}

async function holdRelease(r) {
  const body = el('div', 'release-dialog');
  const field = (label, input, id) => {
    const text = el('label', null, label);
    text.htmlFor = input.id = id;
    input.className = 'text-prompt-input';
    body.append(text, input);
    return input;
  };
  const change = field('What waits', el('select'), 'release-hold-change');
  for (const [value, text] of [['', 'The whole release']].concat(r.changes.map((c) => [c.id, c.id + ' ' + c.title]))) {
    const option = el('option', null, text);
    option.value = value;
    change.appendChild(option);
  }
  const reason = field('Why', el('input'), 'release-hold-reason');
  reason.maxLength = 500;
  body.appendChild(el('div', null, 'A hold keeps the whole release from being tagged, also when it names one change.'));
  const asked = modalDialog({ title: 'Hold ' + releaseName(r), body, okLabel: 'Hold' });
  reason.focus();
  if (!await asked) return focusReleaseControl('.release-hold-btn');
  if (!reason.value.trim()) {
    setReleaseAct(r.id, { error: 'Nothing was held: say why.' });
    renderReleaseCard();
    return focusReleaseControl('.release-hold-btn');
  }
  await releaseCall(r.id, 'release-hold', Object.assign({ reason: reason.value.trim() }, change.value ? { change: change.value } : {}));
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

function releaseSecondsLeft(read) {
  const push = read && read.data && read.data.card.approvals && read.data.card.approvals.push;
  if (!push || push.state !== 'counting') return null;
  return Math.max(0, push.seconds_left - Math.floor((Date.now() - read.at) / 1000));
}

function releaseCountdownText(version, left) {
  return left > 0 ? 'Crow tags ' + version + ' in ' + releaseCount(left, 'second') + '.' : 'Crow tags ' + version + ' now.';
}

// Under the headline, on a folded card too: what waits on the operator.
// Swapped whole when anything it was built from changes: its buttons close
// over the offers they are for.
function releaseApprovalBlock(r, read) {
  const approvals = r.card.approvals;
  if (!approvals) return null;
  const act = releaseAct(r.id);
  const block = el('div', 'release-approvals');
  block.tabIndex = -1; // holds the focus while a call is under way
  const button = (parent, label, cls, onclick) => {
    const b = el('button', 'agent-request-btn ' + cls, label);
    b.type = 'button';
    b.disabled = act.busy;
    b.onclick = (e) => { e.preventDefault(); onclick(); };
    parent.appendChild(b);
    return b;
  };

  const push = approvals.push;
  if (push && push.state === 'counting') {
    const line = el('div', 'release-countdown');
    const timer = el('span', 'release-countdown-text', releaseCountdownText(r.version, releaseSecondsLeft(read)));
    timer.setAttribute('role', 'timer');
    line.appendChild(timer);
    line.appendChild(el('span', 'release-countdown-by', 'Approved by ' + push.by + ', ' + releaseWhen(push.at)));
    button(line, 'Cancel', 'secondary release-cancel', () => cancelReleaseTag(r, push.approval));
    block.appendChild(line);
  }
  if (approvals.note) block.appendChild(el('div', 'release-note', approvals.note));

  if (act.error) {
    const problem = el('div', 'release-refused');
    problem.setAttribute('role', 'alert');
    problem.appendChild(el('div', null, act.error));
    if (act.lines.length) problem.appendChild(releaseList(act.lines));
    block.appendChild(problem);
  }

  const holds = approvals.can_stop && !approvals.stopped ? r.holds.filter((h) => !h.cleared) : [];
  const tag = approvals.offers.find((o) => o.kind === 'tag');
  const isHold = (lock) => holds.length > 0 && lock.startsWith('On hold');
  const locks = tag ? tag.locks : [];
  if (locks.length) {
    const why = el('div', 'release-locks');
    why.id = 'release-locks';
    why.appendChild(el('div', 'release-locks-title', 'The tag is locked'));
    const list = releaseList(locks.filter((lock) => !isHold(lock)), 'release-items');
    for (const hold of holds) {
      const li = el('li', 'release-hold');
      li.appendChild(el('span', null, 'On hold' + (hold.change ? ' (' + hold.change + ')' : '') + ': ' + hold.reason));
      button(li, 'End hold', 'secondary release-end-hold', () => releaseCall(r.id, 'release-clear', { id: hold.id }))
        .setAttribute('aria-label', 'End hold: ' + hold.reason);
      list.appendChild(li);
    }
    why.appendChild(list);
    block.appendChild(why);
  }

  const actions = el('div', 'agent-request-actions release-actions');
  for (const offer of approvals.offers) {
    const locked = offer.locks.length > 0;
    const b = button(actions, releaseOfferLabel(offer) + '…', (locked ? 'secondary' : 'primary') + ' release-offer', () => approveRelease(r, offer));
    b.dataset.offer = offer.id;
    if (locked) {
      b.disabled = true;
      b.setAttribute('aria-describedby', 'release-locks');
    }
  }
  if (approvals.stopped) {
    block.appendChild(el('div', 'release-note', 'Stopped by ' + approvals.stopped.by + ', ' + releaseWhen(approvals.stopped.at)
      + '. Nothing is approved or tagged.'));
    if (approvals.can_stop) button(actions, 'Take back the stop', 'secondary release-unstop', () => stopRelease(r, false));
  } else if (approvals.can_stop) {
    button(actions, 'Hold…', 'secondary release-hold-btn', () => holdRelease(r));
    button(actions, 'Stop…', 'secondary release-stop-btn', () => stopRelease(r, true));
  }
  if (actions.childNodes.length) block.appendChild(actions);
  if (!block.childNodes.length) return null;
  const stamp = Object.assign({}, approvals, { push: push && [push.state, push.approval] });
  return domMorphMark(block, 'replace', JSON.stringify([r.id, stamp, r.holds, r.changes, act]));
}

// Rows of the details: what was approved, what was found, and what ran without
// an approval.
function releaseApprovalFacts(facts, r) {
  const approvals = r.card.approvals;
  if (!approvals) return;
  const alone = r.tests.filter((t) => t.unapproved).map((t) => 'Ran without your approval: ' + t.title)
    .concat(r.findings.filter((f) => f.unapproved).map((f) => 'Filed without your approval: ' + f.title));
  if (alone.length) releaseFact(facts, 'Not approved', alone);
  if (r.findings.length) {
    releaseFact(facts, 'Found', r.findings.map((f) => (f.filed_at ? '✓ Filed: ' : '○ Not filed: ') + f.title + (f.note ? ' (' + f.note + ')' : '')));
  }
  releaseFact(facts, 'Approved', approvals.given.length ? approvals.given.map((g) => (RELEASE_APPROVED[g.kind] || g.kind)
    + (g.kind === 'recipe' || g.kind === 'tag' ? '' : ' (' + g.items.length + ')') + ': ' + g.by + ', ' + releaseWhen(g.at) + '. ' + g.state) : 'Nothing yet');
}

// While a tag counts down or is pushed: the seconds, and then crowd's word.
function releaseTick() {
  releaseTimer = null;
  const row = selectedId ? releaseShown(selectedId) : null;
  const read = row && releaseReads.get(row.id);
  const push = read && read.data && read.data.card.approvals && read.data.card.approvals.push;
  if (!push || push.state === 'pushed') return;
  const left = releaseSecondsLeft(read);
  const text = document.querySelector('#detail-release .release-countdown-text');
  if (left !== null && text) text.textContent = releaseCountdownText(read.data.version, left);
  // It is over by crowd's clock, or crowd is pushing: ask how it went.
  if (!left && !read.loading && Date.now() - read.at > 1500) loadRelease(row.id);
  releaseTimer = setTimeout(releaseTick, 1000);
}

function releaseFollowPush() {
  if (!releaseTimer) releaseTick();
}
