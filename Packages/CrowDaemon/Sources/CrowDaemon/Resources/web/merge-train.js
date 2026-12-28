'use strict';
// Crow web UI — the Merge train page (crow#1978, crow#1983, ADR 0047), #/merge-train.
//
// Per repo: every Ship PR in the order the train takes them, with its state
// and why it waits, from `get-merge-train`; and the train's plan beside what
// happened, from `get-merge-train-comparison`. Each repo has one button, which has
// the train act there or only plan (`merge-train-set`). While the CI queue
// controller is on, its queues and their buttons are here too (ci-queue-view.js).

const MERGE_TRAIN_FLAG_KEY = 'merge.trainShadow';
const MERGE_TRAIN_ROUTE = '#/merge-train';
let mergeTrainOn = false;

// `list-sessions` carries the flags, so `crow flag on|off` shows in one poll.
function mergeTrainOnFlags(flags) {
  mergeTrainOn = !!(flags && flags[MERGE_TRAIN_FLAG_KEY] === true);
}

// Whether the sidebar has its pill: something on the page to see.
function mergeTrainOffered() {
  return mergeTrainOn || uiConfig.mergeTrainActs || uiConfig.ciQueueEnabled || selectedBoard === 'merge-train';
}

// state → [words, color].
const TRAIN_STATE = {
  queued: ['Queued', 'var(--text-muted)'],
  ready: ['Ready', 'var(--accent)'],
  updating: ['Updating', 'var(--orange)'],
  testing: ['Testing', 'var(--orange)'],
  merging: ['Merging', 'var(--green)'],
  merged: ['Merged', 'var(--purple)'],
  needs_you: ['Needs you', 'var(--red)'],
};
const TRAIN_STOP = { conflict: 'conflict', red_checks: 'red checks', stale_approval: 'stale approval' };

// A car's state in words. One from a newer crowd shows as it is.
function trainStateText(state, stop) {
  const words = (TRAIN_STATE[state] || [String(state || '')])[0];
  return TRAIN_STOP[stop] ? words + ': ' + TRAIN_STOP[stop] : words;
}
function trainStateColor(state) { return (TRAIN_STATE[state] || [])[1] || 'var(--text-muted)'; }

const TRAIN_STEP = {
  update: 'Next: update its branch', add_ci_full: 'Next: add ci:full', relabel_ci_full: 'Next: add ci:full again',
  remove_ci_full: 'Next: take ci:full off', merge: 'Next: merge it',
};
const TRAIN_OUTCOME = {
  merged_as_planned: 'Merged as planned', merged_before_the_plan: 'Merged before the plan',
  merged_out_of_turn: 'Merged out of turn', open: 'Open', closed: 'Closed', left: 'Left the train',
};

async function refreshMergeTrain() {
  const read = (method, params) => rpc(method, params || {}).then((r) => r, (e) => ({ failed: (e && e.message) || String(e) }));
  const [train, compared, queue] = await Promise.all([
    read('get-merge-train'), read('get-merge-train-comparison'), read('get-ci-queue'),
  ]);
  const data = { train, compared, queue };
  const changed = JSON.stringify(boardData['merge-train']) !== JSON.stringify(data);
  boardData['merge-train'] = data;
  if (changed && selectedBoard === 'merge-train') renderBoard();
}

function trainPRLink(number, url) {
  const text = '#' + number;
  if (!/^https:\/\//i.test(String(url || ''))) return el('span', 'train-pr', text);
  const a = el('a', 'train-pr', text);
  a.href = url;
  a.target = '_blank';
  a.rel = 'noopener noreferrer';
  return a;
}

function trainCarRow(car) {
  const row = el('li', 'train-car');
  row.dataset.pr = car.number;
  row.appendChild(el('span', 'train-place', String(car.place)));
  const title = el('span', 'train-title');
  title.appendChild(trainPRLink(car.number, car.url));
  title.appendChild(document.createTextNode(car.title || ''));
  row.appendChild(title);
  const state = el('span', 'train-state', trainStateText(car.state, car.stop));
  state.style.color = trainStateColor(car.state);
  row.appendChild(state);
  const why = (car.reasons || []).filter(Boolean);
  const words = why.length ? [why.join('; ')] : [];
  if (TRAIN_STEP[car.next_step]) words.push(TRAIN_STEP[car.next_step]);
  const line = words.join('. ');
  if (line) row.appendChild(el('div', 'train-why', line[0].toUpperCase() + line.slice(1) + '.'));
  return row;
}

// Turn the train on for a repo, or back to only planning. It merges PRs, so it
// asks first.
async function setTrainActing(repo, acting) {
  if (acting) {
    const ok = await confirmModal('Crow then updates, labels (ci:full) and merges the Ship PRs of ' + repo
      + ' as one train, one at a time where the base takes only up-to-date branches. The auto-merge watcher and the '
      + 'CI queue leave this repo to it.', { title: 'Let the train act in ' + repo + '?', okLabel: 'Let it act' });
    if (!ok) return;
  }
  try {
    await rpc('merge-train-set', { repo, acting });
    uiConfig.mergeTrainActs = uiConfig.mergeTrainActs || acting;
  } catch (e) {
    alertModal("The merge train wasn't changed: " + ((e && e.message) || e));
  }
  refreshBoard('merge-train');
}

function trainRepoCard(repo, compared) {
  const card = el('section', 'train-repo');
  card.dataset.repo = repo.repo;
  const head = el('div', 'train-repo-head');
  head.appendChild(el('h3', 'train-repo-name', repo.repo));
  const acting = repo.acting === true;
  head.appendChild(el('span', 'train-mode', acting ? 'Acting' : 'Only planning'));
  const set = el('button', 'action-btn', acting ? 'Only plan' : 'Let it act');
  set.title = acting
    ? 'Stop the train here. The auto-merge watcher and the CI queue take over again.'
    : 'Have the train update, test and merge the Ship PRs of this repo.';
  set.onclick = () => setTrainActing(repo.repo, !acting);
  head.appendChild(set);
  card.appendChild(head);
  const cars = repo.cars || [];
  if (cars.length) {
    const list = el('ol', 'train-cars');
    for (const car of cars) list.appendChild(trainCarRow(car));
    card.appendChild(list);
  } else {
    card.appendChild(el('div', 'ciq-note', 'No open PR is set to Ship.'));
  }
  for (const pr of repo.unreadable || []) {
    card.appendChild(el('div', 'ciq-note', '#' + pr.number + " couldn't be read: " + pr.error));
  }
  const merged = repo.merged || [];
  if (merged.length) {
    const line = el('div', 'ciq-note', 'Merged in the last 24 hours: ');
    merged.forEach((pr, i) => {
      if (i) line.appendChild(document.createTextNode(', '));
      line.appendChild(trainPRLink(pr.number, pr.url));
    });
    card.appendChild(line);
  }
  if (compared) appendTrainComparison(card, compared);
  return card;
}

// The plan beside what happened, and the PRs that merged.
function appendTrainComparison(card, c) {
  card.appendChild(el('h4', 'train-heading', 'Planned and happened, last 7 days'));
  const num = (v) => (v == null ? '–' : String(v));
  const planned = c.planned || {};
  const happened = c.happened || {};
  const row = (tag, cells, over) => {
    const tr = el('tr');
    cells.forEach((text, i) => {
      const cell = el(tag, over && over[i] ? 'over' : null, text);
      if (tag === 'th') cell.scope = 'col';
      tr.appendChild(cell);
    });
    return tr;
  };
  const tableOf = (name, rows) => {
    const table = el('table', 'train-table');
    const head = el('thead');
    head.appendChild(row('th', [name, 'Planned', 'Happened']));
    const body = el('tbody');
    for (const r of rows) body.appendChild(r);
    table.append(head, body);
    return table;
  };
  const target = Number(c.target_suites_per_pr);
  card.appendChild(tableOf('', [row('td',
    ['Full suites per merged PR (≤ ' + target + ')', num(planned.suites_per_pr), num(happened.suites_per_pr)],
    [false, planned.suites_per_pr > target, happened.suites_per_pr > target])]));
  const refused = Number(planned.merges_refused) || 0;
  card.appendChild(el('div', 'ciq-note', planned.merges + ' planned merge' + (planned.merges === 1 ? '' : 's') + '. '
    + (refused ? 'The merge gate stopped ' + refused + ' more right before.' : 'The merge gate stopped none.')));
  const merged = (c.prs || []).filter((p) => p.merged_at);
  if (merged.length) {
    const each = mergeDetailsEl('train:' + c.repo, 'Suites of each merged PR (' + merged.length + ')');
    each.appendChild(tableOf('PR', merged.map((pr) => row('td',
      ['#' + pr.number + ' ' + (TRAIN_OUTCOME[pr.outcome] || pr.outcome), String(pr.planned_suites), String(pr.suites)]))));
    card.appendChild(each);
  }
}

function renderMergeTrainBoard(root) {
  const head = el('div', 'board-head');
  head.appendChild(el('div', 'board-title', 'Merge train'));
  const refresh = el('button', 'action-btn', 'Refresh');
  refresh.onclick = () => refreshBoard('merge-train');
  head.appendChild(refresh);
  root.appendChild(head);

  const data = boardData['merge-train'];
  if (!data) {
    root.appendChild(el('div', 'board-empty', 'Loading…'));
    return;
  }
  const { train, compared, queue } = data;
  if (queue && queue.enabled) {
    root.appendChild(el('h3', 'train-heading', 'CI queue'));
    const failed = el('div', 'ciq-note ciq-failed');
    root.appendChild(failed);
    appendCIQueueView(root, queue, () => refreshBoard('merge-train'),
      (e) => { failed.textContent = 'Failed: ' + ((e && e.message) || e); });
    root.appendChild(el('h3', 'train-heading', 'Merge train'));
  }
  if (queue && queue.failed) {
    root.appendChild(el('div', 'train-note', 'The CI queue is unavailable: ' + queue.failed));
  }
  if (train.failed) {
    root.appendChild(el('div', 'train-note', 'The merge train is unavailable: ' + train.failed));
    return;
  }
  const note = el('div', 'train-note');
  root.appendChild(note);
  if (!train.enabled) {
    note.append('The merge train is off. To have it update, test and merge the Ship PRs of a repo, run ',
      el('code', null, 'crow merge-train set --repo owner/name --acting true'),
      '. To see first what it would do, turn on its trial in Settings → Experimental → Trials, or with ',
      el('code', null, 'crow flag on ' + MERGE_TRAIN_FLAG_KEY), ': it then plans, and changes nothing on GitHub.');
    return;
  }
  const repos = train.repos || [];
  note.textContent = 'One train per repo takes its Ship PRs, approved ones first. '
    + (train.shadow ? 'It only plans: it logs each step and changes nothing on GitHub.'
      : 'Where it acts, nothing else in Crow updates a branch for being behind, adds or removes ci:full, or merges.');
  if (!repos.length) {
    root.appendChild(el('div', 'board-empty', 'No open PR is set to Ship. The first look at a new one takes up to a minute.'));
    return;
  }
  if (compared && compared.failed) {
    root.appendChild(el('div', 'train-note', 'What was planned and what happened is unavailable: ' + compared.failed));
  }
  const byRepo = new Map(((compared && compared.repos) || []).map((c) => [c.repo, c]));
  for (const repo of repos) root.appendChild(trainRepoCard(repo, byRepo.get(repo.repo)));
}
