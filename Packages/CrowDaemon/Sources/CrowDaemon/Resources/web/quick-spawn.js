'use strict';
// Crow web UI — New: one box that starts anything (crow#1834, crow#1988).
//
// The sidebar's "+" opens it in the middle of the main pane, under a question
// that names the repo ("What should we build in widgets?"): the name is the
// Repo select. Type what you want, or paste an
// issue or pull request link, and one line says what Start will do with it.
// new-box.js decides that; this file draws the box, sends it, and keeps the
// sidebar's Starting rows. Nothing here goes through a Manager's conversation.
//
//   - Text with a repo is a session with no ticket: `spawn-child` with no
//     parent and the text as its task. crowd names it `{repo}-{slug}`.
//   - Text (or none) with "No repo" is a Manager: `create-manager`.
//   - An issue link is `work-on-issue`, waited for, so a failed setup says so
//     here. So is an epic's cascade (`/crow-cascade-epic <link>`). A pull
//     request link is `start-review`, or `spawn-child` with `pr_url` when it
//     is yours.
//
//   - Enter (or Start) starts it and opens it once it is up.
//   - Cmd/Ctrl+Enter (or Cmd/Ctrl-click, or "Start & next") starts it in the
//     background and leaves a fresh box with the same workspace and repo.
//     In a session's own composer that key still queues (agent-composer.js):
//     this binding is the box's alone.
//
// Either way a row shows in the sidebar at once, under Starting, until the
// session's own row arrives. A refused start keeps its text and shows crowd's
// message: in the box when the box can take it back, else on a Couldn't
// start row that puts it back in the box when clicked. A start whose answer
// was lost (the call timed out, or the socket closed while crowd had it) is
// not a refusal: crowd finishes a start it began either way. Its row stays
// under Starting until its session arrives or a late answer settles it, and
// its text leaves the box, so Enter can't start it twice.
//
// ⌥-click, right-click and a long press on "+" open the box with "No repo"
// picked: the way to a new Manager without touching the Repo select.
//
// crowd starts a session with no ticket on the SDK runtime only, so while that
// is off for work sessions the box says so up front, with the way to its setting.
//
// With the `machines.picker` trial on (crow#1941), the box gets a Host select
// (machine-picker.js) for a session with no ticket and for a Manager:
// Automatic, This machine and each other machine, ⌘⇧H to cycle it. Start sends
// it as `host`. Another machine gets the start through Corveil dispatch: there
// is no session to wait for here, so its row goes once crowd answers, and a
// toast names the machine and the run. A lost answer keeps its row, which no
// local session settles, until you dismiss it.

// Routed as a board, #/new-session, so it reuses the board pane.
const QUICK_SPAWN_BOARD = 'new-session';
// The workspace last started in, and the repo last started in per workspace.
const QUICK_SPAWN_LAST_KEY = 'crow.quickSpawn.last';

// The one draft. It lives here, not in the DOM, so text typed and left is
// still there when "+" opens the draft again.
const quickSpawnDraft = {
  workspaces: null,       // [{ id, name }] from workspace-list; null until loaded
  defaultWorkspace: null, // defaults.manager_workspace
  workspace: null,        // the chosen workspace's name
  repos: {},              // workspace name, lowercased → { repos, path } or { error }
  repo: null,             // the chosen repo's name
  manager: false,         // "No repo": Start makes a Manager
  // The link in the box, as crowd sees it: { url, state, answer, error }.
  preview: null,
  prAction: null,         // { pull, action: 'review' | 'work' }, when you picked one
  options: null,          // the start-options answer
  optionsError: '',
  choices: null,          // the remembered agent, model, effort and mode
  elsewhere: false,       // the Host select names another machine
  // The host picked by hand in the Host select (crow#1941), { value, label,
  // machine }, or null for Automatic. Kept here, as the text is: the card,
  // and the field in it, is built again whenever the pane is.
  host: null,
  text: '',
  files: newBoxNewFiles(), // what is attached (new-box-files.js)
  dictation: null,        // what the microphone is doing (dictation.js)
  place: {                // where it is drawn (dictation.js)
    shown: () => quickSpawnOnDraft(),
    box: () => document.querySelector('#board .qs-prompt'),
    focus: () => quickSpawnFocus(),
    changed: () => quickSpawnRerender(),
  },
  error: '',              // crowd's refusal, or what is missing
  errorManager: null,     // { id, name }: the Manager finishing a failed setup
  loadError: '',
  busy: null,             // the id of a start in flight from Enter
};
// Spawns sent and not yet seen through, oldest first:
// { id, mode, workspace, repo, prompt, files, title, background, state, error, knownIds, nameBase, draftNote, hostLabel }.
// `mode` is new-box.js's (task, manager, issue, cascade, pr-review, pr-work).
// `hostLabel` names another machine picked by hand to start it (crow#1941):
// no session of its own arrives here.
// `state` is 'starting' (crowd has it), 'unknown' (its answer was lost) or
// 'failed' (crowd refused it).
let quickSpawnPending = [];
// The sessions spawns from this page were answered with. A Starting row never
// stands for one of these: it belongs to the start that got that answer.
const quickSpawnOwned = new Set();
let quickSpawnSeq = 0;
let quickSpawnLoadGen = 0;

// Whether the SDK runtime is known to be off for work sessions here, so crowd
// would refuse a start on this machine. Not while another machine is picked in
// the Host select: that one's own setting decides.
function quickSpawnSdkOff(d) {
  const mode = newBoxMode(d);
  if (mode !== 'task' && mode !== 'pr-work') return false;
  return !quickSpawnElsewhere(d) && typeof uiConfig !== 'undefined' && !!uiConfig && uiConfig.sdkWorkRuntime === false;
}

// Another machine is picked by hand in the Host select, and this start has one.
function quickSpawnElsewhere(d) {
  return quickSpawnTakesHost(d) && quickSpawnHostOffered()
    && !!d.host && d.host.value !== 'auto' && d.host.value !== 'this';
}

// A start another machine could make: one from words, not a link.
function quickSpawnTakesHost(d) {
  const mode = newBoxMode(d);
  return mode === 'task' || mode === 'manager';
}

// The Host select (crow#1941), while `machines.picker` is on.
function quickSpawnHostOffered() {
  return typeof machinesPickerOn !== 'undefined' && !!machinesPickerOn
    && typeof machineHostField === 'function';
}

// The open draft's Host field, or null.
function quickSpawnHostField() {
  const card = document.querySelector('#board .quick-spawn');
  return (card && card.__host) || null;
}

// Ask for the machines again at the next draw: on every open.
let quickSpawnHostStale = true;

// ---------------------------------------------------------------------------
// Remembered choices
// ---------------------------------------------------------------------------

function quickSpawnLast() {
  try {
    const v = JSON.parse(localStorage.getItem(QUICK_SPAWN_LAST_KEY) || 'null');
    return v && typeof v === 'object' ? v : {};
  } catch (_) { return {}; }
}

function quickSpawnRemember(workspace, repo) {
  const last = quickSpawnLast();
  const repos = Object.assign({}, last.repos && typeof last.repos === 'object' ? last.repos : {});
  repos[String(workspace).toLowerCase()] = repo;
  try {
    localStorage.setItem(QUICK_SPAWN_LAST_KEY, JSON.stringify({ workspace, repos }));
  } catch (_) { /* private mode: the choice holds for this page */ }
}

// The workspace the draft starts in: the one it has, else the last one used,
// else `defaults.managerWorkspace`, else the first. As with its repo, the
// draft's workspace stays its workspace when the list lacks it: the picker
// asks until someone picks (quickSpawnWorkspaceGone).
function quickSpawnPickWorkspace(d) {
  const list = d.workspaces || [];
  const find = (name) => (name
    ? list.find((w) => w.name.toLowerCase() === String(name).toLowerCase()) || null : null);
  if (d.workspace) return find(d.workspace) ? find(d.workspace).name : d.workspace;
  const keep = find(quickSpawnLast().workspace)
    || (typeof resolveDefaultWorkspace === 'function' ? resolveDefaultWorkspace(d.defaultWorkspace, list) : null)
    || list[0] || null;
  return keep ? keep.name : null;
}

// The repo preselected: the one the draft has, else the last one used in
// this workspace, else the only one. With several and none used yet, none:
// the picker asks. The draft's repo stays its repo even when a listing lacks
// it: the picker asks until someone picks (quickSpawnRepoGone), and selects
// it again if it comes back. A prompt never moves to another repo unasked.
function quickSpawnPickRepo(d) {
  const entry = d.workspace ? d.repos[d.workspace.toLowerCase()] : null;
  const repos = (entry && entry.repos) || [];
  const has = (name) => (name ? repos.find((r) => r.name.toLowerCase() === String(name).toLowerCase()) : null);
  if (d.repo) return has(d.repo) ? has(d.repo).name : d.repo;
  const lastRepos = quickSpawnLast().repos || {};
  const keep = has(lastRepos[(d.workspace || '').toLowerCase()]) || (repos.length === 1 ? repos[0] : null);
  return keep ? keep.name : null;
}

// ---------------------------------------------------------------------------
// Opening and loading
// ---------------------------------------------------------------------------

// "+". `restore` puts a refused start back in the box.
function openQuickSpawnDraft(restore) {
  if (typeof closeContextMenu === 'function') closeContextMenu();
  const d = quickSpawnDraft;
  if (restore) {
    dictationDrop(d);
    d.text = restore.prompt;
    d.files = restore.files || newBoxNewFiles();
    d.workspace = restore.workspace;
    d.repo = restore.repo;
    d.manager = !!restore.manager;
    d.prAction = null;
    newBoxRestorePRAction(d, restore.mode);
    d.error = restore.error || '';
    d.errorManager = null;
  }
  // A Couldn't start row whose start the draft now holds (its prompt, in its
  // workspace and repo) has done its job. One for the same prompt in another
  // repo hasn't: the draft holds one repo, and that start still needs doing.
  quickSpawnPending = quickSpawnPending.filter((p) => !(p.state === 'failed' && quickSpawnDraftHolds(p)));
  selectBoard(QUICK_SPAWN_BOARD);
  quickSpawnFocus();
}

// Opens the box ready for something: `manager` picks "No repo", or, false (a
// plain "+"), a repo again while nothing is typed; `text` fills
// it (asking first when it would replace yours).
async function openNewBox(opts) {
  const d = quickSpawnDraft;
  const s = opts || {};
  if (d.busy) { openQuickSpawnDraft(); return; }
  if (s.text != null && (dictationActive(d) || (d.text.trim() && d.text !== s.text))) {
    const ok = await confirmModal('Replace the text in New?', { title: 'New', okLabel: 'Replace' });
    if (!ok) return;
  }
  if (s.text != null) {
    dictationDrop(d);
    d.text = s.text;
  }
  if (s.manager) d.manager = true;
  else if (s.manager === false && !d.text.trim()) d.manager = false;
  if (s.manager || s.text != null) {
    d.error = '';
    d.errorManager = null;
  }
  openQuickSpawnDraft();
}

// The draft's workspace is one the last workspace list came back without.
function quickSpawnWorkspaceGone(d) {
  return !!(d.workspace && d.workspaces && !d.workspaces.some((w) => quickSpawnSameName(w.name, d.workspace)));
}

// The draft's repo is one the workspace's last listing came back without.
function quickSpawnRepoGone(d) {
  const entry = d.workspace ? d.repos[d.workspace.toLowerCase()] : null;
  return !!(d.repo && entry && entry.repos && !entry.repos.some((r) => quickSpawnSameName(r.name, d.repo)));
}

// Names compared as crowd compares them: case aside.
function quickSpawnSameName(a, b) {
  return String(a || '').toLowerCase() === String(b || '').toLowerCase();
}

// The draft holds this start: its text, and for one that isn't a link, in its
// workspace and repo (or with none).
function quickSpawnDraftHolds(p) {
  return quickSpawnDraft.text === p.prompt && quickSpawnDraft.files === p.files && quickSpawnSamePlace(p);
}

function quickSpawnSamePlace(p) {
  const d = quickSpawnDraft;
  if (p.mode !== 'task' && p.mode !== 'manager') return true;
  return quickSpawnSameName(d.workspace, p.workspace)
    && (p.mode === 'manager' ? d.manager : !d.manager && quickSpawnSameName(d.repo, p.repo));
}

// A start went through: the next box is a fresh one, with a repo again.
function quickSpawnClear(d) {
  // Speech still on its way is for the next box, not the start that left.
  if (!dictationActive(d)) d.dictation = null;
  d.text = '';
  d.files = newBoxNewFiles();
  d.manager = false;
  d.preview = null;
  d.prAction = null;
}

// Files dropped, pasted or picked.
function quickSpawnAddFiles(files) {
  newBoxAddFiles(quickSpawnDraft, files, () => quickSpawnRerender());
  quickSpawnFocus();
}

function quickSpawnFocus() {
  const ta = document.querySelector('#board .qs-prompt');
  if (ta && !ta.readOnly) {
    try { ta.focus(); } catch (_) {}
  }
}

// Called by refreshBoard: the workspaces and the default on every open, then
// the chosen workspace's repos.
async function refreshQuickSpawnDraft() {
  const d = quickSpawnDraft;
  const gen = ++quickSpawnLoadGen;
  quickSpawnLoadOptions();
  dictationCheck(quickSpawnRerender);
  try {
    const [w, dflt] = await Promise.all([rpc('workspace-list'), rpc('defaults-get')]);
    if (gen !== quickSpawnLoadGen) return;
    d.workspaces = ((w && w.workspaces) || []).map((x) => ({ id: x.id, name: x.name }));
    d.defaultWorkspace = dflt && dflt.defaults ? dflt.defaults.manager_workspace : null;
    d.loadError = '';
  } catch (e) {
    if (gen !== quickSpawnLoadGen) return;
    d.loadError = 'Could not load workspaces: ' + ((e && e.message) || e);
    quickSpawnRerender();
    return;
  }
  d.workspace = quickSpawnPickWorkspace(d);
  quickSpawnHostStale = true;
  quickSpawnRerender();
  if (d.workspace && !quickSpawnWorkspaceGone(d)) await quickSpawnLoadRepos(d.workspace, gen);
}

// The agents and what each takes, on every open: crowd's first check of them
// can take a while, so the box doesn't wait for it.
async function quickSpawnLoadOptions() {
  const d = quickSpawnDraft;
  try {
    d.options = await rpc('start-options');
    d.optionsError = '';
  } catch (e) {
    d.optionsError = 'Could not load the agents: ' + ((e && e.message) || e);
  }
  quickSpawnRerender();
}

async function quickSpawnLoadRepos(workspace, gen) {
  const d = quickSpawnDraft;
  const key = workspace.toLowerCase();
  // Read again on every open: a repo cloned since shows up.
  try {
    const res = await rpc('workspace-repos', { workspace });
    if (gen !== quickSpawnLoadGen) return;
    d.repos[key] = { repos: (res && res.repos) || [], path: (res && res.path) || '' };
    if (d.workspace && d.workspace.toLowerCase() === key) d.repo = quickSpawnPickRepo(d);
  } catch (e) {
    if (gen !== quickSpawnLoadGen) return;
    // A failed listing leaves the draft's repo as it was: the picker shows
    // it, and the next listing finds it again.
    d.repos[key] = { error: 'Could not list the repos in ' + workspace + ': ' + ((e && e.message) || e) };
  }
  quickSpawnRerender();
}

// An open draft that has nothing to offer looks again: when /rpc is back
// after a drop (onServerChanged, rpc.js) and on the boards' 20 s poll
// (app.js). That is a workspace list or repo listing that failed (a draft
// opened or reloaded while crowd restarts), and one that came back empty, so
// a workspace added from the note's Settings link, or a repo cloned since,
// shows up. Agents that failed to load are asked for again too. A draft with something to pick is left as it is.
function quickSpawnRetryLoad() {
  if (!quickSpawnOnDraft()) return;
  const d = quickSpawnDraft;
  if (d.loadError || (d.workspaces && !d.workspaces.length)) { refreshQuickSpawnDraft(); return; }
  if (d.optionsError) quickSpawnLoadOptions();
  const entry = d.workspace && !quickSpawnWorkspaceGone(d) ? d.repos[d.workspace.toLowerCase()] : null;
  if (entry && (entry.error || (entry.repos && !entry.repos.length))) {
    quickSpawnLoadRepos(d.workspace, quickSpawnLoadGen);
  }
}

function quickSpawnOnDraft() {
  return typeof selectedBoard !== 'undefined' && selectedBoard === QUICK_SPAWN_BOARD;
}

function quickSpawnRerender() {
  if (!quickSpawnOnDraft()) return;
  const root = document.getElementById('board');
  if (root) renderQuickSpawnDraft(root);
}

// ---------------------------------------------------------------------------
// The draft
// ---------------------------------------------------------------------------

// Kept across renders (as the Inbox keeps its cards), so a poll never drops
// what is being typed. Built again when the pane was cleared, and when the
// Host select comes or goes with its flag (the text is kept in the draft).
function renderQuickSpawnDraft(root) {
  let card = root.querySelector('.quick-spawn');
  const hostOn = quickSpawnHostOffered();
  if (!card || !!card.__host !== hostOn) {
    root.innerHTML = '';
    card = quickSpawnCard(hostOn);
    root.appendChild(card);
    quickSpawnHostStale = true;
  }
  quickSpawnUpdate(card);
}

function quickSpawnCard(hostOn) {
  const d = quickSpawnDraft;
  if (!d.choices) d.choices = newBoxChoices();
  const card = el('div', 'quick-spawn');
  // The question, with the Repo select in it: the select lies unseen over the
  // name, so the name reads as part of the sentence and a press opens the
  // system's own picker (quickSpawnUpdateHero).
  const hero = el('h1', 'qs-hero');
  hero.appendChild(el('span', 'qs-hero-ask'));
  const repoLabel = el('span', 'qs-hero-repo');
  const repoPick = el('span', 'qs-repo-pick');
  const repoName = el('span', 'qs-repo-name');
  repoName.setAttribute('aria-hidden', 'true');
  repoPick.appendChild(repoName);
  repoLabel.append(repoPick, el('span', 'qs-hero-end', '?'));
  hero.appendChild(repoLabel);
  card.appendChild(hero);

  // One frame (composer-box.js): the text, and under it what goes with it,
  // where, how it runs, and Start.
  const ta = el('textarea', 'text-prompt-input qs-prompt');
  const { box, bar, end } = composerBox(ta);
  box.classList.add('qs-box');
  box.insertBefore(dictationHeard(), bar);
  const tray = el('div', 'agent-attachments nb-files');
  tray.hidden = true;
  box.insertBefore(tray, bar);
  // What an attached video lacks (new-box-record.js).
  const note = el('div', 'nb-video-note');
  note.setAttribute('role', 'status');
  note.hidden = true;
  box.insertBefore(note, bar);
  bar.classList.add('qs-bar');
  bar.insertBefore(newBoxAttachControl(quickSpawnAddFiles), end);
  bar.insertBefore(dictationControl(() => d), end);
  bar.insertBefore(newBoxRecordControl(() => d), end);
  end.appendChild(newBoxOptionsControl(d, () => quickSpawnRerender()));
  card.appendChild(box);
  card.appendChild(dictationNote());
  // Read out as it changes: it is what the box will do.
  const plan = el('div', 'nb-plan');
  plan.setAttribute('role', 'status');
  card.appendChild(plan);
  const actionsFor = el('div', 'nb-pr-actions');
  actionsFor.setAttribute('role', 'group');
  actionsFor.setAttribute('aria-label', 'What to do with the pull request');
  for (const [value, label] of [['review', 'Review'], ['work', 'Work on it']]) {
    const b = el('button', 'text-prompt-btn nb-pr-action', label);
    b.type = 'button';
    b.dataset.action = value;
    b.onclick = () => { newBoxPickPRAction(d, value); quickSpawnRerender(); quickSpawnFocus(); };
    actionsFor.appendChild(b);
  }
  card.appendChild(actionsFor);

  const pickers = el('div', 'qs-pickers');
  const wsLabel = el('label', 'qs-field');
  wsLabel.appendChild(el('span', 'qs-label', 'Workspace'));
  const ws = el('select', 'text-prompt-input qs-workspace');
  ws.setAttribute('aria-label', 'Workspace');
  ws.onchange = () => {
    d.workspace = ws.value || null;
    d.repo = null;
    d.error = '';
    d.repo = quickSpawnPickRepo(d);
    quickSpawnRerender();
    if (d.workspace) quickSpawnLoadRepos(d.workspace, quickSpawnLoadGen);
  };
  wsLabel.appendChild(ws);
  const repo = el('select', 'text-prompt-input qs-repo');
  repo.setAttribute('aria-label', 'Repo');
  repo.onchange = () => {
    d.manager = repo.value === NEW_BOX_NO_REPO;
    if (!d.manager) d.repo = repo.value || null;
    d.error = '';
    quickSpawnRerender();
  };
  repoPick.appendChild(repo);
  pickers.append(wsLabel);
  bar.insertBefore(pickers, end);

  // Which machine starts it (crow#1941): the Host field, reading this box as
  // the first message. This machine starts it itself, as without the field; a
  // session with no ticket never goes elsewhere on Automatic's say.
  if (hostOn) {
    const cfg = {
      prompt: ta, action: 'Start', picked: d.host,
      onPick: (picked) => { d.host = picked; quickSpawnUpdate(card); },
    };
    quickSpawnHostFor(cfg, d);
    const host = machineHostField(() => ({
      workspace: d.workspace && !quickSpawnWorkspaceGone(d) ? d.workspace : null,
      agent: newBoxOptions(d).agent,
    }), cfg);
    card.__host = host;
    card.__hostCfg = cfg;
    const hostLabel = el('label', 'qs-field qs-host');
    hostLabel.appendChild(el('span', 'qs-label', 'Host'));
    hostLabel.appendChild(host.select);
    pickers.appendChild(hostLabel);
    host.note.classList.add('qs-host-note');
    card.appendChild(host.note);
  }
  card.appendChild(el('div', 'qs-note'));

  ta.rows = 4;
  ta.placeholder = 'What do you want done? Or paste an issue or pull request link.';
  ta.setAttribute('aria-label', 'What to start');
  ta.value = d.text;
  ta.addEventListener('input', () => {
    d.text = ta.value;
    quickSpawnUpdate(card);
  });
  // As in the session composer: files attach, whatever else came with them.
  ta.addEventListener('paste', (e) => {
    const files = agentComposerClipboardFiles(e.clipboardData);
    if (!files.length) return;
    e.preventDefault();
    quickSpawnAddFiles(files);
  });
  ta.addEventListener('keydown', (e) => {
    if (e.key !== 'Enter' || e.isComposing) return;
    // ⌘/Ctrl+Enter: start in the background and open another draft. Only
    // here: in a session's composer it queues the message.
    if (e.metaKey || e.ctrlKey) {
      e.preventDefault();
      e.stopPropagation();
      quickSpawnSend({ background: true });
      return;
    }
    // Enter sends and Shift+Enter is a newline, except with an on-screen
    // keyboard (composer-viewport.js), as in the session composer.
    const sends = typeof composerEnterSends === 'function' ? composerEnterSends(e) : !e.shiftKey;
    if (sends) {
      e.preventDefault();
      quickSpawnSend({ background: false });
    }
  });

  const error = el('div', 'qs-error');
  error.setAttribute('role', 'alert');
  card.appendChild(error);

  const log = el('a', 'qs-manager', 'Dispatch log');
  log.href = '#/dispatch-log';
  log.title = 'Every start from an issue link, and what came of it';
  log.onclick = (e) => { e.preventDefault(); selectBoard('dispatch-log'); };
  card.appendChild(log);
  const next = composerTool('qs-send-next', 'sendNext', 'Start & next',
    'Start it in the background and leave a fresh box (⌘/Ctrl+Enter)');
  next.onclick = (e) => { e.preventDefault(); quickSpawnSend({ background: true }); };
  const send = el('button', 'compose-send qs-send');
  send.type = 'button';
  send.onclick = (e) => {
    e.preventDefault();
    quickSpawnSend({ background: !!(e.metaKey || e.ctrlKey) });
  };
  end.append(next, send);
  return card;
}

// Bring the kept card up to date with the draft, leaving what is being typed
// alone (the box follows `d.text` only when the draft changed it).
function quickSpawnUpdate(card) {
  const d = quickSpawnDraft;
  const busy = !!d.busy;
  d.elsewhere = quickSpawnElsewhere(d);
  newBoxCheckLink(d, () => quickSpawnRerender());
  // A link names its own repo, and that repo its workspace.
  const isLink = !!newBoxLink(d.text);
  card.querySelector('.qs-pickers').hidden = isLink;

  const ws = card.querySelector('.qs-workspace');
  const wsNames = (d.workspaces || []).map((w) => w.name);
  const wsGone = quickSpawnWorkspaceGone(d);
  const wsSig = JSON.stringify([wsNames, wsGone]);
  if (ws.__sig !== wsSig) {
    ws.__sig = wsSig;
    ws.innerHTML = '';
    if (!d.workspaces) ws.appendChild(quickSpawnPlaceholder('Loading…'));
    else if (wsGone && wsNames.length) ws.appendChild(quickSpawnPlaceholder('Choose a workspace…'));
    for (const name of wsNames) {
      const opt = el('option', null, name);
      opt.value = name;
      ws.appendChild(opt);
    }
  }
  if (wsGone) ws.value = '';
  else if (d.workspace && ws.value !== d.workspace) ws.value = d.workspace;
  ws.disabled = busy || !wsNames.length;

  // A workspace that is gone has no repos to offer.
  const entry = d.workspace && !wsGone ? d.repos[d.workspace.toLowerCase()] : null;
  const listFailed = !!(entry && entry.error);
  // With no list, the picker still shows the repo a start would go to.
  const repos = (entry && entry.repos) || (listFailed && d.repo ? [{ name: d.repo }] : []);
  const repo = card.querySelector('.qs-repo');
  const gone = quickSpawnRepoGone(d);
  const asks = !d.manager && (!d.repo || gone);
  const repoSig = JSON.stringify([d.workspace, entry ? repos.map((r) => r.name) : null, asks]);
  if (repo.__sig !== repoSig) {
    repo.__sig = repoSig;
    repo.innerHTML = '';
    if (!entry) repo.appendChild(quickSpawnPlaceholder(d.workspace && !wsGone ? 'Loading…' : '—'));
    else if (asks) repo.appendChild(quickSpawnPlaceholder(repos.length ? 'Choose a repo…' : 'No repos'));
    for (const r of repos) {
      const opt = el('option', null, r.name);
      opt.value = r.name;
      opt.title = r.path || '';
      repo.appendChild(opt);
    }
    const none = el('option', null, 'No repo: start a Manager');
    none.value = NEW_BOX_NO_REPO;
    repo.appendChild(none);
  }
  repo.value = d.manager ? NEW_BOX_NO_REPO : asks ? '' : d.repo;
  repo.disabled = busy || !d.workspace || wsGone;

  quickSpawnUpdateHero(card, isLink, asks);

  // What stops a start before crowd is asked.
  const note = card.querySelector('.qs-note');
  let noteText = '';
  let noteAction = null;
  // A failed load is tried again once crowd is back, or now from the button.
  const retry = ['Try again', () => quickSpawnRetryLoad()];
  const agentProblem = newBoxAgentProblem(d);
  if (d.loadError && !isLink) { noteText = d.loadError; noteAction = retry; }
  else if (d.optionsError && newBoxChoiceHeld(d, newBoxMode(d))) {
    noteText = 'The agents didn’t load.';
    noteAction = retry;
  }
  else if (quickSpawnSdkOff(d)) {
    noteText = 'A session with no ticket runs on the SDK runtime, which is off for work sessions. Turn it on in '
      + 'Settings → Experimental' + (isLink ? '.' : ', or pick No repo to start a Manager.');
    noteAction = ['Open Settings → Experimental', () => { if (window.openSettings) window.openSettings('experimental'); }];
  } else if (agentProblem) {
    noteText = agentProblem;
  } else if (isLink) {
    noteText = '';
  } else if (d.workspaces && !d.workspaces.length) {
    noteText = 'No workspaces are configured. Add one in Settings → Workspaces, and clone a repo in its folder. '
      + 'It shows up here once it is added.';
    noteAction = ['Open Settings → Workspaces', () => { if (window.openSettings) window.openSettings('workspaces'); }];
  } else if (wsGone) {
    noteText = d.workspace + ' is no longer a configured workspace. Pick a workspace.';
  } else if (d.manager) {
    noteText = '';  // it needs no repo
  } else if (entry && entry.error) { noteText = entry.error; noteAction = retry; }
  else if (entry && !repos.length) {
    noteText = 'No repos are cloned in ' + d.workspace + (entry.path ? ' (' + entry.path + ')' : '')
      + '. Clone one there, pick another workspace, or paste an issue link. It shows up here once it is cloned.';
    noteAction = ['Look again', () => quickSpawnRetryLoad()];
  } else if (gone) {
    noteText = d.repo + ' is no longer cloned in ' + d.workspace + '. Pick a repo, or clone it there again.';
  }
  if (note.__text !== noteText) {
    note.__text = noteText;
    note.innerHTML = '';
    if (noteText) note.appendChild(el('span', null, noteText));
    if (noteAction) {
      const b = el('button', 'text-prompt-btn', noteAction[0]);
      b.type = 'button';
      b.onclick = noteAction[1];
      note.appendChild(b);
    }
  }
  note.hidden = !noteText;

  const ta = card.querySelector('.qs-prompt');
  if (ta.value !== d.text) ta.value = d.text;
  ta.readOnly = busy;
  newBoxRenderFiles(card.querySelector('.nb-files'), d, () => quickSpawnRerender());
  card.querySelector('.nb-attach').disabled = busy;
  dictationRender(card, d);
  // One of them has the microphone at a time.
  card.querySelector('.nb-record').disabled = busy || newBoxRecordOn() || dictationActive(d);

  // The Host select asks for the machines for this workspace: on every open,
  // and when the workspace changes. It follows whether this browser is local,
  // which `loadUIConfig` may learn after the draft is drawn.
  const host = card.__host;
  if (host) {
    host.sync();
    const takesHost = quickSpawnTakesHost(d);
    host.note.hidden = !takesHost;
    card.querySelector('.qs-host').hidden = !takesHost;
    const hostWorkspace = d.workspace && !wsGone ? d.workspace : null;
    // A Manager and a session go to different machines, and so may two agents.
    const hostFor = JSON.stringify([hostWorkspace, quickSpawnHostFor(card.__hostCfg, d), newBoxOptions(d).agent]);
    if (takesHost && (quickSpawnHostStale || card.__hostFor !== hostFor)) {
      quickSpawnHostStale = false;
      card.__hostFor = hostFor;
      host.refresh();
    }
    host.select.disabled = busy;
  }

  const error = card.querySelector('.qs-error');
  const errorSig = JSON.stringify([d.error, d.errorManager]);
  if (error.__sig !== errorSig) {
    error.__sig = errorSig;
    error.textContent = d.error;
    if (d.error && d.errorManager) {
      const open = el('a', 'nb-error-manager', 'Open ' + d.errorManager.name);
      open.href = '#/sessions/' + encodeURIComponent(d.errorManager.id);
      const id = d.errorManager.id;
      open.onclick = (e) => { e.preventDefault(); selectSession(id); };
      error.append(' ', open);
    }
  }
  error.hidden = !d.error;

  const plan = newBoxPlan(d);
  const planEl = card.querySelector('.nb-plan');
  if (planEl.textContent !== plan.text) planEl.textContent = plan.text;
  planEl.classList.toggle('nb-plan-problem', !!plan.problem);
  const offered = newBoxLink(d.text) && newBoxLink(d.text).kind === 'pr' && !newBoxHolder(d) ? newBoxPRActions(d) : [];
  const prActions = card.querySelector('.nb-pr-actions');
  prActions.hidden = offered.length < 2;
  const chosen = newBoxMode(d);
  for (const b of prActions.children) {
    b.hidden = !offered.includes(b.dataset.action);
    b.disabled = busy;
    b.setAttribute('aria-pressed', String(chosen === 'pr-' + b.dataset.action));
  }
  newBoxSyncOptions(card.querySelector('.nb-options'), d);

  quickSpawnUpdateButtons(card);
}

// The question over the box. With a repo it names it; with none picked, or "No
// repo", the select sits under the question; a link names its own repo.
function quickSpawnUpdateHero(card, isLink, asks) {
  const d = quickSpawnDraft;
  const repo = card.querySelector('.qs-repo');
  const inline = !d.manager && !asks;
  const ask = isLink ? 'What should we build?'
    : d.manager ? 'What should we work on?'
      : inline ? 'What should we build in' : 'What should we build?';
  const askEl = card.querySelector('.qs-hero-ask');
  if (askEl.textContent !== ask) askEl.textContent = ask;
  card.querySelector('.qs-hero').classList.toggle('qs-hero-stacked', !inline);
  card.querySelector('.qs-hero-repo').hidden = isLink;
  card.querySelector('.qs-hero-end').hidden = !inline;
  const shown = repo.selectedOptions[0];
  const name = d.manager ? 'No repo' : (shown && shown.textContent) || '—';
  const nameEl = card.querySelector('.qs-repo-name');
  if (nameEl.textContent !== name) nameEl.textContent = name;
  card.querySelector('.qs-repo-pick').classList.toggle('qs-repo-off', repo.disabled);
}

// What the Host field asks and says for a session or a Manager. Returns which.
function quickSpawnHostFor(cfg, d) {
  const manager = d.manager;
  cfg.noun = manager ? 'Manager' : 'session';
  cfg.ticketless = !manager;
  cfg.staysHere = () => manager && newBoxStaysHere(Object.assign(newBoxOptionParams(d), newBoxFileParams(d)));
  cfg.listParams = manager ? { mode: 'manager' } : { mode: 'work', route: 'local', ticketless: true };
  return cfg.noun;
}

// An option that stands for no choice: its value is empty, so a picker with
// nothing chosen shows it.
function quickSpawnPlaceholder(text) {
  const opt = el('option', null, text);
  opt.value = '';
  return opt;
}

function quickSpawnUpdateButtons(card) {
  const d = quickSpawnDraft;
  const busy = !!d.busy;
  const send = card.querySelector('.qs-send');
  const next = card.querySelector('.qs-send-next');
  const plan = newBoxPlan(d);
  const needsWorkspace = !newBoxLink(d.text) && !d.workspace;
  const blocked = busy || needsWorkspace || !!plan.waiting || !!plan.blocked;
  const holder = newBoxHolder(d);
  send.disabled = blocked;
  next.disabled = blocked;
  next.hidden = !!holder;
  // Start lights up once there is something for it to start.
  const mode = newBoxMode(d);
  const enough = mode === 'manager' || (!!d.text.trim() && (mode !== 'task' || (!!d.repo && !quickSpawnRepoGone(d))));
  send.classList.toggle('qs-ready', !blocked && enough && (!!holder || !quickSpawnSdkOff(d)));
  send.classList.toggle('qs-busy', busy);
  if (busy) composerFace(send, null, 'Starting…');
  else if (holder) composerFace(send, null, 'Open session');
  else composerFace(send, 'send', 'Start', 'Start it and open it (Enter). ⌘/Ctrl-click starts it in the background.');
  if (busy && !send.querySelector('.action-spinner')) send.prepend(el('span', 'action-spinner'));
}

// ---------------------------------------------------------------------------
// Sending
// ---------------------------------------------------------------------------

// How long `work-on-issue` may take with `wait`: setup.sh's fetch, worktree and
// agent launch, maybe after a clone. The CLI's `start-work` waits as long.
const NEW_BOX_ISSUE_TIMEOUT_MS = 600000;

// The call a start makes: { method, params, timeoutMs, session }. `session`
// names a crowd answer that isn't a session as the refusal it is.
function quickSpawnCall(d, mode, prompt, hostParams) {
  const options = newBoxOptionParams(d);
  const link = newBoxLink(d.text);
  const answer = (newBoxPreview(d) || {}).answer || {};
  const url = (link && (answer.url || link.pull || link.url)) || null;
  if (mode === 'issue') {
    return {
      method: 'work-on-issue', params: Object.assign({ url, wait: true }, options), timeoutMs: NEW_BOX_ISSUE_TIMEOUT_MS,
    };
  }
  if (mode === 'cascade') {
    const params = { url, wait: true, cascade: true };
    if (link.flags) params.cascade_flags = link.flags;
    return { method: 'work-on-issue', params: Object.assign(params, options), timeoutMs: NEW_BOX_ISSUE_TIMEOUT_MS };
  }
  if (mode === 'pr-review') return { method: 'start-review', params: Object.assign({ url }, options) };
  if (mode === 'pr-work') return { method: 'spawn-child', params: Object.assign({ pr_url: url }, options, newBoxFileParams(d)) };
  if (mode === 'manager') {
    const params = Object.assign({ workspace: d.workspace }, options, newBoxFileParams(d), hostParams || {});
    if (params.host === 'auto' && newBoxStaysHere(params)) params.host = 'this';  // the Host note says so
    if (prompt.trim()) params.prompt = prompt.trim();
    return { method: 'create-manager', params, timeoutMs: machineHostCreateTimeoutMs(params) };
  }
  return {
    method: 'spawn-child',
    params: Object.assign({ workspace: d.workspace, repo: d.repo, task: prompt }, options, newBoxFileParams(d), hostParams || {}),
  };
}

// `work-on-issue` answers a setup that failed as a result, not an error. As the
// refusal it is, with the Manager that is finishing it.
function quickSpawnRefusalIn(result) {
  if (!result || result.route !== 'start-work' || result.status === 'ok') return null;
  let message;
  if (result.status === 'already_dispatching') {
    message = 'This issue is already being set up. Its session shows in the sidebar when it is ready.';
  } else {
    message = (result.message || 'The setup failed') + (result.step ? ' (' + result.step + ')' : '');
    if (result.fallback_manager) message += '\nA Manager, ' + result.fallback_manager.name + ', is finishing the setup.';
    else if (result.no_fallback_reason) message += '\nNo session was made: ' + result.no_fallback_reason + '.';
  }
  const e = new Error(message);
  e.code = 'start-work';
  e.manager = result.fallback_manager || null;
  return e;
}

// Start what the box says it will. Nothing is typed into anyone's conversation.
async function quickSpawnSend(opts) {
  const background = !!(opts && opts.background);
  const d = quickSpawnDraft;
  if (d.busy) return;
  const ta = document.querySelector('#board .qs-prompt');
  if (ta && d.text !== ta.value) {
    // Typed a moment ago, and not yet read (an IME, a paste): what it will do
    // is worked out from it first.
    d.text = ta.value;
    quickSpawnRerender();
  }
  const prompt = d.text;
  const mode = newBoxMode(d);
  const plan = newBoxPlan(d);
  if (plan.waiting || plan.blocked) return;
  const holder = newBoxHolder(d);
  if (holder) { quickSpawnClear(d); selectSession(holder.id); return; }
  if (mode === 'task' && !prompt.trim()) { quickSpawnFocus(); return; }
  const problem = newBoxAgentProblem(d);
  if (problem) { d.error = problem; d.errorManager = null; quickSpawnRerender(); return; }
  const pickers = mode === 'task' || mode === 'manager';
  if (pickers && (!d.workspace || quickSpawnWorkspaceGone(d))) { d.error = 'Pick a workspace first.'; quickSpawnRerender(); return; }
  if (mode === 'task' && (!d.repo || quickSpawnRepoGone(d))) { d.error = 'Pick a repo first.'; quickSpawnRerender(); return; }
  // A host that can't take it now says why under the select, and nothing is
  // sent (crow#1941).
  const host = quickSpawnTakesHost(d) ? quickSpawnHostField() : null;
  if (host) {
    const why = host.problem();
    if (why) { host.showProblem(why); return; }
  }
  const hostParams = host ? host.params() : null;
  const hostOption = host ? host.options.find((o) => o.value === hostParams.host) : null;
  const elsewhere = !!hostParams && hostParams.host !== 'auto' && hostParams.host !== 'this';
  const call = quickSpawnCall(d, mode, prompt, hostParams);
  const answer = (newBoxPreview(d) || {}).answer || {};
  const linkRepo = String(answer.repo || newBoxLinkName(d).split('#')[0]).split('/').pop();

  const pending = {
    id: 'qs-' + (++quickSpawnSeq), mode, workspace: pickers ? d.workspace : (answer.workspace || ''),
    repo: mode === 'task' ? d.repo : mode === 'manager' ? '' : linkRepo, prompt, files: d.files, background,
    title: pickers ? '' : newBoxLinkName(d), url: call.params.url || call.params.pr_url || null, number: answer.number || null,
    state: 'starting', error: '', draftNote: '',
    // Its row stands in until a session it didn't know of, named as crowd
    // names this start's, arrives (quickSpawnClaims).
    knownIds: new Set((typeof sessions !== 'undefined' ? sessions : []).map((s) => s.id)),
    nameBase: mode === 'task' ? quickSpawnNameBase(d.repo, prompt) : '',
    hostLabel: elsewhere ? ((hostOption && hostOption.label) || hostParams.host) : null,
  };
  quickSpawnPending.push(pending);
  if (mode === 'task') quickSpawnRemember(d.workspace, d.repo);
  d.error = '';
  d.errorManager = null;
  // In the background the draft is fresh at once, with the same workspace and
  // repo; from Enter it holds the text until crowd answers.
  if (background) quickSpawnClear(d);
  else d.busy = pending.id;
  if (typeof renderSidebar === 'function') renderSidebar();
  quickSpawnRerender();
  if (background) quickSpawnFocus();

  let result = null;
  let failure = null;
  const rpcOpts = {
    // Past the deadline crowd may still answer: that settles it.
    onLate: (late, err) => quickSpawnLate(pending, late, err || quickSpawnRefusalIn(late)),
  };
  if (call.timeoutMs) rpcOpts.timeoutMs = call.timeoutMs;
  try {
    result = await rpc(call.method, call.params, rpcOpts);
    failure = quickSpawnRefusalIn(result);
  } catch (e) {
    failure = e || new Error(call.method + ' failed');
  }
  if (failure) {
    if (d.busy === pending.id) d.busy = null;
    const message = failure.message || String(failure);
    if (quickSpawnOutcomeUnknown(failure, call.params)) quickSpawnLostTouch(pending, message, quickSpawnMayBeQueued(failure));
    else quickSpawnRefused(pending, message, failure.manager);
    return;
  }
  // Still busy until the session opens or the draft is drawn empty: the box
  // shows the prompt until then, and Enter would read it back and send it
  // again.
  try {
    await quickSpawnStarted(pending, result, !background);
  } finally {
    if (d.busy === pending.id) {
      d.busy = null;
      quickSpawnRerender();
    }
  }
}

// True when the call ended without crowd's answer, so the spawn may still
// run: it timed out (crowd answers to `onLate`, if at all), or the socket
// closed after the request went out (no answer comes). crowd's own refusals
// carry a JSON-RPC code; a call that never left the page (no socket, a dead
// login) throws before it is sent.
function quickSpawnOutcomeUnknown(e, params) {
  // crowd's own word that it doesn't know: the send to another machine got
  // no answer from Corveil, so it may be queued there (crow#1941).
  if (quickSpawnMayBeQueued(e)) return true;
  if (!e || e.code != null) return false;
  if (e.rpcTimeout) return true;
  // One message over crowd's limit closes the socket, and rpc.js rejects
  // every call still out as too large. Only a spawn whose own params can't
  // fit was that message, and crowd never read it.
  if (e.rpcTooLarge) return !quickSpawnTooLarge(params);
  return /^rpc: connection closed\b/.test(String(e.message || ''));
}

// crowd's code for a send whose outcome is unknown (machine-picker.js).
function quickSpawnMayBeQueued(e) {
  return !!e && typeof MACHINE_OUTCOME_UNKNOWN_CODE !== 'undefined' && e.code === MACHINE_OUTCOME_UNKNOWN_CODE;
}

// crowd's WebSocket message limit (CrowDaemon.maxWebSocketFrameSize).
const QUICK_SPAWN_MESSAGE_LIMIT = 1 << 20;

function quickSpawnTooLarge(params) {
  return new TextEncoder().encode(JSON.stringify(params || {})).length >= QUICK_SPAWN_MESSAGE_LIMIT;
}

// crowd answered with the session (on time, or late with `open` false unless
// the draft is still empty and waiting for it).
async function quickSpawnStarted(pending, result, open) {
  if (result && result.dispatched) { quickSpawnSentElsewhere(pending, result); return; }
  const d = quickSpawnDraft;
  const id = result && result.session_id;
  quickSpawnPending = quickSpawnPending.filter((p) => p !== pending);
  if (id) quickSpawnOwned.add(id);
  // Sent: the next "+" opens a fresh draft. Not the same prompt meant for
  // another repo.
  if (!pending.background && quickSpawnDraftHolds(pending)) quickSpawnClear(d);
  // The new row is there before the pane moves to it.
  if (typeof refreshSessions === 'function') await refreshSessions();
  if (typeof renderSidebar === 'function') renderSidebar();
  if (open && id && quickSpawnOnDraft()) selectSession(id);
  else quickSpawnRerender();
  quickSpawnWarnAgent(result);
  // Where Automatic put a Manager (crow#1832).
  if (pending.mode === 'manager' && typeof showMachinePickToast === 'function') showMachinePickToast(result);
}

// crowd queued it for another machine (crow#1941): no session arrives here,
// so its row goes now, and a toast names the machine and the run.
function quickSpawnSentElsewhere(pending, result) {
  const d = quickSpawnDraft;
  quickSpawnPending = quickSpawnPending.filter((p) => p !== pending);
  if (!pending.background && quickSpawnDraftHolds(pending)) quickSpawnClear(d);
  if (pending.draftNote && d.error === pending.draftNote) d.error = '';
  if (typeof renderSidebar === 'function') renderSidebar();
  quickSpawnRerender();
  if (typeof showMachinePickToast === 'function') {
    showMachinePickToast(result, pending.mode === 'manager' ? 'Manager' : 'session');
  }
}

// Where a start that lost touch may be: another machine's sidebar, or this one's.
function quickSpawnWhere(p) {
  return p.hostLabel ? p.hostLabel + '’s sidebar' : 'the sidebar';
}

// crowd made the session but its agent didn't start: say why, and how to
// retry (the warning names `crow start-agent`).
function quickSpawnWarnAgent(result) {
  if (!result || !result.warning) return;
  if (result.agent_started === false) {
    alertModal((result.name || 'The session') + ' was created, but its agent didn’t start. ' + result.warning,
      { title: 'New' });
  } else if (result.seeded === false || result.route === 'start-work') {
    // A Manager that launched without its first message, or a setup that
    // finished with something to say.
    alertModal((result.name || result.session_name || 'The session') + ': ' + result.warning, { title: 'New' });
  }
}

// The answer was lost. Not a refusal: its row stays under Starting, and from
// Enter its prompt leaves the draft, with a note, so Enter can't send it
// again. Its session arriving (quickSpawnOnSessions) or a late answer
// (quickSpawnLate) settles it; clicking the row puts the prompt back, after a
// warning.
function quickSpawnLostTouch(pending, message, crowdSaid) {
  const d = quickSpawnDraft;
  pending.state = 'unknown';
  pending.error = message;
  if (!pending.background && quickSpawnDraftHolds(pending)) {
    quickSpawnClear(d);
    // crowd's -32010 says it all; otherwise, where it may be.
    pending.draftNote = crowdSaid ? message + '.'
      : 'Lost touch with crowd before it answered (' + message + '). It may have '
        + (pending.hostLabel ? 'been queued for ' + pending.hostLabel : 'started') + ' anyway: check '
        + quickSpawnWhere(pending) + ' before starting it again.';
    d.error = pending.draftNote;
  }
  // Its session may be in the sidebar already.
  quickSpawnOnSessions(typeof sessions !== 'undefined' ? sessions : []);
  if (typeof renderSidebar === 'function') renderSidebar();
  quickSpawnRerender();
}

// crowd's answer after the call timed out.
function quickSpawnLate(pending, result, err) {
  const d = quickSpawnDraft;
  if (!quickSpawnPending.includes(pending)) {
    // Already settled by its session arriving, or dismissed, or put back in
    // the draft. A late success still owns its session; and a prompt put back
    // and not sent again started after all, so it leaves the draft. One
    // queued for another machine is said, as on time.
    if (result && result.dispatched) {
      if (!d.busy && quickSpawnDraftHolds(pending)) {
        quickSpawnClear(d);
        d.error = 'It was queued for ' + (pending.hostLabel || 'another machine') + ' after all.';
      }
      quickSpawnRerender();
      if (typeof showMachinePickToast === 'function') {
        showMachinePickToast(result, pending.mode === 'manager' ? 'Manager' : 'session');
      }
      return;
    }
    if (result && result.session_id) {
      quickSpawnOwned.add(result.session_id);
      if (!d.busy && quickSpawnDraftHolds(pending)) {
        quickSpawnClear(d);
        d.error = (result.name || result.session_name || 'The session') + ' started after all: it is in the sidebar.';
      }
    }
    if (typeof refreshSessions === 'function') refreshSessions();
    quickSpawnRerender();
    // Its row settled on the session alone; only this answer says whether
    // the agent started.
    quickSpawnWarnAgent(result);
    return;
  }
  if (err) {
    // crowd's own "may still be queued" (crow#1941): still not known, so its
    // row stays, now with crowd's words.
    if (quickSpawnMayBeQueued(err)) {
      pending.error = err.message || String(err);
      if (typeof renderSidebar === 'function') renderSidebar();
      return;
    }
    quickSpawnRefused(pending, err.message || String(err), err.manager);
    return;
  }
  if (pending.draftNote && d.error === pending.draftNote) d.error = '';
  const open = !pending.background && quickSpawnOnDraft() && !d.busy && !d.text.trim() && !newBoxFileCount(d) && !d.dictation;
  quickSpawnStarted(pending, result, open);
}

// crowd refused: nothing was started. The text goes back in the draft when
// the draft can take it (nothing else typed, and the same workspace and repo
// picked), with crowd's message. Otherwise, or when the draft isn't on
// screen, a Couldn't start row keeps it.
function quickSpawnRefused(pending, message, manager) {
  const d = quickSpawnDraft;
  // An empty box isn't "No repo" by choice for a Manager's text to come back
  // to: it takes it back, and the choice with it.
  const cleared = pending.background && pending.mode === 'manager' && !d.text.trim() && !d.manager
    && quickSpawnSameName(d.workspace, pending.workspace);
  const free = !d.busy && !d.dictation && (!newBoxFileCount(d) || d.files === pending.files) && (!d.text.trim() || d.text === pending.prompt) && (cleared || quickSpawnSamePlace(pending));
  if (free) {
    d.text = pending.prompt;
    d.files = pending.files;
    if (pending.mode === 'manager') d.manager = true;
    // Who has the link may be what refused it: ask again.
    d.preview = null;
    newBoxRestorePRAction(d, pending.mode);
    d.error = message;
    d.errorManager = manager || null;
  }
  if (free && quickSpawnOnDraft()) {
    quickSpawnPending = quickSpawnPending.filter((p) => p !== pending);
  } else {
    pending.state = 'failed';
    pending.error = message;
  }
  if (typeof renderSidebar === 'function') renderSidebar();
  quickSpawnRerender();
  if (free) quickSpawnFocus();
}

// ---------------------------------------------------------------------------
// The sidebar's Starting rows
// ---------------------------------------------------------------------------

// The session each pending spawn's row gives way to, by pending id: one
// that wasn't there when it was sent, is a work session in its repo with no
// ticket and no parent, is named as crowd names this start's session, and
// isn't another start's (an answered one's, or one an older pending start
// took). That is its own row, so the two never show at once. The name keeps
// one start's row, a lost one's above all, from being taken by another
// start's session in the same repo: a lost start that made no session keeps
// its row, and its prompt, until you dismiss it.
//
// The name holds only the prompt's first four words, so two starts can share
// it. A lost start that shares it with another start still open here claims
// nothing: no session can be told to be its own, so it keeps its row and its
// prompt until the other is answered (that one's session is then owned, and
// out of reach). A session of that name made elsewhere (another tab, the CLI,
// MCP) can't be told apart from its own; only an id sent with the start could.
function quickSpawnClaims(list) {
  const taken = new Set();
  const claims = new Map();
  const shared = (p) => quickSpawnPending.some((q) => q !== p && q.state !== 'failed' && q.mode === p.mode
    && (p.mode === 'task' ? quickSpawnSameName(q.repo, p.repo) && q.nameBase === p.nameBase
      : p.mode === 'manager' || q.url === p.url));
  for (const p of quickSpawnPending) {
    // One sent to another machine has no session here to give way to.
    if (p.state === 'failed' || p.hostLabel || (p.state === 'unknown' && shared(p))) continue;
    const mine = (list || []).find((s) => !taken.has(s.id) && !quickSpawnOwned.has(s.id) && !p.knownIds.has(s.id)
      && quickSpawnIsItsSession(p, s));
    if (mine) { taken.add(mine.id); claims.set(p.id, mine.id); }
  }
  return claims;
}

// A session that arrived is the one this start asked for, going by what crowd
// gives each kind: an issue's holds its link, a pull request's is named for its
// number, and a Manager can be any.
function quickSpawnIsItsSession(p, s) {
  const name = String(s.name || '').toLowerCase();
  const repo = p.repo.toLowerCase();
  if (p.mode === 'manager') return s.kind === 'manager';
  if (p.mode === 'pr-review') return s.kind === 'review' && !!p.number && name === 'review-' + repo + '-' + p.number;
  if (s.kind !== 'work' || s.parent_session_id) return false;
  if (p.mode === 'issue' || p.mode === 'cascade') {
    return !!s.ticket_url && newBoxTicketKey(s.ticket_url) === newBoxTicketKey(p.url)
      && !!s.is_cascade === (p.mode === 'cascade');
  }
  if (s.ticket_url || String(s.repo || '').toLowerCase() !== repo) return false;
  if (p.mode === 'pr-work') {
    const base = repo + '-pr-' + p.number;
    return !!p.number && (name === base || name.startsWith(base + '-'));
  }
  return quickSpawnNamedFor(s.name, p.nameBase);
}

// crowd names a task's session `{repo}-{slug}`, or `{repo}-{slug}-{n}` (n from
// 2 to 50) when that name is taken (ChildSpawn.taskNames, .suffixed).
function quickSpawnNameBase(repo, prompt) {
  return String(repo || '').toLowerCase() + '-' + quickSpawnTaskSlug(prompt);
}

function quickSpawnNamedFor(name, base) {
  const n = String(name || '').toLowerCase();
  if (n === base) return true;
  if (!n.startsWith(base + '-')) return false;
  const rest = n.slice(base.length + 1);
  return /^[0-9]+$/.test(rest) && Number(rest) >= 2 && Number(rest) <= 50;
}

// A task's slug, as crowd makes it: ChildSpawn.taskSlug and
// StartWork.slug(fromTitle:), ported. Fold accents, width and case, drop
// apostrophes, break words at anything not ASCII alphanumeric, drop
// stopwords, keep the first four words, joined by "-", within 40
// characters; "task" when none is left. fixtures/task-slugs.json holds both
// to the same cases (quick-spawn.test.js, ChildSpawnTaskSlugParityTests).
const QUICK_SPAWN_STOPWORDS = new Set((
  'a an the and or but nor so of to in on at by for from with into onto over via as is are was were be been '
  + 'being it its this that these those when while if then than should must can could would will shall may do '
  + 'does did has have had we our you your i my they their there here which who what where why how').split(' '));

// Foundation's `folding([.diacriticInsensitive, .widthInsensitive,
// .caseInsensitive])` then `lowercased()`, as far as the slug can tell: it
// keeps only ASCII letters and digits, so only what folds into them matters.
// Checked against Foundation one code point at a time over Latin, Greek,
// Cyrillic, punctuation, letterlike symbols, number forms, enclosed
// alphanumerics, ligatures and the fullwidth forms. Fullwidth ASCII becomes
// ASCII; accents go (canonical decomposition, marks dropped), but not
// compatibility forms: ², ½, ①, ™ and 𝐀 stay word breaks, as they do in
// Swift; case folding turns ß and ẞ into ss and ﬁ into fi, and leaves the
// dotless ı a break; ZWNJ and the halfwidth sound marks fold away.
function quickSpawnFold(text) {
  return String(text)
    .replace(/[\u200c\uff9e\uff9f]/g, '')
    .replace(/[\uff01-\uff5e]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0xfee0))
    .normalize('NFD').replace(/\p{M}/gu, '')
    .replace(/\u0131/g, ' ')
    .toUpperCase().toLowerCase()
    .replace(/[\u00df\u1e9e]/g, 'ss');
}

function quickSpawnTaskSlug(task) {
  let text = String(task || '');
  if (text.startsWith('[via MCP:') && text.indexOf(']') >= 0) text = text.slice(text.indexOf(']') + 1);
  const folded = quickSpawnFold(text);
  let cleaned = '';
  for (const ch of folded) {
    if ('\'\u2019\u2018\u02bc`'.includes(ch)) continue;
    cleaned += /^[a-z0-9]$/.test(ch) ? ch : ' ';
  }
  const words = cleaned.split(' ').filter((w) => w && !QUICK_SPAWN_STOPWORDS.has(w));
  let slug = '';
  for (const w of words.slice(0, 4)) {
    const next = slug ? slug + '-' + w : w;
    if (next.length > 40) break;
    slug = next;
  }
  if (!slug && words.length) slug = words[0].slice(0, 40);
  return slug || 'task';
}

// The pending spawns the sidebar shows.
function quickSpawnShown(list) {
  const claims = quickSpawnClaims(list);
  return quickSpawnPending.filter((p) => !claims.has(p.id));
}

// On every sessions refresh (sidebar.js): a start whose answer was lost is
// settled once its own session arrives, since no answer will.
function quickSpawnOnSessions(list) {
  const claims = quickSpawnClaims(list);
  for (const p of quickSpawnPending.slice()) {
    if (p.state !== 'unknown' || !claims.has(p.id)) continue;
    quickSpawnOwned.add(claims.get(p.id));
    quickSpawnPending = quickSpawnPending.filter((q) => q !== p);
  }
}

function quickSpawnRowSignature(p) {
  return JSON.stringify([p.state, p.error, p.repo, p.title, p.prompt.slice(0, 120), p.hostLabel, !!uiConfig.hideSessionDetails]);
}

function quickSpawnFirstLine(prompt) {
  const line = String(prompt).trim().split('\n')[0].trim();
  return line.length > 80 ? line.slice(0, 79) + '…' : line;
}

function quickSpawnRowName(p) {
  return quickSpawnFirstLine(p.title || p.prompt) || 'Manager';
}

// What it is, for its row's tooltip.
function quickSpawnRowWhat(p) {
  if (p.mode === 'manager') return 'a Manager in ' + p.workspace;
  if (p.mode === 'pr-review') return 'a review';
  return 'a session in ' + p.repo;
}

function quickSpawnRow(p) {
  const failed = p.state === 'failed';
  const unknown = p.state === 'unknown';
  const row = el('div', 'session-row status-accent quick-spawn-row'
    + (failed ? ' qs-failed' : unknown ? ' qs-lost' : ''));
  row.dataset.quickSpawnId = p.id;
  row.style.borderLeftColor = failed ? 'var(--red)' : unknown ? 'var(--orange)' : 'var(--accent)';
  const top = el('div', 'row-top');
  const lead = el('div', 'row-lead');
  lead.appendChild(el('span', 'name', quickSpawnRowName(p)));
  top.appendChild(lead);
  const trail = el('div', 'row-trail');
  if (unknown) trail.appendChild(el('span', 'action-spinner'));
  if (failed || unknown) {
    const x = el('button', 'qs-dismiss', '×');
    x.type = 'button';
    x.title = 'Dismiss';
    x.setAttribute('aria-label', 'Dismiss');
    x.onclick = (e) => {
      e.stopPropagation();
      quickSpawnPending = quickSpawnPending.filter((q) => q !== p);
      renderSidebar();
    };
    trail.appendChild(x);
  } else {
    trail.appendChild(el('span', 'action-spinner'));
  }
  top.appendChild(trail);
  row.appendChild(top);
  if (!uiConfig.hideSessionDetails) {
    row.appendChild(el('div', 'meta', [p.mode === 'manager' ? 'Manager' : p.repo, p.workspace].filter(Boolean).join(' · ')));
  }
  const status = el('div', 'qs-row-status',
    failed ? 'Couldn’t start: ' + p.error
      : unknown ? (p.hostLabel ? 'Lost touch: it may be queued for ' + p.hostLabel : 'Lost touch: it may still be starting')
        : p.hostLabel ? 'Sending to ' + p.hostLabel + '…' : 'Starting…');
  row.appendChild(status);
  row.title = failed
    ? 'Couldn’t start: ' + p.error + '\nClick to put it back in the draft.'
    : unknown && p.hostLabel
      ? 'Crow lost touch before it heard back (' + p.error + '). It may be queued for ' + p.hostLabel + ': check '
        + quickSpawnWhere(p) + ', then dismiss this row.\nClick to put the prompt back in the draft.'
      : unknown
        ? 'Crow lost touch with crowd before it answered (' + p.error + '). crowd finishes a start it began, so '
          + 'this row gives way to its session when that arrives.\nClick to put the prompt back in the draft.'
        : (p.hostLabel ? 'Sending ' + quickSpawnRowWhat(p) + ' to ' + p.hostLabel : 'Starting ' + quickSpawnRowWhat(p))
          + (p.title || p.prompt ? ': ' + (p.title || p.prompt) : '');
  row.onclick = failed || unknown ? () => quickSpawnReopen(p) : null;
  return row;
}

// A Couldn't start or Lost touch row, clicked: the prompt back in the draft,
// with crowd's message. Text already in the draft is replaced only when you
// say so, and a start that may have gone through is put back only when you
// say so too: sending it again could make a second session.
async function quickSpawnReopen(p) {
  const d = quickSpawnDraft;
  if (d.busy) { openQuickSpawnDraft(); return; }
  const unknown = p.state === 'unknown';
  const replaces = dictationActive(d) || (d.text.trim() && d.text !== p.prompt) || (newBoxFileCount(d) > 0 && d.files !== p.files);
  if (unknown || replaces) {
    const ok = await confirmModal(
      (unknown
        ? 'Crow lost touch with crowd before it answered (' + p.error + '), so this session may have '
          + (p.hostLabel ? 'been queued for ' + p.hostLabel : 'started') + ' anyway: check ' + quickSpawnWhere(p)
          + ' first, or starting it again could make a second one. '
        : '')
      + 'Put the prompt back in the draft?' + (replaces ? ' This replaces what is in it now.' : ''),
      { title: 'New', okLabel: unknown ? 'Put it back' : 'Replace' });
    if (!ok || !quickSpawnPending.includes(p)) return;
  }
  quickSpawnPending = quickSpawnPending.filter((q) => q !== p);
  const pickers = p.mode === 'task' || p.mode === 'manager';
  openQuickSpawnDraft({
    // A link carries no workspace or repo of its own, and a Manager no repo:
    // the box keeps the ones it has.
    prompt: p.prompt, files: p.files, workspace: pickers ? p.workspace : d.workspace, repo: p.mode === 'task' ? p.repo : d.repo,
    manager: p.mode === 'manager', mode: p.mode, error: unknown ? '' : p.error,
  });
}

// ⌘⇧H on the draft: the next host that can take it (crow#1941). A dialog open over the draft keeps its own keys (it listens
// first, on capture).
document.addEventListener('keydown', (e) => {
  if (!quickSpawnOnDraft() || !(e.metaKey || e.ctrlKey) || !e.shiftKey) return;
  if (!(e.key === 'h' || e.key === 'H' || e.code === 'KeyH')) return;
  const host = quickSpawnHostField();
  if (!host || quickSpawnDraft.busy || newBoxLink(quickSpawnDraft.text) || document.querySelector('.modal-dialog-backdrop')) return;
  e.preventDefault();
  e.stopPropagation();
  host.cycle();
});
