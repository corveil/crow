'use strict';
// Crow web UI — the Scorecard's Pipeline and Evals cards (crow#1982): what
// each merge costs per repo and day, and the last run of each eval suite on
// this machine. Both come from `get-merge-numbers`, counted by crowd; this
// only draws them. A null is a number crowd can't give, drawn "–", never 0.
// docs/merge-numbers.md says how each is counted.

// The last `get-merge-numbers` answer; null until one lands, and with a crowd
// that has no such verb.
let mergeNumbers = null;
// The tables the operator opened, by key: the board is redrawn from scratch.
const mergeTablesOpen = new Set();

const NO_NUMBER = '–';
// key in each row, name, column heading, how the number reads.
const MERGE_METRICS = [
  ['suites_per_merged_pr', 'Full suites per merged PR', 'Suites', fmtRate],
  ['unasked_suites', 'Unasked suites on held PRs', 'Unasked', fmtRate],
  ['branch_updates_per_merge', 'Branch updates per merge', 'Updates', fmtRate],
  ['ship_to_merge_minutes', 'Ship to merge, median', 'Wait', fmtMinutes],
  // How long PRs waited for someone to choose Ship. Theirs to decide, so it
  // has no target and never alerts.
  ['person_wait_minutes', 'Waited for a person, median', 'Person', fmtMinutes],
];

function fmtRate(value) { return String(Math.round(Number(value) * 10) / 10); }
function fmtMinutes(value) { return Number(value) < 1 ? '<1m' : fmtTime(Math.round(Number(value)) * 60); }
function mergeNumber(value, fmt) { return value == null ? NO_NUMBER : fmt(value); }
function mergeTarget(value, fmt) { return value == null ? 'no target' : Number(value) === 0 ? '0' : '≤ ' + fmt(value); }

// A UTC day, whatever the browser's zone.
function mergeDay(day) {
  const at = new Date(day + 'T00:00:00Z');
  return isNaN(at.getTime()) ? String(day) : at.toLocaleDateString(undefined, { month: 'short', day: 'numeric', timeZone: 'UTC' });
}
function mergeDays(from, to) { return from === to ? mergeDay(from) : mergeDay(from) + ' – ' + mergeDay(to); }

async function refreshMergeNumbers() {
  let data;
  try { data = await rpc('get-merge-numbers'); } catch (_) { return; }
  if (JSON.stringify(data) === JSON.stringify(mergeNumbers)) return;
  mergeNumbers = data;
  if (selectedBoard === 'scorecard') renderBoard();
}

// Both cards, or nothing before the first answer.
function appendMergeCards(root) {
  if (!mergeNumbers) return;
  if (mergeNumbers.pipeline) root.appendChild(pipelineCardEl(mergeNumbers.pipeline));
  if (Array.isArray(mergeNumbers.evals)) root.appendChild(evalsCardEl(mergeNumbers.evals));
}

// A `<details>` that stays open across redraws.
function mergeDetailsEl(key, summary) {
  const node = el('details', 'merge-details');
  node.open = mergeTablesOpen.has(key);
  node.addEventListener('toggle', () => {
    if (node.open) mergeTablesOpen.add(key); else mergeTablesOpen.delete(key);
  });
  node.appendChild(el('summary', null, summary));
  return node;
}

// ===== Pipeline =====

function pipelineCardEl(pipeline) {
  const targets = pipeline.targets || {};
  const repos = pipeline.repos || [];
  const body = [scoreLabel('Pipeline — what each merge costs')];
  if (!repos.length) {
    body.push(el('div', 'score-muted', 'No session has had a GitHub PR in the last 30 days, so there is nothing to count.'));
  }
  for (const repo of repos) body.push(pipelineRepoEl(repo, targets));
  if ((pipeline.not_read || []).length) {
    body.push(el('div', 'score-muted merge-not-read',
      'Not counted, because only the repos with the most PRs are: ' + pipeline.not_read.join(', ') + '.'));
  }
  if (repos.length) {
    body.push(el('div', 'score-muted merge-how',
      'Counted from GitHub about every 15 minutes, by UTC day. The numbers are the repo\'s, whoever opened the PRs. '
      + '“Ship to merge” runs only while a PR is approved and on Ship. Waiting for Ship or for another review is a person\'s time, which never raises an alert. '
      + '“' + NO_NUMBER + '” means too little to go on, such as a day with no merges, or with no held PR.'));
  }
  const card = scoreCard(body);
  card.classList.add('score-pipeline');
  return card;
}

function pipelineRepoEl(repo, targets) {
  const box = el('section', 'merge-repo');
  box.dataset.repo = repo.repo;
  box.appendChild(el('h3', 'merge-repo-name', repo.repo));
  if (repo.error) {
    box.appendChild(el('div', 'merge-alert merge-error', 'GitHub couldn\'t be read last time: ' + repo.error));
  }
  if (!repo.read_at && !(repo.days || []).length) {
    if (!repo.error) box.appendChild(el('div', 'score-muted', 'Not counted yet. Crow reads GitHub a few minutes after it starts.'));
    return box;
  }
  const recent = repo.recent || {};
  const normal = repo.normal || {};
  box.appendChild(el('div', 'score-sub merge-recent', repo.recent
    ? mergeDays(recent.from, recent.to) + ', ' + recent.merged + ' PRs merged'
    : 'Fewer than 5 PRs merged in the last week, too few for a rate.'));
  const chips = el('div', 'merge-numbers');
  for (const [key, name, , fmt] of MERGE_METRICS) {
    const value = recent[key];
    const chip = el('div', 'score-chip merge-number');
    chip.dataset.metric = key;
    if (value != null && targets[key] != null && value > targets[key]) chip.classList.add('over');
    chip.appendChild(el('span', 'score-chip-label', name));
    chip.appendChild(el('span', 'score-chip-value', mergeNumber(value, fmt)));
    chip.appendChild(el('span', 'merge-number-target', (key === 'person_wait_minutes' ? neededPersonText(recent)
      : 'Target ' + mergeTarget(targets[key], fmt))
      + (normal[key] == null ? '' : ' · normal ' + fmt(normal[key]))));
    chips.appendChild(chip);
  }
  box.appendChild(chips);
  for (const alert of repo.alerts || []) box.appendChild(el('div', 'merge-alert', alert.text));
  box.appendChild(pipelineDaysEl(repo, targets));
  return box;
}

// How many of the merged PRs somebody had to release after their approval;
// null on days counted before crowd told the two waits apart.
function neededPersonText(row) {
  if (row.needed_person == null) return 'No target';
  return row.needed_person + ' of ' + row.merged + ' PRs';
}

function pipelineDaysEl(repo, targets) {
  const days = repo.days || [];
  const node = mergeDetailsEl('repo:' + repo.repo, 'By day, last ' + days.length + ' days');
  const table = el('table', 'merge-table');
  const head = el('tr');
  head.appendChild(el('th', null, 'Day'));
  for (const [key, name, heading, fmt] of MERGE_METRICS) {
    const th = el('th', null, heading);
    th.title = name;
    th.appendChild(el('span', 'merge-th-target', mergeTarget(targets[key], fmt)));
    head.appendChild(th);
  }
  head.appendChild(el('th', null, 'Merged'));
  const thead = el('thead');
  thead.appendChild(head);
  table.appendChild(thead);
  const rows = el('tbody');
  for (const day of days) {
    const row = el('tr');
    row.dataset.day = day.day;
    row.appendChild(el('td', null, mergeDay(day.day) + (day.complete ? '' : '*')));
    for (const [key, , , fmt] of MERGE_METRICS) {
      const cell = el('td', null, mergeNumber(day[key], fmt));
      if (day[key] != null && targets[key] != null && day[key] > targets[key]) cell.classList.add('over');
      // What the rate is made of, to hold against `gh run list`.
      if (key === 'suites_per_merged_pr') cell.title = day.suites + ' full suites';
      if (key === 'branch_updates_per_merge') cell.title = day.branch_updates + ' branch updates';
      if (key === 'person_wait_minutes' && day.merged && day.needed_person != null) cell.title = neededPersonText(day);
      row.appendChild(cell);
    }
    row.appendChild(el('td', null, String(day.merged)));
    rows.appendChild(row);
  }
  table.appendChild(rows);
  node.appendChild(table);
  if (days.some((d) => !d.complete)) node.appendChild(el('div', 'score-muted', '* Not over yet.'));
  node.appendChild(el('div', 'score-muted merge-counting', pipelineCountingText(repo)));
  const unmatched = days.reduce((n, d) => n + (d.unmatched_runs || 0), 0);
  if (unmatched) {
    node.appendChild(el('div', 'score-muted merge-unmatched', unmatched + (unmatched === 1 ? ' run is' : ' runs are')
      + ' left out: no PR was found for ' + (unmatched === 1 ? 'it' : 'them') + '.'));
  }
  return node;
}

// Why a day's count can differ from `gh run list` for the same day.
function pipelineCountingText(repo) {
  if (repo.label_gated) {
    const files = (repo.suite_workflows || []).map((w) => String(w).split('/').pop()).join(', ');
    return 'A full suite is a run of ' + files + ' that started while ci:full was on the PR. `gh run list` also lists the runs '
      + 'without the label, which stop after the gate, and other workflows. A suite cancelled before it got a runner counts.';
  }
  return 'A full suite is every workflow one push or label started, so `gh run list` shows more runs where a push '
    + 'starts several workflows. Cancelled suites count.';
}

// ===== Evals =====

function evalsCardEl(evals) {
  const body = [scoreLabel('Evals — last run on this machine')];
  for (const report of evals) body.push(evalSuiteEl(report));
  body.push(el('div', 'score-muted merge-how',
    'This page only reads results. The field and skill evals use your Claude subscription, so Crow never starts them.'));
  const card = scoreCard(body);
  card.classList.add('score-evals');
  return card;
}

function evalSuiteEl(report) {
  const box = el('section', 'merge-repo eval-suite');
  box.dataset.suite = report.suite;
  box.appendChild(el('h3', 'merge-repo-name', report.title));
  const last = report.last;
  if (report.unreadable_runs) {
    const n = report.unreadable_runs;
    box.appendChild(el('div', 'merge-alert', (n === 1 ? 'A newer run has' : n + ' newer runs have')
      + ' no results that can be read: still going, stopped early, or damaged. See ' + report.folder + '.'));
  }
  if (!last) {
    box.appendChild(el('div', 'score-muted eval-never', report.unreadable_runs
      ? 'No results yet. To run it, from a checkout of the crow repo:'
      : 'Never run on this machine. To run it, from a checkout of the crow repo:'));
    box.appendChild(el('code', 'eval-command', report.command));
    return box;
  }
  const at = new Date(last.at);
  const facts = [isNaN(at.getTime()) ? last.at : at.toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' })];
  if (last.model) facts.push(last.model);
  facts.push(last.commit
    ? 'commit ' + String(last.commit).slice(0, 8) + (last.uncommitted ? ' plus uncommitted edits' : '')
    : 'commit not recorded');
  box.appendChild(el('div', 'score-sub eval-facts', facts.join(' · ')));
  const line = el('div', 'eval-result');
  line.appendChild(el('span', 'eval-passed' + (last.passed < last.total ? ' over' : ''), last.passed + ' of ' + last.total + ' passed'));
  line.appendChild(el('span', 'eval-change', evalChangeText(last.cases || [])));
  box.appendChild(line);
  if (last.partial) box.appendChild(el('div', 'merge-alert', 'This run isn\'t finished: it is still going, or it was stopped. Some results are missing.'));
  if (last.unreadable) {
    box.appendChild(el('div', 'merge-alert', last.unreadable + (last.unreadable === 1 ? ' result' : ' results') + ' of this run can\'t be read.'));
  }
  const cases = last.cases || [];
  const node = mergeDetailsEl('eval:' + report.suite, 'By case, ' + cases.length + (cases.length === 1 ? ' case' : ' cases'));
  const list = el('div', 'eval-cases');
  for (const item of cases) list.appendChild(evalCaseEl(item));
  node.appendChild(list);
  if (cases.some((c) => c.delta != null)) {
    node.appendChild(el('div', 'score-muted', '“with skill” is the score with the skill less the score without it.'));
  }
  box.appendChild(node);
  return box;
}

// "2 better, 1 worse than before", over the cases an earlier run had too.
function evalChangeText(cases) {
  const known = cases.filter((c) => c.change);
  if (!known.length) return 'No earlier run to compare with';
  const count = (change) => known.filter((c) => c.change === change).length;
  const parts = [];
  if (count('better')) parts.push(count('better') + ' better');
  if (count('worse')) parts.push(count('worse') + ' worse');
  return (parts.length ? parts.join(', ') + ' than' : 'Same as') + ' the run before';
}

function evalCaseEl(item) {
  const row = el('div', 'eval-case');
  row.dataset.case = item.name;
  row.appendChild(el('span', 'eval-case-name', item.name));
  const notes = [];
  if (item.expected_failure) notes.push('expected to fail');
  if (item.errors) notes.push(item.errors + (item.errors === 1 ? ' error' : ' errors'));
  if (item.delta != null) notes.push((item.delta >= 0 ? '+' : '−') + Math.abs(item.delta).toFixed(2) + ' with skill');
  if (item.before) {
    const was = item.before.passed + '/' + item.before.total;
    notes.push(item.change === 'same' ? 'same as before' : item.change + ', was ' + was);
  }
  const tail = el('span', 'eval-case-tail');
  if (notes.length) tail.appendChild(el('span', 'eval-case-note' + (item.change === 'worse' ? ' over' : ''), notes.join(' · ')));
  tail.appendChild(el('span', 'eval-case-count', item.total ? item.passed + '/' + item.total : NO_NUMBER));
  row.appendChild(tail);
  return row;
}
