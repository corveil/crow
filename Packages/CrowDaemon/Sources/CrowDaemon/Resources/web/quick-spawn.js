'use strict';
// Crow web UI — Starting a coding session from the sidebar with no ticket and
// no Manager turn (crow#1834).
//
// A plain click on the sidebar's "+" opens a new-session draft in the main
// pane: a workspace, a repo cloned in it, and a prompt. Sending it calls
// `spawn-child` with no parent and the prompt as its task, and nothing else: no
// Manager, no ticket. crowd names the session `{repo}-{slug}` from the prompt,
// makes its worktree, and starts Claude Code on the SDK runtime with the prompt
// and the one-PR rule as its first message.
//
//   - Enter (or Start) starts it and opens it once its runner has the prompt.
//   - Cmd/Ctrl+Enter (or Cmd/Ctrl-click, or "Start & next") starts it in the
//     background and opens a fresh draft with the same workspace and repo.
//     In a session's own composer that key still queues (agent-composer.js):
//     this binding is the draft's alone.
//
// Either way the session shows in the sidebar at once, under Starting, until
// its own row arrives. A refused spawn keeps its text and shows crowd's
// message: in the draft when the draft can take it back, else on a Couldn't
// start row that puts it back in the draft when clicked. A start whose answer
// was lost (the call timed out, or the socket closed while crowd had it) is
// not a refusal: crowd finishes a spawn it began either way. Its row stays
// under Starting until its session arrives or a late answer settles it, and
// its prompt leaves the draft, so Enter can't start it twice.
//
// ⌥-click, right-click and a long press on "+" still open the New Manager
// dialog, and the draft links to it.
//
// crowd starts these sessions on the SDK runtime only, so while that is off for
// work sessions the draft says so up front, with the way to its setting.
//
// With the `machines.picker` trial on (crow#1941), the draft gets the New Manager
// dialog's Host select (machine-picker.js): Automatic, This machine and each
// other machine, ⌘⇧H to cycle it. Start sends it as `spawn-child`'s `host`.
// Another machine gets the session through Corveil dispatch: there is no
// session to wait for here, so its row goes once crowd answers, and a toast
// names the machine and the run. A lost answer keeps its row, which no local
// session settles, until you dismiss it.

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
  // The host picked by hand in the Host select (crow#1941), { value, label,
  // machine }, or null for Automatic. Kept here, as the text is: the card,
  // and the field in it, is built again whenever the pane is.
  host: null,
  text: '',
  error: '',              // crowd's refusal, or what is missing
  loadError: '',
  busy: null,             // the id of a start in flight from Enter
};
// Spawns sent and not yet seen through, oldest first:
// { id, workspace, repo, prompt, background, state, error, knownIds, nameBase, draftNote, hostLabel }.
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
  const elsewhere = quickSpawnHostOffered() && d.host && d.host.value !== 'auto' && d.host.value !== 'this';
  return !elsewhere && typeof uiConfig !== 'undefined' && !!uiConfig && uiConfig.sdkWorkRuntime === false;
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

// Ask for the machines again at the next draw: on every open, as the New
// Manager dialog does when it opens.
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

// "+". `restore` puts a refused spawn back in the draft.
function openQuickSpawnDraft(restore) {
  if (typeof closeContextMenu === 'function') closeContextMenu();
  const d = quickSpawnDraft;
  if (restore) {
    d.text = restore.prompt;
    d.workspace = restore.workspace;
    d.repo = restore.repo;
    d.error = restore.error || '';
  }
  // A Couldn't start row whose start the draft now holds (its prompt, in its
  // workspace and repo) has done its job. One for the same prompt in another
  // repo hasn't: the draft holds one repo, and that start still needs doing.
  quickSpawnPending = quickSpawnPending.filter((p) => !(p.state === 'failed' && quickSpawnDraftHolds(p)));
  selectBoard(QUICK_SPAWN_BOARD);
  quickSpawnFocus();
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

// The draft holds this start: its prompt, in its workspace and repo.
function quickSpawnDraftHolds(p) {
  const d = quickSpawnDraft;
  return d.text === p.prompt && quickSpawnSameName(d.workspace, p.workspace) && quickSpawnSameName(d.repo, p.repo);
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
// shows up. A draft with something to pick is left as it is.
function quickSpawnRetryLoad() {
  if (!quickSpawnOnDraft()) return;
  const d = quickSpawnDraft;
  if (d.loadError || (d.workspaces && !d.workspaces.length)) { refreshQuickSpawnDraft(); return; }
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
  const card = el('div', 'quick-spawn');
  const head = el('div', 'board-head');
  head.appendChild(el('div', 'board-title', 'New session'));
  card.appendChild(head);
  card.appendChild(el('div', 'qs-hint',
    'A work session in its own worktree and branch, with no ticket and no Manager turn. '
    + 'Enter starts it and opens it; ⌘/Ctrl+Enter starts it in the background and opens another draft.'));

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
  const repoLabel = el('label', 'qs-field');
  repoLabel.appendChild(el('span', 'qs-label', 'Repo'));
  const repo = el('select', 'text-prompt-input qs-repo');
  repo.setAttribute('aria-label', 'Repo');
  repo.onchange = () => {
    d.repo = repo.value || null;
    d.error = '';
    quickSpawnRerender();
  };
  repoLabel.appendChild(repo);
  pickers.append(wsLabel, repoLabel);
  card.appendChild(pickers);

  const ta = el('textarea', 'text-prompt-input qs-prompt');
  // Which machine starts it (crow#1941): the New Manager dialog's Host field,
  // reading this prompt as its first message. This machine starts the session
  // itself, as without the field; a ticketless session never goes elsewhere
  // on Automatic's say.
  if (hostOn) {
    const host = machineHostField(() => ({
      workspace: d.workspace && !quickSpawnWorkspaceGone(d) ? d.workspace : null,
    }), {
      prompt: ta, noun: 'session', action: 'Start', ticketless: true,
      listParams: { mode: 'work', route: 'local', ticketless: true, agent: 'claude-code' },
      picked: d.host, onPick: (picked) => { d.host = picked; quickSpawnUpdate(card); },
    });
    card.__host = host;
    const hostLabel = el('label', 'qs-field qs-host');
    hostLabel.appendChild(el('span', 'qs-label', 'Host'));
    hostLabel.appendChild(host.select);
    pickers.appendChild(hostLabel);
    host.note.classList.add('qs-host-note');
    card.appendChild(host.note);
  }
  card.appendChild(el('div', 'qs-note'));

  ta.rows = 6;
  ta.placeholder = 'What should it do? It becomes the session’s first message.';
  ta.setAttribute('aria-label', 'Prompt');
  ta.value = d.text;
  ta.addEventListener('input', () => {
    d.text = ta.value;
    quickSpawnUpdateButtons(card);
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
  card.appendChild(ta);

  const error = el('div', 'qs-error');
  error.setAttribute('role', 'alert');
  card.appendChild(error);

  const actions = el('div', 'qs-actions');
  const manager = el('a', 'qs-manager', 'Start a Manager instead');
  manager.href = '#';
  manager.onclick = (e) => {
    e.preventDefault();
    if (typeof openNewManagerDialog === 'function') openNewManagerDialog();
  };
  actions.appendChild(manager);
  const next = el('button', 'text-prompt-btn qs-send-next', 'Start & next');
  next.type = 'button';
  next.title = 'Start it in the background and open another draft (⌘/Ctrl+Enter)';
  next.onclick = (e) => { e.preventDefault(); quickSpawnSend({ background: true }); };
  const send = el('button', 'text-prompt-btn primary qs-send', 'Start');
  send.type = 'button';
  send.title = 'Start it and open it (Enter). ⌘/Ctrl-click starts it in the background.';
  send.onclick = (e) => {
    e.preventDefault();
    quickSpawnSend({ background: !!(e.metaKey || e.ctrlKey) });
  };
  actions.append(next, send);
  card.appendChild(actions);
  return card;
}

// Bring the kept card up to date with the draft, leaving what is being typed
// alone (the box follows `d.text` only when the draft changed it).
function quickSpawnUpdate(card) {
  const d = quickSpawnDraft;
  const busy = !!d.busy;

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
  const asks = !d.repo || gone;
  const repoSig = JSON.stringify([d.workspace, entry ? repos.map((r) => r.name) : null, asks]);
  if (repo.__sig !== repoSig) {
    repo.__sig = repoSig;
    repo.innerHTML = '';
    if (!entry) repo.appendChild(quickSpawnPlaceholder(d.workspace && !wsGone ? 'Loading…' : '—'));
    else if (asks && repos.length) repo.appendChild(quickSpawnPlaceholder('Choose a repo…'));
    for (const r of repos) {
      const opt = el('option', null, r.name);
      opt.value = r.name;
      opt.title = r.path || '';
      repo.appendChild(opt);
    }
  }
  repo.value = asks ? '' : d.repo;
  repo.disabled = busy || listFailed || !repos.length;

  // What stops a start before crowd is asked.
  const note = card.querySelector('.qs-note');
  let noteText = '';
  let noteAction = null;
  // A failed load is tried again once crowd is back, or now from the button.
  const retry = ['Try again', () => quickSpawnRetryLoad()];
  if (d.loadError) { noteText = d.loadError; noteAction = retry; }
  else if (quickSpawnSdkOff(d)) {
    noteText = 'A session started here runs on the SDK runtime, which is off for work sessions. Turn it on in '
      + 'Settings → Experimental, or start a Manager instead.';
    noteAction = ['Open Settings → Experimental', () => { if (window.openSettings) window.openSettings('experimental'); }];
  } else if (d.workspaces && !d.workspaces.length) {
    noteText = 'No workspaces are configured. Add one in Settings → Workspaces, and clone a repo in its folder. '
      + 'It shows up here once it is added.';
    noteAction = ['Open Settings → Workspaces', () => { if (window.openSettings) window.openSettings('workspaces'); }];
  } else if (wsGone) {
    noteText = d.workspace + ' is no longer a configured workspace. Pick a workspace.';
  } else if (entry && entry.error) { noteText = entry.error; noteAction = retry; }
  else if (entry && !repos.length) {
    noteText = 'No repos are cloned in ' + d.workspace + (entry.path ? ' (' + entry.path + ')' : '')
      + '. Clone one there, or pick another workspace. It shows up here once it is cloned.';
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

  // The Host select asks for the machines for this workspace: on every open,
  // and when the workspace changes. It follows whether this browser is local,
  // which `loadUIConfig` may learn after the draft is drawn.
  const host = card.__host;
  if (host) {
    host.sync();
    const hostWorkspace = d.workspace && !wsGone ? d.workspace : null;
    if (quickSpawnHostStale || card.__hostWorkspace !== hostWorkspace) {
      quickSpawnHostStale = false;
      card.__hostWorkspace = hostWorkspace;
      host.refresh();
    }
    host.select.disabled = busy;
  }

  const error = card.querySelector('.qs-error');
  if (error.textContent !== d.error) error.textContent = d.error;
  error.hidden = !d.error;

  quickSpawnUpdateButtons(card);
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
  const blocked = busy || !d.workspace;
  send.disabled = blocked;
  next.disabled = blocked;
  const label = busy ? 'Starting…' : 'Start';
  if (send.__label !== label) {
    send.__label = label;
    send.textContent = label;
    if (busy) send.insertBefore(el('span', 'action-spinner'), send.firstChild);
  }
}

// ---------------------------------------------------------------------------
// Sending
// ---------------------------------------------------------------------------

// `spawn-child` with no parent, the workspace, the repo and the prompt as its
// task: nothing else is called and nothing is typed anywhere.
async function quickSpawnSend(opts) {
  const background = !!(opts && opts.background);
  const d = quickSpawnDraft;
  if (d.busy) return;
  const ta = document.querySelector('#board .qs-prompt');
  if (ta) d.text = ta.value;
  const prompt = d.text;
  if (!prompt.trim()) { quickSpawnFocus(); return; }
  if (!d.workspace || quickSpawnWorkspaceGone(d)) { d.error = 'Pick a workspace first.'; quickSpawnRerender(); return; }
  if (!d.repo || quickSpawnRepoGone(d)) { d.error = 'Pick a repo first.'; quickSpawnRerender(); return; }
  // A host that can't take it now says why under the select, and nothing is
  // sent (crow#1941).
  const host = quickSpawnHostField();
  if (host) {
    const problem = host.problem();
    if (problem) { host.showProblem(problem); return; }
  }
  const hostParams = host ? host.params() : null;
  const hostOption = host ? host.options.find((o) => o.value === hostParams.host) : null;
  const elsewhere = !!hostParams && hostParams.host !== 'auto' && hostParams.host !== 'this';

  const pending = {
    id: 'qs-' + (++quickSpawnSeq), workspace: d.workspace, repo: d.repo, prompt, background,
    state: 'starting', error: '', draftNote: '',
    // Its row stands in until a session it didn't know of, named as crowd
    // names this start's, arrives (quickSpawnClaims).
    knownIds: new Set((typeof sessions !== 'undefined' ? sessions : []).map((s) => s.id)),
    nameBase: quickSpawnNameBase(d.repo, prompt),
    hostLabel: elsewhere ? ((hostOption && hostOption.label) || hostParams.host) : null,
  };
  quickSpawnPending.push(pending);
  quickSpawnRemember(d.workspace, d.repo);
  d.error = '';
  // In the background the draft is fresh at once, with the same workspace and
  // repo; from Enter it holds the text until crowd answers.
  if (background) d.text = '';
  else d.busy = pending.id;
  if (typeof renderSidebar === 'function') renderSidebar();
  quickSpawnRerender();
  if (background) quickSpawnFocus();

  let result = null;
  let failure = null;
  const params = Object.assign({ workspace: pending.workspace, repo: pending.repo, task: prompt }, hostParams || {});
  try {
    result = await rpc('spawn-child', params, {
      // Past the deadline crowd may still answer: that settles it.
      onLate: (late, err) => quickSpawnLate(pending, late, err),
    });
  } catch (e) {
    failure = e || new Error('spawn-child failed');
  }
  if (failure) {
    if (d.busy === pending.id) d.busy = null;
    const message = failure.message || String(failure);
    if (quickSpawnOutcomeUnknown(failure, params)) quickSpawnLostTouch(pending, message, quickSpawnMayBeQueued(failure));
    else quickSpawnRefused(pending, message);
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
  if (!pending.background && quickSpawnDraftHolds(pending)) d.text = '';
  // The new row is there before the pane moves to it.
  if (typeof refreshSessions === 'function') await refreshSessions();
  if (typeof renderSidebar === 'function') renderSidebar();
  if (open && id && quickSpawnOnDraft()) selectSession(id);
  else quickSpawnRerender();
  quickSpawnWarnAgent(result);
}

// crowd queued it for another machine (crow#1941): no session arrives here,
// so its row goes now, and a toast names the machine and the run.
function quickSpawnSentElsewhere(pending, result) {
  const d = quickSpawnDraft;
  quickSpawnPending = quickSpawnPending.filter((p) => p !== pending);
  if (!pending.background && quickSpawnDraftHolds(pending)) d.text = '';
  if (pending.draftNote && d.error === pending.draftNote) d.error = '';
  if (typeof renderSidebar === 'function') renderSidebar();
  quickSpawnRerender();
  if (typeof showMachinePickToast === 'function') showMachinePickToast(result, 'session');
}

// Where a start that lost touch may be: another machine's sidebar, or this one's.
function quickSpawnWhere(p) {
  return p.hostLabel ? p.hostLabel + '’s sidebar' : 'the sidebar';
}

// crowd made the session but its agent didn't start: say why, and how to
// retry (the warning names `crow start-agent`).
function quickSpawnWarnAgent(result) {
  if (result && result.agent_started === false && result.warning) {
    alertModal((result.name || 'The session') + ' was created, but its agent didn’t start. ' + result.warning,
      { title: 'New session' });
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
    d.text = '';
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
        d.text = '';
        d.error = 'It was queued for ' + (pending.hostLabel || 'another machine') + ' after all.';
      }
      quickSpawnRerender();
      if (typeof showMachinePickToast === 'function') showMachinePickToast(result, 'session');
      return;
    }
    if (result && result.session_id) {
      quickSpawnOwned.add(result.session_id);
      if (!d.busy && quickSpawnDraftHolds(pending)) {
        d.text = '';
        d.error = (result.name || 'The session') + ' started after all: it is in the sidebar.';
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
    quickSpawnRefused(pending, err.message || String(err));
    return;
  }
  if (pending.draftNote && d.error === pending.draftNote) d.error = '';
  const open = !pending.background && quickSpawnOnDraft() && !d.busy && !d.text.trim();
  quickSpawnStarted(pending, result, open);
}

// crowd refused: nothing was started. The text goes back in the draft when
// the draft can take it (nothing else typed, and the same workspace and repo
// picked), with crowd's message. Otherwise, or when the draft isn't on
// screen, a Couldn't start row keeps it.
function quickSpawnRefused(pending, message) {
  const d = quickSpawnDraft;
  const free = !d.busy && (!d.text.trim() || d.text === pending.prompt)
    && quickSpawnSameName(d.workspace, pending.workspace) && quickSpawnSameName(d.repo, pending.repo);
  if (free) {
    d.text = pending.prompt;
    d.error = message;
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
  const shared = (p) => quickSpawnPending.some((q) => q !== p && q.state !== 'failed'
    && quickSpawnSameName(q.repo, p.repo) && q.nameBase === p.nameBase);
  for (const p of quickSpawnPending) {
    // One sent to another machine has no session here to give way to.
    if (p.state === 'failed' || p.hostLabel || (p.state === 'unknown' && shared(p))) continue;
    const mine = (list || []).find((s) => !taken.has(s.id) && !quickSpawnOwned.has(s.id) && !p.knownIds.has(s.id)
      && s.kind === 'work' && !s.ticket_url && !s.parent_session_id
      && String(s.repo || '').toLowerCase() === p.repo.toLowerCase()
      && quickSpawnNamedFor(s.name, p.nameBase));
    if (mine) { taken.add(mine.id); claims.set(p.id, mine.id); }
  }
  return claims;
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
  return JSON.stringify([p.state, p.error, p.repo, p.prompt.slice(0, 120), p.hostLabel, !!uiConfig.hideSessionDetails]);
}

function quickSpawnFirstLine(prompt) {
  const line = String(prompt).trim().split('\n')[0].trim();
  return line.length > 80 ? line.slice(0, 79) + '…' : line;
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
  lead.appendChild(el('span', 'name', quickSpawnFirstLine(p.prompt)));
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
  if (!uiConfig.hideSessionDetails) row.appendChild(el('div', 'meta', p.repo + ' · ' + p.workspace));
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
        : (p.hostLabel ? 'Sending a session in ' + p.repo + ' to ' + p.hostLabel : 'Starting a session in ' + p.repo)
          + ': ' + p.prompt;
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
  const replaces = d.text.trim() && d.text !== p.prompt;
  if (unknown || replaces) {
    const ok = await confirmModal(
      (unknown
        ? 'Crow lost touch with crowd before it answered (' + p.error + '), so this session may have '
          + (p.hostLabel ? 'been queued for ' + p.hostLabel : 'started') + ' anyway: check ' + quickSpawnWhere(p)
          + ' first, or starting it again could make a second one. '
        : '')
      + 'Put the prompt back in the draft?' + (replaces ? ' This replaces the text in it now.' : ''),
      { title: 'New session', okLabel: unknown ? 'Put it back' : 'Replace' });
    if (!ok || !quickSpawnPending.includes(p)) return;
  }
  quickSpawnPending = quickSpawnPending.filter((q) => q !== p);
  openQuickSpawnDraft({ prompt: p.prompt, workspace: p.workspace, repo: p.repo, error: unknown ? '' : p.error });
}

// ⌘⇧H on the draft: the next host that can take it (crow#1941), as in the New
// Manager dialog. A dialog open over the draft keeps its own keys (it listens
// first, on capture).
document.addEventListener('keydown', (e) => {
  if (!quickSpawnOnDraft() || !(e.metaKey || e.ctrlKey) || !e.shiftKey) return;
  if (!(e.key === 'h' || e.key === 'H' || e.code === 'KeyH')) return;
  const host = quickSpawnHostField();
  if (!host || quickSpawnDraft.busy || document.querySelector('.modal-dialog-backdrop')) return;
  e.preventDefault();
  e.stopPropagation();
  host.cycle();
});
