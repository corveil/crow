'use strict';
// Crow web UI — the CI queue controller's queues (crow#1787), on the Merge
// train page (merge-train.js) while `ciQueue.enabled` is on. Was in Settings →
// Experimental until crow#1978.
//
// Each repo's queue as `get-ci-queue` reports it: the holder, the order and
// why a PR isn't ready, with Hold / Release / Move first / Let it run on each
// row and Stop or Start per repo. Every button is a `ci-queue-control` call,
// the RPC behind `crow ci-queue <action>`. Open decisions show with their
// buttons, which their notifications don't carry.

// Append the queues in `status`. `reload` runs after a button's call worked,
// `failed(error)` after one that didn't.
function appendCIQueueView(root, status, reload, failed) {
  function control(repo, action, pr) {
    const params = { repo, action };
    if (pr != null) params.pr = pr;
    return rpc('ci-queue-control', params).then(reload, failed);
  }

  function setMerge(session, setting) {
    return rpc('set-autonomy', { session_id: session, autonomy: setting }).then(reload, failed);
  }

  function btn(label, onclick, title) {
    const b = el('button', 'notif-action', label);
    b.type = 'button';
    if (title) b.title = title;
    b.onclick = (ev) => { ev.stopPropagation(); b.disabled = true; Promise.resolve(onclick()).finally(() => { b.disabled = false; }); };
    return b;
  }

  function runText(pr) {
    const r = pr.run;
    if (!r) return pr.full_label ? 'ci:full' : '';
    return { pending: 'labeled, suite not reported yet', running: 'suite running', success: 'suite passed',
      failure: 'suite failed' + (r.failed_checks && r.failed_checks.length ? ' (' + r.failed_checks.join(', ') + ')' : ''),
      skipped: "suite didn't run" }[r.state] || r.state;
  }

  function row(repo, pr, kind, isNext) {
    const r = el('div', 'ciq-row ciq-' + kind);
    const text = el('div', 'ciq-text');
    const link = el('a', 'ciq-pr', '#' + pr.number);
    link.href = pr.url; link.target = '_blank'; link.rel = 'noopener';
    text.appendChild(link);
    let status;
    if (kind === 'holder') status = runText(pr) + (pr.reason ? ' — ' + pr.reason : '');
    else if (kind === 'manual') status = (pr.merge_setting === 'hold' ? 'on Hold' : 'Ask me') + (pr.full_label ? ' · ' + runText(pr) : '');
    else if (kind === 'letrun') status = 'let run outside the queue' + (pr.full_label ? ' · ' + runText(pr) : '');
    else status = pr.ready ? (isNext ? 'next' : 'ready') : 'not ready: ' + (pr.reasons || []).join(', ');
    text.appendChild(document.createTextNode(' ' + (pr.title || '') + ' · ' + status));
    r.appendChild(text);
    const acts = el('div', 'notif-actions');
    if (kind === 'queue') {
      if (pr.held) acts.appendChild(btn('Release', () => control(repo, 'release', pr.number)));
      else acts.appendChild(btn('Hold', () => control(repo, 'hold', pr.number)));
      if (pr.ready && !isNext) acts.appendChild(btn('Move first', () => control(repo, 'order', pr.number)));
      if (!pr.held) acts.appendChild(btn('Let it run', () => control(repo, 'let-run', pr.number),
        'Keep it outside the queue: never stripped, never labeled. For a PR you labeled by hand.'));
    } else if (kind === 'holder') {
      acts.appendChild(btn('Skip (hold it)', () => control(repo, 'hold', pr.number)));
    } else if (kind === 'letrun') {
      acts.appendChild(btn('Release', () => control(repo, 'release', pr.number)));
    } else if (kind === 'manual' && pr.merge_setting !== 'hold' && pr.session && pr.session.id) {
      // A PR on Hold is never offered: its session is where to change it.
      acts.appendChild(btn('Ship', () => setMerge(pr.session.id, 'ship'), 'Queue it, and merge it once it is green'));
      acts.appendChild(btn('Hold', () => setMerge(pr.session.id, 'hold'), 'Leave it alone'));
    }
    if (acts.childNodes.length) r.appendChild(acts);
    return r;
  }

  function renderRepo(q) {
    const box = el('div', 'ciq-repo');
    const head = el('div', 'ciq-repo-head');
    head.appendChild(el('span', 'ciq-repo-name', q.repo + (q.stopped ? ' (stopped)' : '')));
    head.appendChild(q.stopped
      ? btn('Start', () => control(q.repo, 'start'))
      : btn('Stop for this repo', () => control(q.repo, 'stop')));
    box.appendChild(head);
    if (q.error) box.appendChild(el('div', 'ciq-note', q.error));
    for (const d of q.decisions || []) {
      const card = el('div', 'ciq-decision');
      card.appendChild(el('div', 'ciq-decision-title', d.title));
      card.appendChild(el('div', 'ciq-note', d.body));
      const acts = el('div', 'notif-actions');
      for (const a of (typeof notifActions === 'function' ? notifActions(d.actions) : [])) {
        acts.appendChild(notifActionButton(a, () => reload()));
      }
      card.appendChild(acts);
      box.appendChild(card);
    }
    if (q.holder) box.appendChild(row(q.repo, q.holder, 'holder'));
    else if (q.advancing) {
      box.appendChild(el('div', 'ciq-note', 'Advancing #' + q.advancing.pr + ': '
        + (q.advancing.phase === 'updating' ? 'updating it from its base' : "waiting for its head's own run to start")));
    } else box.appendChild(el('div', 'ciq-note', 'Nothing holds ci:full.'));
    for (const pr of q.queue || []) box.appendChild(row(q.repo, pr, 'queue', pr.number === q.next));
    for (const pr of q.let_run || []) box.appendChild(row(q.repo, pr, 'letrun'));
    for (const pr of q.manual_merge || []) box.appendChild(row(q.repo, pr, 'manual'));
    const foreign = (q.foreign_labeled || []).map((p) => '#' + p.number + (p.author ? ' (' + p.author + ')' : ''));
    if (foreign.length) box.appendChild(el('div', 'ciq-note', 'Also carry ci:full, outside the queue, not touched: ' + foreign.join(', ')));
    const ev = (q.events || [])[0];
    if (ev) box.appendChild(el('div', 'ciq-note', 'Last: ' + ev.text));
    return box;
  }

  const repos = Array.isArray(status.repos) ? status.repos : [];
  if (!repos.length) {
    root.appendChild(el('div', 'ciq-note', 'No session PR set to Ship is in a repo that follows the CI Gate convention.'));
  } else if (!status.auto_merge_watcher_enabled) {
    root.appendChild(el('div', 'ciq-note', "The auto-merge watcher is off (Automation), so holders won't merge."));
  }
  for (const q of repos) root.appendChild(renderRepo(q));
}
