'use strict';
// Crow web UI — background work in the SDK session view (crow#1698). A
// background command, a Monitor, a subagent or a workflow is a task (crow#1695)
// that can outlive the turn that launched it. crowd lists the live ones on the
// session row (`background_tasks`, crow#1696) and stops them one at a time or
// all at once (`stop-agent-task`, crow#1697).
//
//   - The status line. With no turn open and background work running, the
//     line above the composer says what runs: "Running · {title} · 3m 12s"
//     for one task, "Running 2 subagents and 1 command" for several, with the
//     newest subagent progress beside it, then Details and Stop. It is still
//     the session's one working indicator (crow#1687): a turn's own line
//     takes it back while the turn runs, and it leaves with the last task.
//   - Details lists each live task: its kind, its title, how long it has run,
//     a link to the card that launched it (a subagent's opens its thread),
//     and Stop, which reads "Stopping…" until the task leaves. Stop all stops
//     every task and never the session.
//   - What runs is crowd's `background_tasks` alone, whatever `activity` says
//     (a Monitor alone lets the session read done). The view's task snapshots
//     (agent-view.js `view.tasks`) only add what that list doesn't carry: the
//     launching call, a subagent's launch title, an end the stream saw before
//     crowd's next list.
//   - A background Bash card (agent-tools.js) reads "Running in background"
//     with its time until its task ends, then the task's status and summary
//     in place of the launch placeholder (`agentBackgroundCommand`).
//   - A subagent row shows its task's latest progress (agent-subagents.js).
//   - A turn the agent began because a task ended is labelled: "Woke when
//     `make` finished" (`agentWakeRow`).
//
// Titles are task descriptions, a subagent's launch title or a program name:
// never a full command line, which can hold secrets (the doing-now rule).

// kind → how it is drawn and counted. A kind this build doesn't know counts
// as a task.
const AGENT_TASK_KINDS = {
  subagent: { icon: 'bot', name: 'Subagent', one: 'subagent', many: 'subagents' },
  workflow: { icon: 'tiles', name: 'Workflow', one: 'workflow', many: 'workflows' },
  shell: { icon: 'terminal', name: 'Command', one: 'command', many: 'commands' },
  monitor: { icon: 'eye', name: 'Monitor', one: 'Monitor', many: 'Monitors' },
  other: { icon: 'bolt', name: 'Task', one: 'task', many: 'tasks' },
};
const AGENT_TASK_KIND_ORDER = ['subagent', 'workflow', 'shell', 'monitor', 'other'];

function agentTaskKind(kind) {
  return AGENT_TASK_KINDS[kind] || AGENT_TASK_KINDS.other;
}

// "2 subagents and 1 command", "1 subagent, 2 commands and 1 Monitor".
function agentTaskCountPhrase(tasks) {
  const counts = new Map();
  for (const t of tasks || []) {
    const kind = AGENT_TASK_KINDS[t && t.kind] ? t.kind : 'other';
    counts.set(kind, (counts.get(kind) || 0) + 1);
  }
  const parts = AGENT_TASK_KIND_ORDER.filter((k) => counts.has(k)).map((k) => {
    const n = counts.get(k);
    return n + ' ' + (n === 1 ? AGENT_TASK_KINDS[k].one : AGENT_TASK_KINDS[k].many);
  });
  if (parts.length < 2) return parts.join('');
  return parts.slice(0, -1).join(', ') + ' and ' + parts[parts.length - 1];
}

// The tasks that aren't another live task's own (a subagent's command):
// what the line and the sidebar badge count.
function agentTopLevelTasks(tasks) {
  const ids = new Set(tasks.map((t) => t.task_id));
  return tasks.filter((t) => !t.parent_task_id || !ids.has(t.parent_task_id));
}

// ---------------------------------------------------------------------------
// What runs
// ---------------------------------------------------------------------------

// The session's live background tasks, oldest first: crowd's list, with what
// the view's task snapshots add. A task whose end the stream has already
// carried is left out: crowd's list catches up on its next refresh.
//   { task_id, kind, description, started_at, parent_task_id, item_id, item,
//     last_tool_name, seq }
function agentBackgroundTasks(view, s) {
  const listed = s && Array.isArray(s.background_tasks) ? s.background_tasks : [];
  const out = [];
  for (const b of listed) {
    if (!b || typeof b.task_id !== 'string' || !b.task_id) continue;
    const full = view && view.tasks ? view.tasks.get(b.task_id) || null : null;
    if (full && ((full.status && full.status !== 'running') || full.ambient === true)) continue;
    const itemId = full && typeof full.item_id === 'string' ? full.item_id : null;
    out.push({
      task_id: b.task_id,
      kind: b.kind || (full && full.kind) || 'other',
      description: (full && full.description) || b.description || '',
      started_at: b.started_at || (full && full.started_at) || null,
      parent_task_id: b.parent_task_id || (full && full.parent_task_id) || null,
      item_id: itemId,
      item: itemId && view.items ? view.items.get(itemId) || null : null,
      last_tool_name: (full && full.last_tool_name) || null,
      seq: (view && view.taskSeq && view.taskSeq.get(b.task_id)) || 0,
    });
  }
  return out;
}

// Whether a subagent task's description is its progress: `task_progress`
// replaces the launch's description and sets `last_tool_name` with it, and
// the task keeps that text once it ends.
function agentTaskReportedProgress(t) {
  return !!t && t.kind === 'subagent' && !!t.last_tool_name;
}

// A task's one line: a subagent's launch title when its launch is loaded,
// else the task's own description. A subagent whose launch isn't loaded (it
// is older than the 200 items a view starts from) and whose description is
// now its progress goes by its stand-in row's title, "Earlier subagent".
function agentTaskTitle(t) {
  if (t.kind === 'subagent') {
    if (t.item && agentLaunchesSubagent(t.item)) return agentSubagentTitle(t.item);
    if (agentTaskReportedProgress(t)) return agentSubagentTitle({ stand_in: true });
  }
  return (t.description || '').trim() || agentTaskKind(t.kind).name;
}

// A subagent's latest progress (its task's description once `task_progress`
// replaced it), or null when that is still its title.
function agentTaskProgress(t) {
  if (t.kind !== 'subagent') return null;
  const progress = (t.description || '').trim();
  return progress && progress !== agentTaskTitle(t) ? progress : null;
}

// Whether the view can show what launched a task: a subagent's thread (by
// its launch, or by its own items when the launch is older than the loaded
// ones: agent-view.js `agentThreadKnown`), else the launching call, in a
// thread the view can open. Details links a task only then.
function agentTaskReachable(view, t) {
  if (!view || !t || !t.item_id) return false;
  if (t.kind === 'subagent') return agentThreadKnown(view, t.item_id);
  const item = view.items.get(t.item_id);
  if (!item) return false;
  return !item.parent_item_id || agentThreadKnown(view, item.parent_item_id);
}

// The status line's background state, or null to show the turn's line:
// { tasks, top, text, detail, since, stopTarget }. Only with no turn open,
// no request pending and the agent still there.
function agentBackgroundStatus(view, s) {
  if (!view || !s || s.pending_request || s.agent_state === 'exited') return null;
  if (agentActiveRun(view.turns, s.working_since).active) return null;
  const tasks = agentBackgroundTasks(view, s);
  if (!tasks.length) return null;
  const top = agentTopLevelTasks(tasks);
  const one = top.length === 1 ? top[0] : null;
  const text = one ? 'Running · ' + agentTaskTitle(one) : 'Running ' + agentTaskCountPhrase(top);
  // The newest subagent progress, whichever subagent made it.
  let detail = null;
  let newest = -1;
  for (const t of tasks) {
    const progress = agentTaskProgress(t);
    if (progress && t.seq >= newest) { newest = t.seq; detail = progress; }
  }
  // One task: its own time. Several: since the first of them started.
  let since = one ? one.started_at : null;
  if (!one) {
    const starts = top.map((t) => agentTime(t.started_at)).filter((t) => t != null);
    since = starts.length ? new Date(Math.min(...starts)).toISOString() : null;
  }
  return { tasks, top, text, detail, since, stopTarget: one ? one.task_id : null };
}

// ---------------------------------------------------------------------------
// Stopping
// ---------------------------------------------------------------------------

// Why a stop didn't take, in words, or null when the task ends anyway.
function agentStopRefusal(outcome) {
  if (!outcome || outcome.stopped) return null;
  switch (outcome.reason) {
    case 'not_running': case 'unknown_task': return null;
    case 'unsupported': return 'This kind of task can’t be stopped from here';
    case 'timeout': return 'It didn’t stop within 5 s';
    case 'failed': return 'Couldn’t stop it' + (outcome.error ? ': ' + outcome.error : '');
    default: return 'Couldn’t stop it' + (outcome.reason ? ' (' + outcome.reason + ')' : '');
  }
}

// Stops one task (`taskId`), or every one (null). The task reads "Stopping…"
// until it leaves the list; a refusal says why and offers Stop again. Never
// interrupts the turn or the session.
async function agentStopBackground(view, taskId) {
  if (!view) return;
  const key = taskId || '*';
  const held = view.stops.get(key);
  if (held && held.state === 'stopping') return;
  const s = sessions.find((x) => x.id === view.sessionId) || {};
  const targets = taskId ? [taskId] : agentBackgroundTasks(view, s).map((t) => t.task_id);
  view.stops.set(key, { state: 'stopping' });
  for (const id of targets) view.stops.set(id, { state: 'stopping' });
  renderAgentStatus();
  const params = { session_id: view.sessionId };
  if (taskId) params.task_id = taskId;
  else params.all = true;
  if (typeof agentComposerNewId === 'function') params.command_id = agentComposerNewId();
  let result = null;
  let error = null;
  try {
    result = await rpc('stop-agent-task', params);
  } catch (e) {
    error = (e && e.message) || String(e || 'error');
  }
  if (agentView !== view) return;
  if (!taskId) view.stops.delete('*');
  if (error) {
    // A task that ended meanwhile is refused as not running: it leaves on its
    // own. One still listed says why.
    for (const id of targets) view.stops.set(id, { state: 'error', text: 'Couldn’t stop it: ' + error });
  } else {
    const outcomes = taskId ? [Object.assign({ task_id: taskId }, result || {})]
      : (result && Array.isArray(result.tasks) ? result.tasks : []);
    for (const o of outcomes) {
      const refusal = o && o.task_id ? agentStopRefusal(o) : null;
      if (refusal) view.stops.set(o.task_id, { state: 'error', text: refusal });
    }
  }
  renderAgentStatus();
}

// ---------------------------------------------------------------------------
// The status line and Details
// ---------------------------------------------------------------------------

// The Details panel, just above the status line (made on first use).
function agentBackgroundPanel() {
  let panel = document.getElementById('agent-background');
  if (panel) return panel;
  const root = document.getElementById('agent-view');
  const status = document.getElementById('agent-status');
  if (!root || !status || status.parentNode !== root) return null;
  panel = el('div', 'agent-background');
  panel.id = 'agent-background';
  panel.setAttribute('role', 'region');
  panel.setAttribute('aria-label', 'Background work');
  panel.hidden = true;
  root.insertBefore(panel, status);
  return panel;
}

// Draws the background state `bg` (agentBackgroundStatus) into the status
// line, and Details when it is open. `bg` null clears what it drew, so the
// turn's line draws there again.
function renderAgentBackground(view, bg) {
  const line = document.getElementById('agent-status');
  const panel = agentBackgroundPanel();
  if (!bg) {
    if (line && line.classList.contains('background')) {
      line.classList.remove('background');
      line.textContent = '';
      line.__sig = null;
    }
    if (panel) { panel.hidden = true; panel.textContent = ''; panel.__sig = null; }
    if (view) { view.backgroundOpen = false; view.stops.clear(); }
    return;
  }
  // A stop's state goes with its task.
  const live = new Set(bg.tasks.map((t) => t.task_id));
  for (const id of [...view.stops.keys()]) if (id !== '*' && !live.has(id)) view.stops.delete(id);
  if (line) agentBackgroundLine(view, line, bg);
  // Details opens right above the line, whatever was added there since.
  if (panel && line && panel.nextElementSibling !== line) line.parentNode.insertBefore(panel, line);
  if (panel) agentBackgroundDetails(view, panel, bg);
  agentTickNow();
}

function agentStopState(view, id) {
  return view.stops.get(id) || null;
}

function agentBackgroundLine(view, line, bg) {
  const target = bg.stopTarget || '*';
  const stop = agentStopState(view, target);
  const open = !!view.backgroundOpen;
  const sig = JSON.stringify(['bg', bg.text, bg.detail, bg.since, open, bg.stopTarget, stop && stop.state]);
  if (line.__sig === sig) return;
  line.__sig = sig;
  line.classList.add('active', 'background');
  // Drawn into the line as it stands, so its dot keeps pulsing as the text
  // moves (crow#1898). Its buttons keep their handlers, so those read the
  // view and the button, never `bg`.
  const fresh = document.createDocumentFragment();
  const main = el('span', 'agent-status-main');
  main.appendChild(el('span', 'agent-working-dot'));
  main.appendChild(el('span', 'agent-status-doing', bg.text));
  if (bg.detail) {
    main.appendChild(el('span', 'agent-status-sep', '·'));
    main.appendChild(el('span', 'agent-status-detail', bg.detail));
  }
  if (bg.since) {
    main.appendChild(el('span', 'agent-status-sep', '·'));
    const t = el('span', 'agent-timer', '');
    t.dataset.since = bg.since;
    main.appendChild(t);
  }
  fresh.appendChild(main);
  const details = el('button', 'agent-background-toggle agent-status-btn', 'Details');
  details.type = 'button';
  details.setAttribute('aria-expanded', String(open));
  details.setAttribute('aria-controls', 'agent-background');
  details.onclick = () => {
    if (!agentView) return;
    agentView.backgroundOpen = !agentView.backgroundOpen;
    renderAgentStatus();
  };
  fresh.appendChild(details);
  const stopping = !!stop && stop.state === 'stopping';
  const label = stopping ? 'Stopping…' : bg.stopTarget ? 'Stop' : 'Stop all';
  const btn = el('button', 'agent-background-stop agent-status-btn', label);
  btn.type = 'button';
  btn.disabled = stopping;
  btn.setAttribute('aria-label', bg.stopTarget
    ? (stopping ? 'Stopping ' : 'Stop ') + agentTaskTitle(bg.top[0])
    : (stopping ? 'Stopping all background work' : 'Stop all background work'));
  if (bg.stopTarget) btn.dataset.task = bg.stopTarget;
  btn.onclick = (e) => agentStopBackground(agentView, e.currentTarget.dataset.task || null);
  fresh.appendChild(btn);
  domMorphChildren(line, fresh);
}

function agentBackgroundDetails(view, panel, bg) {
  const open = !!view.backgroundOpen;
  if (!open) {
    if (!panel.hidden || panel.__sig) { panel.hidden = true; panel.textContent = ''; panel.__sig = null; }
    return;
  }
  const rows = bg.tasks.map((t) => ({
    id: t.task_id, kind: t.kind, title: agentTaskTitle(t), progress: agentTaskProgress(t),
    from: t.parent_task_id && bg.tasks.some((p) => p.task_id === t.parent_task_id)
      ? agentTaskTitle(bg.tasks.find((p) => p.task_id === t.parent_task_id)) : null,
    since: t.started_at, link: agentTaskReachable(view, t), stop: agentStopState(view, t.task_id),
  }));
  const all = agentStopState(view, '*');
  const sig = JSON.stringify([rows, all && all.state]);
  if (panel.__sig === sig && !panel.hidden) return;
  panel.__sig = sig;
  panel.hidden = false;
  panel.textContent = '';
  const head = el('div', 'agent-background-head');
  head.appendChild(el('span', 'agent-background-title', 'Background work'));
  head.appendChild(el('span', 'agent-background-note', 'Stopping a task never stops the session'));
  panel.appendChild(head);
  const list = el('ul', 'agent-background-list');
  for (const r of rows) list.appendChild(agentBackgroundRow(view, r, bg));
  panel.appendChild(list);
  if (rows.length > 1) {
    const foot = el('div', 'agent-background-foot');
    const stopping = !!all && all.state === 'stopping';
    const btn = el('button', 'agent-status-btn agent-background-stop-all', stopping ? 'Stopping…' : 'Stop all');
    btn.type = 'button';
    btn.disabled = stopping;
    btn.setAttribute('aria-label', stopping ? 'Stopping all background work' : 'Stop all background work');
    btn.onclick = () => agentStopBackground(agentView, null);
    foot.appendChild(btn);
    panel.appendChild(foot);
  }
}

function agentBackgroundRow(view, r, bg) {
  const kind = agentTaskKind(r.kind);
  const li = el('li', 'agent-background-task kind-' + (AGENT_TASK_KINDS[r.kind] ? r.kind : 'other')
    + (r.from ? ' child' : ''));
  li.dataset.taskId = r.id;
  const glyph = typeof icon === 'function' ? icon(kind.icon, 14) : el('span');
  glyph.classList.add('agent-background-kind');
  glyph.setAttribute('role', 'img');
  glyph.setAttribute('aria-label', kind.name);
  glyph.title = kind.name;
  li.appendChild(glyph);
  const main = el('span', 'agent-background-main');
  if (r.link) {
    const open = el('button', 'agent-background-open', r.title);
    open.type = 'button';
    open.title = r.kind === 'subagent' ? 'Open its thread' : 'Show the call that started it';
    open.onclick = () => agentOpenTaskCard(agentView, r.id);
    main.appendChild(open);
  } else {
    main.appendChild(el('span', 'agent-background-name', r.title));
  }
  const meta = [r.progress, r.from ? 'from ' + r.from : null].filter(Boolean).join(' · ');
  if (meta) main.appendChild(el('span', 'agent-background-detail', meta));
  if (r.stop && r.stop.state === 'error') main.appendChild(el('span', 'agent-background-error', r.stop.text));
  li.appendChild(main);
  if (r.since) {
    const t = el('span', 'agent-background-time agent-timer', '');
    t.dataset.since = r.since;
    li.appendChild(t);
  }
  const stopping = !!r.stop && r.stop.state === 'stopping';
  const btn = el('button', 'agent-status-btn agent-background-task-stop', stopping ? 'Stopping…' : 'Stop');
  btn.type = 'button';
  btn.disabled = stopping;
  btn.setAttribute('aria-label', (stopping ? 'Stopping ' : 'Stop ') + r.title);
  btn.onclick = () => agentStopBackground(agentView, r.id);
  li.appendChild(btn);
  return li;
}

// Brings the card that launched a task into view: a subagent opens its
// thread; a command or Monitor is shown where its call sits, its folds open.
// Does nothing for a task the view can't reach (Details draws no link then).
function agentOpenTaskCard(view, taskId) {
  if (!view) return;
  const task = view.tasks.get(taskId);
  if (!agentTaskReachable(view, task)) return;
  const itemId = task.item_id;
  view.backgroundOpen = false;
  if (task.kind === 'subagent') {
    agentOpenThread(itemId);
    return;
  }
  const item = view.items.get(itemId);
  const thread = item.parent_item_id || null;
  if (thread === view.thread) {
    view.focus = { thread, itemId };
    scheduleAgentRender();
  } else {
    agentOpenThread(thread, { itemId });
  }
  renderAgentStatus();
}

// ---------------------------------------------------------------------------
// A background command's card
// ---------------------------------------------------------------------------

// What Claude Code answers a Bash it sent to the background with, until its
// task ends.
const AGENT_BACKGROUND_LAUNCH = /^Command running in background with ID:/;

// The open session's task snapshot for a launching call, or null.
function agentTaskOfItem(itemId) {
  const view = typeof agentView !== 'undefined' ? agentView : null;
  if (!view || !view.tasks || !itemId) return null;
  let found = null;
  for (const t of view.tasks.values()) if (t && t.item_id === itemId) found = t;
  return found;
}

// A command call that went to the background, or null for any other:
// { live, status, since, ran, summary }. `status` is running, completed,
// failed, stopped, interrupted, or unknown (no task says how it ended).
// `summary` is how it ended (the task's, else the call's output once it isn't
// the launch placeholder). Its task says it went to the background
// (`is_backgrounded`), or the call's own data does as its harness's reader
// reads it (agent-tools.js): Claude's `run_in_background`, or a launch Claude
// Code answered while the command still runs. A Codex command streams its
// output as it runs, so only its task says. `harness` as for agentToolReader.
function agentBackgroundCommand(item, harness) {
  if (!item || item.kind !== 'tool_call' || item.status === 'cancelled') return null;
  if (agentTypedToolKind(item, harness) !== 'command') return null;
  const task = agentTaskOfItem(item.item_id);
  const open = AGENT_OPEN_ITEM.has(item.status);
  const out = typeof item.output_text === 'string' ? item.output_text : '';
  if (!(task && task.is_backgrounded) && !agentToolReader(harness).backgroundLaunch(item)) return null;
  const taskEnded = !!task && !!task.status && task.status !== 'running';
  const live = open && !taskEnded;
  if (live) {
    return { live, status: 'running', since: (task && task.started_at) || item.started_at || null, ran: '', summary: null };
  }
  if (!task) {
    // No task for it: a turn read back from a terminal transcript
    // (crow#1686), or a runner older than crow#1695. The call then tells only
    // how its launch went. One that failed or was interrupted keeps its own
    // row, which says so. One that completed with the launch placeholder only
    // started: how the command ended isn't known, so the card names no
    // outcome and no time. Its own output, if any, says how it ended, but not
    // how long it ran.
    if (item.status === 'failed' || item.status === 'interrupted') return null;
    if (!out || AGENT_BACKGROUND_LAUNCH.test(out)) {
      return { live, status: 'unknown', since: null, ran: '', summary: null };
    }
    return { live, status: agentToolState(item) === 'failed' ? 'failed' : 'completed', since: null, ran: '', summary: out };
  }
  const state = agentToolState(item);
  const status = taskEnded ? task.status
    : state === 'stopped' ? 'stopped' : state === 'failed' ? 'failed' : 'completed';
  const start = agentTime(task.started_at || item.started_at);
  const end = agentTime(task.ended_at || item.completed_at);
  const ran = start != null && end != null && end >= start ? agentFormatDuration(end - start) : '';
  const summary = (typeof task.summary === 'string' && task.summary.trim()) ? task.summary
    : (out && !AGENT_BACKGROUND_LAUNCH.test(out) ? out : null);
  return { live, status, since: null, ran, summary };
}

const AGENT_BACKGROUND_END = {
  completed: 'Completed', failed: 'Failed', stopped: 'Stopped', interrupted: 'Interrupted',
};

// The card's chip: "Running in background 1m 02s", then how it ended and
// how long it ran ("Completed · 1m 32s"), or "Started in background" when
// that isn't known.
function agentBackgroundCommandChip(bg) {
  if (bg.status === 'unknown') return el('span', 'agent-chip agent-chip-background', 'Started in background');
  if (bg.live) {
    const chip = el('span', 'agent-chip agent-chip-running agent-chip-background', 'Running in background');
    if (bg.since) {
      chip.appendChild(document.createTextNode(' '));
      const t = el('span', 'agent-timer', agentFormatDuration(Date.now() - (agentTime(bg.since) || Date.now())));
      t.dataset.since = bg.since;
      chip.appendChild(t);
    }
    return chip;
  }
  const label = AGENT_BACKGROUND_END[bg.status] || 'Ended';
  const cls = bg.status === 'failed' ? 'failed' : bg.status === 'completed' ? 'completed' : 'stopped';
  return el('span', 'agent-chip agent-chip-' + cls + ' agent-chip-background', label + (bg.ran ? ' · ' + bg.ran : ''));
}

// The card's body below its command: a note while it runs, then its summary.
function agentBackgroundCommandBody(bg, ctx) {
  if (bg.live) {
    return el('div', 'agent-call-note', 'Running in background. Crow shows how it ends when it finishes.');
  }
  if (bg.summary) {
    return agentOutputNode(bg.summary, ctx, { error: bg.status === 'failed', part: 'summary' });
  }
  if (bg.status === 'unknown') {
    return el('div', 'agent-call-note', 'Started in background. Crow has no record of how it ended.');
  }
  return el('div', 'agent-call-note', (AGENT_BACKGROUND_END[bg.status] || 'Ended') + ' in background');
}

// ---------------------------------------------------------------------------
// A turn the agent began because a task ended
// ---------------------------------------------------------------------------

const AGENT_WAKE_END = { completed: 'finished', failed: 'failed', stopped: 'stopped', interrupted: 'ended' };

// The wake's label as parts: strings, and { code } for a program name.
// "Woke when `make` finished", "Woke when Survey the open PRs stopped".
function agentWakeParts(task, byId) {
  if (!task) return ['Woke when background work finished'];
  const item = task.item_id && byId ? byId.get(task.item_id) || null : null;
  let name = null;
  let code = false;
  if (task.kind === 'shell' && item) {
    const program = agentProgramName(agentInput(item).command);
    if (program) { name = program; code = true; }
  } else if (task.kind === 'subagent' && item && agentLaunchesSubagent(item)) {
    name = agentSubagentTitle(item);
  } else if (agentTaskReportedProgress(task)) {
    // Its launch isn't loaded and its description is its last progress.
    name = 'an earlier subagent';
  }
  if (!name) name = (task.description || '').trim() || agentTaskKind(task.kind).one;
  const end = AGENT_WAKE_END[task.status];
  // A Monitor wakes the agent on each event while it still runs.
  if (!end) return task.kind === 'monitor' ? ['Woke on an event from ', name] : ['Woke on ', code ? { code: name } : name];
  return ['Woke when ', code ? { code: name } : name, ' ' + end];
}

// The row that labels a wake turn, or null for any other turn. `model` is the
// timeline's (its `tasks`); `byId` indexes the items.
function agentWakeRow(turnId, turn, model, byId) {
  const cause = turn && turn.cause;
  if (!cause || cause.kind !== 'task_notification' || turn.user_item_id) return null;
  const tasks = model && model.tasks;
  const task = cause.task_id && tasks && typeof tasks.get === 'function' ? tasks.get(cause.task_id) || null : null;
  return { type: 'wake', key: 'wake:' + turnId, parts: agentWakeParts(task, byId) };
}

AGENT_LAYOUT_ROWS.add('wake');
agentRowSigs.wake = (row) => JSON.stringify(row.parts);
agentRowRenderers.wake = (row) => {
  const node = el('div', 'agent-wake');
  const mark = el('span', 'agent-wake-mark', '↻');
  mark.setAttribute('aria-hidden', 'true');
  node.appendChild(mark);
  const text = el('span', 'agent-wake-text');
  for (const part of row.parts) {
    if (typeof part === 'string') text.appendChild(document.createTextNode(part));
    else if (part && part.code !== undefined) text.appendChild(el('code', 'agent-wake-code', String(part.code)));
  }
  node.appendChild(text);
  return node;
};
