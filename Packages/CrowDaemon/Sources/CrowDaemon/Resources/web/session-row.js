'use strict';
// Crow web UI — Session row + activity indicator. Extracted from sidebar.js (CROW-1238).

// Sidebar status/activity indicator, mirroring the desktop: for active
// sessions the dot is driven by hook activity (working / needs-attention /
// finished) and what the session needs you for; otherwise by session status.
function activityIndicator(s) {
  // A review that ended without a verdict (crow#1921). Crow completed it, so
  // the status alone would read as done.
  if (s.review_failure) return { color: 'var(--red)' };
  // Its review waits on the operator (crow#1919), in review as in Active.
  if (reviewPromptStopped(s)) return { color: 'var(--orange)', pulse: true };
  // Its approved PR waits on the operator (crow#1977). What the agent itself
  // asks or does comes first: both can be true at once.
  if (mergeAsked(s) && !attentionOf(s) && !openRequest(s) && !readsWorking(s, Date.now())) {
    return { color: 'var(--orange)', pulse: true };
  }
  if (isTerminal(s)) {
    return { color: STATUS_COLOR[s.status] || 'var(--text-muted)' };
  }
  // The agent exited and its pane is back at a shell (CROW-1540): nothing
  // runs until it is relaunched, whatever the last hook said.
  if (agentExited(s)) {
    return { color: 'var(--red)', label: 'Agent exited' };
  }
  const attention = attentionOf(s);
  if (attention) {
    return { color: 'var(--orange)', pulse: true, label: attention === 'question' ? 'Question' : 'Permission' };
  }
  // At its usage limit (CROW-1541): the agent can't take input until it
  // resets, so say that instead of Done/Waiting.
  if (s.usage_limit) {
    return { color: 'var(--red)', label: usageLimitLabel(s.usage_limit) };
  }
  // The one test for Working (sidebar.js, crow#1979). An SDK session with only
  // a background command or Monitor left running draws as an idle one.
  if (readsWorking(s, Date.now())) return { color: 'var(--green)', pulse: true, label: 'Working' };
  if (hasNeed(s, 'run_failed')) return { color: 'var(--red)', label: 'Failed' };
  // Anything else its PR needs you for (a blocked merge, a stuck rebase).
  if (needsYou(s)) return { color: 'var(--orange)', pulse: true };
  switch (s.activity) {
    // At rest with nothing asked: it was interrupted, say.
    case 'waiting': return { color: 'var(--text-secondary)', label: 'Waiting' };
    // Not "Done": that is where finished sessions are (crow#1987).
    case 'done': return { color: 'var(--accent)', label: 'Finished' };
    default: return { color: s.status === 'inReview' ? STATUS_COLOR.inReview : 'var(--green)' };
  }
}

// Crow prompted the agent twice about a "changes requested" review, no commit
// followed, and it stopped (crow#1919). The states that say why the agent can't
// act come first.
function reviewPromptStopped(s) {
  return !!s.review_prompt_stop && !attentionOf(s) && !openRequest(s) && !s.usage_limit && !agentExited(s);
}

// `agent_state` from `list-sessions` (CROW-1475) says the session's agent is
// gone: its pane fell back to a shell, or a relaunch never came up (CROW-1540).
// Not shown for completed/archived sessions, whose panes are expected to idle.
// An SDK session whose idle runner crowd parked (crow#1818) reads `idle`.
function agentExited(s) {
  return s.agent_state === 'exited' && s.status !== 'completed' && s.status !== 'archived';
}

// `Usage limit until 6:06 PM` from `list-sessions` `usage_limit` (CROW-1541).
// The date is added when the reset isn't today; with no reset time Crow
// couldn't read one, so it says only `Usage limit`.
function usageLimitLabel(limit, now) {
  if (!limit) return '';
  const at = limit.resets_at ? new Date(limit.resets_at) : null;
  if (!at || isNaN(at.getTime())) return 'Usage limit';
  const today = now || new Date();
  const time = at.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  const sameDay = at.toDateString() === today.toDateString();
  return 'Usage limit until ' + (sameDay
    ? time
    : at.toLocaleDateString([], { month: 'short', day: 'numeric' }) + ' ' + time);
}

// ---------------------------------------------------------------------------
// SDK session status pill (#1627)
// ---------------------------------------------------------------------------

// Open SDK-runtime sessions draw their state as one pill, in review ones too.
// Every other row, terminal sessions included, keeps `activityIndicator`.
function usesSdkPill(s) {
  return s.agent_runtime === 'sdk' && !isTerminal(s);
}

// The pill for an open SDK session, from #1621's `list-sessions` fields, or
// null for an idle row (plain green dot, no pill). The first match wins: an
// approval, a question, Working, then the red states (agent exited, usage
// limit, failed run), then Unread. Working is the Working section's own test
// (sidebar.js readsWorking), so a turn that ended with only a background
// command or Monitor running isn't it: the row's "1 running" badge says what
// runs.
//
// crowd already holds `working` for 2 s after a run ends, and publishes a
// pending request, an exited agent or a usage limit at once. The pill adds no
// hold of its own to that one, which would make the total 4 s; it follows the
// Working section's (sidebar.js trackWorkingHolds), which starts where crowd
// has none.
//
// `since` is the run's start for the Working timer: the elapsed text is not
// part of the row data (see tickSdkElapsed). `now` is for tests.
//
// The labels read as the sidebar's inbox does (crow#1819): any approval or
// question is **Needs you** (orange, the tooltip says which), a plan waiting
// for approval (`ExitPlanMode`, Grok Build's `exit_plan_mode`) is **Plan
// ready**, and an unseen completion is **Unread**.
function sdkStatusPill(s, now) {
  // An exited agent can't take an answer, so a request it left open is stale,
  // as on terminal rows (CROW-1540).
  const exited = agentExited(s);
  const pending = !exited && openRequest(s);
  if (pending && pending.kind !== 'user_input') {
    if (pending.tool_name === 'ExitPlanMode' || pending.tool_name === 'exit_plan_mode') {
      return { kind: 'plan', label: 'Plan ready', color: 'var(--orange)', pulse: true,
        title: 'Needs you: the agent has a plan for you to approve' };
    }
    return {
      kind: 'approval', label: 'Needs you', color: 'var(--orange)', pulse: true,
      title: 'Needs you: approve ' + (pending.tool_name || 'a tool'),
    };
  }
  if (pending) {
    return { kind: 'question', label: 'Needs you', color: 'var(--orange)', pulse: true,
      title: 'Needs you: the agent asked you a question' };
  }
  if (readsWorking(s, now ? now.getTime() : Date.now())) {
    const since = s.working_since && !isNaN(Date.parse(s.working_since)) ? s.working_since : null;
    return { kind: 'working', label: 'Working', color: 'var(--green)', pulse: true, since,
      title: s.doing_now || 'Working' };
  }
  if (exited) {
    return { kind: 'exited', label: 'Agent exited', color: 'var(--red)',
      title: 'The agent is not running.\nCrow holds automated prompts until it is relaunched.' };
  }
  if (s.usage_limit) {
    return { kind: 'usage_limit', label: usageLimitLabel(s.usage_limit, now), color: 'var(--red)',
      title: (s.usage_limit.message || 'The agent hit its usage limit.')
        + '\nCrow holds automated prompts until it resets.' };
  }
  // `last_error_class` outlives an interrupted or cancelled run, so crowd says
  // whether the last one failed.
  if (hasNeed(s, 'run_failed')) {
    return { kind: 'failed', label: 'Failed', color: 'var(--red)',
      title: 'The last run failed' + (s.last_error_class ? ' (' + String(s.last_error_class).replace(/_/g, ' ') + ')' : '') };
  }
  // A finished turn with live child work is not done (crow#1830): while a
  // child is live, a parent whose own run ended waits on it, in place of
  // Unread or an idle row. Its unseen completion shows once the last child
  // finishes.
  const waiting = childrenWaitedOn(s).length;
  if (waiting > 0) return waitingOnChildrenPill(s, waiting);
  // The latest run completed after the session was last opened. Opening it
  // (`mark-session-visited`) clears the flag on the server.
  if (s.unseen_completion === true) {
    return { kind: 'completed', label: 'Unread', color: 'var(--accent)',
      title: 'Finished since you last opened it' };
  }
  return null;
}

// A terminal session's pill (crow#1819): **Needs you** from `attention` (a
// permission prompt or a question; the tooltip says which), else **Working**
// from `activity`, timed from the last prompt when crowd has one. Null
// otherwise: an exited agent, a usage limit, Waiting and Done keep the row's
// badges and dot as before.
function terminalStatusPill(s) {
  if (agentExited(s)) return null;
  const attention = attentionOf(s);
  if (attention) {
    const question = attention === 'question';
    return {
      kind: question ? 'question' : 'approval', label: 'Needs you', color: 'var(--orange)', pulse: true,
      title: question ? 'Needs you: the agent asked you a question'
        : 'Needs you: the agent is waiting for your permission',
    };
  }
  if (s.usage_limit) return null;
  if (readsWorking(s, Date.now())) {
    const since = s.last_prompt_at && !isNaN(Date.parse(s.last_prompt_at)) ? s.last_prompt_at : null;
    return { kind: 'working', label: 'Working', color: 'var(--green)', pulse: true, since, title: 'Working' };
  }
  return null;
}

// Open terminal work, job and review rows draw `terminalStatusPill`. A Manager
// keeps its dot alone, as it keeps no activity badge, unless it asks something:
// under Needs you it says what for.
function usesTerminalPill(s) {
  return s.agent_runtime !== 'sdk' && !isTerminal(s) && (s.kind !== 'manager' || !!attentionOf(s));
}

// ---------------------------------------------------------------------------
// A parent's children (crow#1830)
// ---------------------------------------------------------------------------
// A parent's `list-sessions` row carries `children`, oldest first: each session
// it started, with its id, name, status, `pill` (the kind its own row's pill
// is, or null) and `pr` (its PR link and the state its own badge draws, or
// null). The row and the session header draw one chip per child after the
// parent's own PR badge, and an SDK parent whose own run ended reads Waiting on
// N while any child is live (sdkStatusPill).

// Chips drawn before the rest fold into "+N".
const CHILD_CHIP_LIMIT = 4;

function sessionChildren(s) {
  return s && Array.isArray(s.children) ? s.children.filter((c) => c && typeof c.id === 'string') : [];
}

// Not completed and not archived: crowd's `ChildSpawn.isLive`.
function childIsLive(c) {
  return c.status !== 'completed' && c.status !== 'archived';
}

// The children `s` waits on: crowd's `SessionChildren.holdsParent`, which its
// completion hold counts by. Not a Manager, which nothing completes but you.
function childrenWaitedOn(s) {
  return sessionChildren(s).filter((c) => childIsLive(c) && c.kind !== 'manager');
}

// The Waiting on N pill an SDK parent draws now, or null: its own run ended,
// and nothing of its own (a request, an exited agent, a usage limit, a failed
// run) comes first.
function waitingOnChildrenPillOf(s) {
  if (!s || s.agent_runtime !== 'sdk') return null;
  if (isTerminal(s)) return null;
  const pill = sdkStatusPill(s);
  return pill && pill.kind === 'waiting_children' ? pill : null;
}

// The pill a child's `pill` kind names, labeled and colored as its own row's
// (sdkStatusPill), or null.
function childPillView(kind) {
  switch (kind) {
    case 'approval':
    case 'question': return { label: 'Needs you', color: 'var(--orange)', pulse: true };
    case 'working': return { label: 'Working', color: 'var(--green)', pulse: true };
    case 'exited': return { label: 'Agent exited', color: 'var(--red)' };
    case 'usage_limit': return { label: 'Usage limit', color: 'var(--red)' };
    case 'failed': return { label: 'Failed', color: 'var(--red)' };
    // The child waits on children of its own.
    case 'waiting_children': return { label: 'Waiting on children', color: 'var(--text-secondary)' };
    case 'completed': return { label: 'Unread', color: 'var(--accent)' };
    default: return null;
  }
}

// A child's status in words, for one with no pill.
const CHILD_STATUS_LABEL = {
  active: 'Idle', paused: 'Later', inReview: 'In review', completed: 'Completed', archived: 'Archived',
};

function childStateLabel(c) {
  const pill = childPillView(c.pill);
  return pill ? pill.label : (CHILD_STATUS_LABEL[c.status] || c.status || '');
}

// A child's `pr` in the shape the badge helpers read (`list-sessions-live`'s
// `pr`), or null before Crow has read the PR.
function childPrStatus(pr) {
  if (!pr || !pr.state) return null;
  return {
    has_pr: true, is_open: pr.state === 'open', is_merged: pr.state === 'merged',
    checks: pr.checks, review: pr.review, merge: pr.merge,
    ready_to_merge: pr.ready_to_merge === true, has_blockers: pr.has_blockers === true,
    failed_checks: Array.isArray(pr.failed_checks) ? pr.failed_checks : [],
  };
}

// What one child's chip draws, as data, so a row's signature can hold it. A
// child with a PR: the PR's label, colored and glyphed as the child's own
// badge. One with none yet: a plain chip with its pill.
function childChipView(c) {
  const state = childStateLabel(c);
  if (c.pr && c.pr.label) {
    const pr = childPrStatus(c.pr);
    // With the CI chip its own row has (crow#2007).
    const parts = prBadgeParts(pr, null, false, null, liveFor(c.id).ci_full);
    const desc = [c.pr.label]
      .concat(c.pr.state === 'closed' ? ['Closed'] : [], parts.map((p) => p.a11yLabel || p.label))
      .join(', ');
    return {
      id: c.id, pr: true, text: c.pr.label, color: prBadgeColor(pr),
      parts: parts.map((p) => [p.icon || null, p.glyph, p.color]),
      title: c.name + '\n' + desc + (state ? '\n' + state : ''),
    };
  }
  const pill = childPillView(c.pill);
  return {
    id: c.id, pr: false, text: pill ? pill.label : (childIsLive(c) ? 'No PR yet' : state),
    color: pill ? pill.color : 'var(--text-secondary)', pulse: !!(pill && pill.pulse),
    title: c.name + '\nNo PR yet' + (state ? ' · ' + state : ''),
  };
}

// The children a sidebar row draws no chip for: the ones with a row of their own
// right below it (crow#1987), so a child shows once. The session header, which
// has no rows under it, keeps every chip.
function childrenBelowRow(s) {
  if (!sessionChildren(s).length) return null;
  const roots = nestedRoots(sessions);
  return new Set(sessionChildren(s).filter((c) => roots.get(c.id) === s.id).map((c) => c.id));
}

// A row's chips as data: the first CHILD_CHIP_LIMIT children's, and the rest
// as [id, name, state] for "+N". Null with no children. `below` holds the ones
// to leave out.
function childChipsView(s, below) {
  const kids = sessionChildren(s).filter((c) => !(below && below.has(c.id)));
  if (!kids.length) return null;
  return {
    shown: kids.slice(0, CHILD_CHIP_LIMIT).map(childChipView),
    rest: kids.slice(CHILD_CHIP_LIMIT).map((c) => [c.id, c.name, childStateLabel(c)]),
  };
}

// The chips for `s`, or null: one per child, then "+N" for the rest. A chip
// opens its child; "+N" lists the rest in a menu. A row node outlives the
// payload it was built from (updateSessionRow), so the click reads the ids
// off the node it lands on, never the session it was built with.
function childChips(s, below) {
  const view = childChipsView(s, below);
  if (!view) return null;
  const wrap = el('span', 'child-chips');
  for (const v of view.shown) wrap.appendChild(childChip(v));
  if (view.rest.length) {
    const more = el('button', 'child-chips-more', '+' + view.rest.length);
    more.type = 'button';
    more.dataset.parentId = s.id;
    more.dataset.childIds = JSON.stringify(view.rest.map((r) => r[0]));
    const list = view.rest.map((r) => r[1] + (r[2] ? ' (' + r[2] + ')' : '')).join(', ');
    more.title = view.rest.length + ' more: ' + list;
    more.setAttribute('aria-label', view.rest.length + ' more child sessions: ' + list);
    more.onclick = onChildChipClick;
    wrap.appendChild(more);
  }
  return wrap;
}

function childChip(v) {
  const chip = el('button', 'child-chip ' + (v.pr ? 'child-chip-pr' : 'child-chip-plain')
    + (v.pulse ? ' pulse' : ''));
  chip.type = 'button';
  chip.dataset.childId = v.id;
  chip.style.color = v.color;
  if (v.pr) {
    chip.style.borderColor = v.color;
    chip.appendChild(el('span', 'child-chip-label', v.text));
    for (const [name, glyph, color] of v.parts) {
      const ico = name ? icon(name, 10) : el('span', 'pr-ico', glyph);
      ico.style.color = color;
      chip.appendChild(ico);
    }
  } else {
    chip.appendChild(el('span', 'sdk-pill-dot'));
    chip.appendChild(el('span', 'child-chip-label', v.text));
  }
  chip.title = v.title;
  chip.setAttribute('aria-label', 'Open ' + v.title.replace(/\n/g, ', '));
  chip.onclick = onChildChipClick;
  return chip;
}

// One handler for every chip and "+N", so a node the row keeps across polls
// does what it now shows. In the sidebar's select mode the click is the
// row's: it ticks the parent.
function onChildChipClick(e) {
  const node = e.currentTarget;
  if (selectionMode && node.closest('.session-row')) return;
  e.stopPropagation();
  if (node.dataset.childId) { selectSession(node.dataset.childId); return; }
  if (node.dataset.parentId) showChildrenMenu(node);
}

// "+N": the children past the chips, each opening its child.
function showChildrenMenu(anchor) {
  const parent = latestSession({ id: anchor.dataset.parentId });
  const ids = JSON.parse(anchor.dataset.childIds || '[]');
  const rest = sessionChildren(parent).filter((c) => ids.includes(c.id));
  if (!rest.length) return;
  closeContextMenu();
  const menu = el('div', 'ctx-menu child-chips-menu');
  for (const c of rest) {
    const state = childStateLabel(c);
    const item = el('div', 'ctx-item', c.name + (c.pr && c.pr.label ? ' · ' + c.pr.label : '')
      + (state ? ' · ' + state : ''));
    item.onclick = (ev) => { ev.stopPropagation(); closeContextMenu(); selectSession(c.id); };
    menu.appendChild(item);
  }
  const r = anchor.getBoundingClientRect();
  placeContextMenu(menu, r.left, r.bottom + 2);
}

// The Waiting on N pill: the children it waits on, each with its state, in the
// tooltip. A live child whose last run finished unseen reads "Run finished",
// not Completed: the session itself is still open.
function waitingOnChildrenPill(s, n) {
  const live = childrenWaitedOn(s);
  const lines = live.map((c) => c.name + ': '
    + (c.pill === 'completed' ? 'Run finished' : (childStateLabel(c) || c.status)));
  return {
    kind: 'waiting_children', label: 'Waiting on ' + n, color: 'var(--text-secondary)',
    title: 'Its run ended, and ' + (n === 1 ? '1 child session is' : n + ' child sessions are')
      + ' still going:\n' + lines.join('\n'),
  };
}

// `45s`, `1m 05s`, `2h 03m`: how long a run has been working.
function formatElapsed(ms) {
  const total = Math.max(0, Math.floor(ms / 1000));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const sec = total % 60;
  const pad = (n) => (n < 10 ? '0' : '') + n;
  if (h) return h + 'h ' + pad(m) + 'm';
  if (m) return m + 'm ' + pad(sec) + 's';
  return sec + 's';
}

function sdkPillNode(pill, now) {
  const node = el('span', 'badge sdk-pill' + (pill.pulse ? ' pulse' : ''));
  node.dataset.state = pill.kind;
  node.style.color = pill.color;
  if (pill.title) node.title = pill.title;
  node.appendChild(el('span', 'sdk-pill-dot'));
  const label = el('span', 'sdk-pill-label', pill.label);
  if (pill.since) {
    label.appendChild(document.createTextNode(' '));
    const elapsed = el('span', 'sdk-elapsed',
      formatElapsed((now ? now.getTime() : Date.now()) - Date.parse(pill.since)));
    elapsed.dataset.since = pill.since;
    label.appendChild(elapsed);
    startSdkElapsedTimer();
  }
  node.appendChild(label);
  return node;
}

// An SDK row's left accent and background tint, from its pill: the orange
// "needs you" accent and wash for either kind of request, as on terminal rows
// (the pill and dot tell the two apart), red for the red states, and the done
// green only while a completion is unseen.
function sdkRowTone(pill) {
  const kind = pill && pill.kind;
  if (kind === 'approval' || kind === 'question' || kind === 'plan') {
    return { accent: 'var(--orange)', wash: 'var(--attention-wash)' };
  }
  if (kind === 'completed') return { accent: 'var(--green)', wash: 'var(--bg-done)' };
  if (pill && pill.color === 'var(--red)') return { accent: 'var(--red)', wash: '' };
  return { accent: 'var(--border-subtle)', wash: '' };
}

// The bot badge: how many subagents the run has going.
function subagentBadge(count) {
  const text = count === 1 ? '1 subagent running' : count + ' subagents running';
  const b = el('span', 'badge subagent-badge');
  b.appendChild(icon('bot', 11));
  b.appendChild(el('span', 'subagent-count', String(count)));
  b.title = text;
  b.setAttribute('role', 'img');
  b.setAttribute('aria-label', text);
  return b;
}

// An SDK session's background work with no turn open (crow#1698): crowd's
// `background_tasks` that aren't another live task's own (a subagent's
// command), or [] while a turn is open, a request waits or the agent is gone.
// `agent_state` reads `idle` beside background work (crow#1696), and holds
// `working` for 2 s after a run ends.
function sdkBackgroundWork(s) {
  if (!s || s.agent_runtime !== 'sdk' || s.pending_request || agentExited(s)) return [];
  if (s.agent_state !== 'idle' && s.agent_state !== 'usage_limited') return [];
  const tasks = Array.isArray(s.background_tasks) ? s.background_tasks.filter((t) => t && t.task_id) : [];
  const ids = new Set(tasks.map((t) => t.task_id));
  return tasks.filter((t) => !t.parent_task_id || !ids.has(t.parent_task_id));
}

// "2 running", spelled out in its title: "Running in the background: 2
// subagents and 1 command". Never a command line: only the kinds.
function backgroundWorkBadge(tasks) {
  const what = typeof agentTaskCountPhrase === 'function' ? agentTaskCountPhrase(tasks)
    : tasks.length + (tasks.length === 1 ? ' task' : ' tasks');
  const b = el('span', 'badge background-badge');
  b.appendChild(el('span', 'background-badge-dot'));
  b.appendChild(el('span', 'background-badge-label', tasks.length + ' running'));
  b.title = 'Running in the background: ' + what;
  b.setAttribute('aria-label', tasks.length + ' running in the background: ' + what);
  return b;
}

// One 1-second ticker for every Working pill. It rewrites only the text of the
// `[data-since]` nodes, so the sidebar's signature doesn't change each second
// and no row is rebuilt. It runs while such a node is on the page and stops
// while the page is hidden. `setInterval` may return 0, hence `!== null`.
let sdkElapsedTimer = null;
function tickSdkElapsed(now) {
  const nodes = document.querySelectorAll('[data-since]');
  if (!nodes.length || document.hidden) { stopSdkElapsedTimer(); return; }
  const t = now != null ? now : Date.now();
  nodes.forEach((n) => {
    const since = Date.parse(n.dataset.since);
    if (!isNaN(since)) n.textContent = formatElapsed(t - since);
  });
}
function startSdkElapsedTimer() {
  if (sdkElapsedTimer !== null || document.hidden) return;
  sdkElapsedTimer = setInterval(() => tickSdkElapsed(), 1000);
}
function stopSdkElapsedTimer() {
  if (sdkElapsedTimer === null) return;
  clearInterval(sdkElapsedTimer);
  sdkElapsedTimer = null;
}
document.addEventListener('visibilitychange', () => {
  if (document.hidden) { stopSdkElapsedTimer(); return; }
  if (document.querySelector('[data-since]')) { tickSdkElapsed(); startSdkElapsedTimer(); }
});

// Context size for the sidebar (CROW-1493): `512k`, `1.2M`.
function formatContextTokens(n) {
  if (n >= 1000000) return (n / 1000000).toFixed(n >= 10000000 ? 0 : 1) + 'M';
  if (n >= 1000) return Math.round(n / 1000) + 'k';
  return String(n);
}

function formatIdle(seconds) {
  const m = Math.floor(seconds / 60);
  if (m < 60) return m + 'm';
  const h = Math.floor(m / 60);
  return h < 48 ? h + 'h ' + (m % 60) + 'm' : Math.floor(h / 24) + 'd';
}

// What the context badge draws: its text and its two classes, or null for no
// badge. The token count is rounded (`512k`), so a reply that adds a few
// hundred tokens leaves the row alone (crow#1858); the exact figure is in the
// tooltip, worked out on hover from the latest poll.
function contextBadgeView(s) {
  if (!uiConfig.debugMode) return null;
  const c = s.context;
  if (!c || (c.tokens == null && !c.compacted_at)) return null;
  const cold = !!(c.large && c.cache_expired === true);
  const text = c.tokens == null ? 'compacted' : formatContextTokens(c.tokens) + (cold ? ' · cold' : '');
  return { text, large: !!c.large, cold };
}

// The session's context size from `list-sessions` `context` (CROW-1493), or
// null when the transcript gave none. Amber once it's past the large threshold
// (`contextCompaction.minContextTokens`). A large context whose prompt cache has
// likely expired also reads "cold" in the text itself, not just the tooltip:
// the web UI is driven from a phone, where there is no hover. A debug-mode
// feature (CROW-1515): null unless debug mode is on (Settings → About).
function contextBadge(s) {
  const view = contextBadgeView(s);
  if (!view) return null;
  const b = el('span', 'ctx-badge' + (view.large ? ' ctx-large' : '') + (view.cold ? ' ctx-cold' : ''), view.text);
  const label = () => {
    const c = latestSession(s).context || s.context;
    const lines = contextBadgeLines(c, Date.now());
    b.title = lines.join('\n');
    b.setAttribute('aria-label', lines.join(' '));
  };
  label();
  // The row can be minutes old: its signature leaves out the exact tokens,
  // `last_request_at` and `idle_seconds` (crow#1799, crow#1858), so the
  // tooltip is worked out again on read, from the latest poll.
  b.addEventListener('pointerenter', label);
  b.addEventListener('focus', label);
  return b;
}

// The PR rounds badge's text (crow#1911): `R3 · F2`, three review rounds Crow
// started and two verdicts it prompted the work session to fix. Null for no
// badge: debug mode off, or neither count recorded. A count that isn't recorded
// is left out. Turns are only in the tooltip, never here: this text is what the
// row's signature holds, and turns move while an agent works (crow#1858).
function roundsBadgeText(s) {
  if (!uiConfig.debugMode) return null;
  const r = liveFor(s.id).pr_rounds;
  if (!r) return null;
  const parts = [];
  if (r.review_rounds != null) parts.push('R' + r.review_rounds);
  if (r.fix_rounds != null) parts.push('F' + r.fix_rounds);
  return parts.length ? parts.join(' · ') : null;
}

function roundsBadgeLines(r) {
  const n = (v) => (v == null ? 'not recorded' : v.toLocaleString());
  return [
    'Review rounds Crow started on this PR: ' + n(r.review_rounds),
    'Fix rounds (failed reviews the work session was prompted to fix): ' + n(r.fix_rounds),
    'Agent turns, review sessions: ' + n(r.review_turns),
    'Agent turns, work sessions: ' + n(r.work_turns),
  ];
}

// How many rounds the row's PR took, a debug-mode feature like contextBadge.
function roundsBadge(s) {
  const text = roundsBadgeText(s);
  if (!text) return null;
  const b = el('span', 'ctx-badge rounds-badge', text);
  const label = () => {
    const lines = roundsBadgeLines(liveFor(s.id).pr_rounds || {});
    b.title = lines.join('\n');
    b.setAttribute('aria-label', lines.join('. '));
  };
  label();
  // Turns move without redrawing the row, so read them again on hover.
  b.addEventListener('pointerenter', label);
  b.addEventListener('focus', label);
  return b;
}

// Seconds since the session's last model call, as of `now` (crow#1799). Taken
// from `last_request_at` rather than the payload's `idle_seconds`: that one
// changes on every `list-sessions` call, so the sidebar signature drops it,
// and a row built from an older payload would show a stale figure. Falls back
// to `idle_seconds` when there's no timestamp to read.
function contextIdleSeconds(c, now) {
  const at = c.last_request_at ? Date.parse(c.last_request_at) : NaN;
  if (!Number.isNaN(at)) return Math.max(0, (now - at) / 1000);
  return c.idle_seconds != null ? c.idle_seconds : null;
}

function contextBadgeLines(c, now) {
  const lines = [];
  if (c.tokens != null) {
    lines.push('Context: ' + c.tokens.toLocaleString() + ' tokens'
      + (c.max_tokens ? ' of ' + c.max_tokens.toLocaleString() : ''));
  }
  if (c.compacted_at) lines.push('Compacted, nothing sent since.');
  const idle = contextIdleSeconds(c, now);
  if (idle != null) lines.push('Last model call ' + formatIdle(idle) + ' ago.');
  if (c.cache_expired === true) {
    lines.push('Prompt cache likely expired: the next message re-writes the whole context instead of reading it.');
  } else if (c.cache_expired === false && c.cache_ttl_seconds && idle != null) {
    lines.push('Prompt cache warm for about ' + formatIdle(Math.max(0, c.cache_ttl_seconds - idle)) + ' more.');
  }
  return lines;
}

// The session as the latest poll has it. A row node outlives the payload it
// was built from (crow#1858: renderSidebar keeps a row whose signature didn't
// change), so a handler on it reads this rather than the `s` it closed over.
function latestSession(s) {
  const list = typeof sessions !== 'undefined' && Array.isArray(sessions) ? sessions : [];
  return list.find((x) => x.id === s.id) || s;
}

// A row's pill and dot: an open SDK session draws its pill (#1627); an open
// terminal row draws one while it needs you or works (crow#1819); every other
// row keeps activityIndicator.
function sessionRowPill(s) {
  const sdk = usesSdkPill(s);
  const termPill = !sdk && usesTerminalPill(s) ? terminalStatusPill(s) : null;
  const pill = sdk ? sdkStatusPill(s) : termPill;
  // What waits on you colors the dot of every row, an SDK row's included,
  // whatever its pill says (a stopped review, crow#1919; an approved PR,
  // crow#1977; a blocked merge), unless the agent works or says more itself.
  const said = pill && ['working', 'approval', 'question', 'plan', 'exited', 'failed'].includes(pill.kind);
  const ind = !said && needsYou(s) ? activityIndicator(s)
    : sdk ? (pill || { color: s.status === 'inReview' ? STATUS_COLOR.inReview : 'var(--green)' })
    : (termPill || activityIndicator(s));
  return { sdk, termPill, pill, ind };
}

// Everything sessionRow draws for `s`, and nothing it doesn't (crow#1858).
// renderSidebar updates a row only when this changes, so it is a whitelist:
// `list-sessions` rows carry fields that move on every poll while an agent
// works (`doing_now`, `context.tokens` and `last_request_at`, `usage`,
// `agent_runner.live_tasks`, `recording` detail text, `inbox_at`…), and naming
// one here draws the row again on that beat.
//
// Left out on purpose:
//   - the pill's tooltip (`doing_now` for a working SDK row), which
//     patchSessionRow sets on the kept node instead;
//   - the context badge's exact tokens and idle time: only its rounded text
//     is drawn, and only in debug mode (contextBadgeView); the tooltip reads
//     the latest poll on hover;
//   - the PR's agent turns: only the rounds badge's tooltip has them, read on
//     hover (roundsBadgeText);
//   - `recording` outside debug mode, and its detail text unless the row is
//     expanded (recordingRowView);
//   - the Working timer's text, which tickSdkElapsed rewrites in place.
function sessionRowSignature(s) {
  const live = liveFor(s.id);
  const { sdk, termPill, pill, ind } = sessionRowPill(s);
  const prLink = (s.links || []).find((l) => l.type === 'pr') || live.pr_link;
  const background = sdk ? sdkBackgroundWork(s) : [];
  const subagents = sdk && !agentExited(s) && !background.length ? Number(s.running_subagents) || 0 : 0;
  const pr = openRequest(s);
  return JSON.stringify([
    s.id, s.name, s.agent_kind, s.status, s.kind, s.activity, attentionOf(s),
    s.usage_limit || null, s.agent_state || null, s.agent_runtime || null,
    pr ? [pr.kind, pr.tool_name || null] : null,
    s.last_error_class || null, s.unseen_completion === true,
    reviewPromptStopped(s) ? s.review_prompt_stop.message : null,
    pill ? [pill.kind, pill.label, pill.color, !!pill.pulse, pill.since || null] : null,
    termPill ? 1 : 0, [ind.color, !!ind.pulse, ind.label || null],
    !!s.locked, isPrimaryManager(s), !!live.remote_control_active,
    uiConfig.hideSessionDetails ? null : [s.ticket_title || null, s.repo || null, s.branch || null, s.labels || null],
    s.ticket_badge || null, s.ticket_state || null,
    s.manager_workspace_id || null, s.manager_workspace_name || null,
    !!s.is_explore, s.org_goal || null,
    prLink ? [prLink.label || 'PR',
      prBadgeView(live.pr, live.auto_merge_state, s.auto_merge, live.auto_rebase_state, live.ci_full)] : null,
    // The merge setting's word, and the question it asks (crow#1977).
    mergeSettingRowView(s), s.merge_ask ? s.merge_ask.message : null,
    // The children's chips (crow#1830).
    childChipsView(s, childrenBelowRow(s)),
    background.length
      ? [background.length, typeof agentTaskCountPhrase === 'function' ? agentTaskCountPhrase(background) : null]
      : 0,
    subagents,
    recordingRowView(s), contextBadgeView(s), roundsBadgeText(s),
    selectionMode, selectionMode && selectedSessionIDs.has(s.id), !selectionMode && s.id === selectedId,
    !!uiConfig.hideSessionDetails, !!uiConfig.debugMode,
    // The snooze's wake time (its text moves with the day) and the Woke pill
    // (crow#1828).
    snoozeBadgeView(s), snoozeWokeView(s),
    // What it needs you for, and the line about its PR (crow#1987).
    needsYou(s), needBadgesView(s, pill), reviewLineText(s),
  ]);
}

// What a row's click handlers and leading controls depend on. A row whose shape
// is unchanged is updated in place (updateSessionRow); another shape is a new
// node.
function sessionRowShape(drag) {
  return (selectionMode ? 'select' : 'open') + (drag ? '|drag' : '');
}

// Draw a changed session into the row it already has (crow#1898): the row, and
// every part of it that still shows, keeps its node, so a pulsing dot keeps its
// phase when only a badge changed. The handlers stay the ones the row was built
// with, so in sessionRow they go by the session's id and `latestSession`.
function updateSessionRow(row, fresh) {
  return domMorph(row, fresh);
}

// Bring a kept row node up to date with what its signature leaves out: the
// pill's tooltip, which is `doing_now` on a working SDK row (crow#1858).
function patchSessionRow(row, s) {
  const node = row.querySelector('.sdk-pill');
  if (!node) return;
  const { pill } = sessionRowPill(s);
  const title = (pill && pill.title) || '';
  if (node.title !== title) node.title = title;
}

const ROW_KIND_ICON = {
  job: { icon: 'clock', label: 'Scheduled job' },
  review: { icon: 'eye', label: 'Review' },
};

function sessionRow(s) {
  const multiSel = selectionMode && selectedSessionIDs.has(s.id);
  const row = el('div', 'session-row status-accent'
    + (!selectionMode && s.id === selectedId ? ' selected' : '')
    + (selectionMode ? ' selecting' : '')
    + (multiSel ? ' multi-selected' : ''));
  row.dataset.sessionId = s.id;
  row.onclick = selectionMode ? (() => toggleSelect(s.id)) : (() => selectSession(s.id));
  row.oncontextmenu = (e) => showSessionMenu(e, latestSession(s));
  // Touch devices have no right-click: a long-press opens the same menu at the
  // finger, the standard mobile equivalent (rename/delete were unreachable on
  // mobile otherwise — CROW-593).
  attachLongPress(row, (x, y) => {
    if (selectionMode) return;
    showSessionMenu({ preventDefault() {}, clientX: x, clientY: y }, latestSession(s));
  });
  // An open SDK session's row is drawn from its pill (#1627): the dot takes
  // the pill's color and pulse, and an idle one is a plain green dot. An open
  // terminal row gets a pill too while it needs you or works (crow#1819);
  // otherwise it keeps activityIndicator.
  const { sdk, termPill, pill, ind } = sessionRowPill(s);
  // Left accent hue: amber for attention (permission/question), green for done,
  // neutral otherwise (mirrors the desktop rowBackgroundColor logic).
  // A usage-limited session never reads as done (CROW-1541).
  // An exited agent (CROW-1540) never reads as done either.
  const exited = agentExited(s);
  // Nor does one whose pill still says Working, through the 2 s hold.
  const done = s.activity === 'done' && !s.usage_limit && !exited && !(termPill && termPill.kind === 'working');
  const asking = !!attentionOf(s);
  let accent = exited ? 'var(--red)' : asking ? 'var(--orange)'
    : (s.usage_limit ? 'var(--red)' : (done ? 'var(--green)' : 'var(--border-subtle)'));
  let wash = asking ? 'var(--attention-wash)' : (done ? 'var(--bg-done)' : '');
  if (sdk) ({ accent, wash } = sdkRowTone(pill));
  // Whatever else it needs you for (a failed run is red already).
  if (needsYou(s) && accent !== 'var(--red)') { accent = 'var(--orange)'; wash = 'var(--attention-wash)'; }
  row.style.borderLeftColor = accent;
  // Full-card background tint by state, matching the desktop rowBackgroundColor
  // (orange tint on attention, green tint when done). Left unset when the row is
  // selected (single or multi) so the selected background wins (CROW-593).
  if (!multiSel && !(s.id === selectedId && !selectionMode)) {
    row.style.background = wash;
  }

  // In multi-select mode a checkbox leads the row; the rest of the content is
  // wrapped so the checkbox sits left of the stacked body (#5 / CROW-593).
  let content = row;
  if (selectionMode) {
    const cb = el('input', 'row-check');
    cb.type = 'checkbox';
    cb.checked = multiSel;
    cb.onclick = (e) => { e.stopPropagation(); toggleSelect(s.id); };
    row.appendChild(cb);
    content = el('div', 'row-body');
    row.appendChild(content);
  }

  const top = el('div', 'row-top');
  const lead = el('div', 'row-lead');
  lead.appendChild(el('span', 'agent', AGENT_GLYPH[s.agent_kind] || '•'));
  // A job or a review is an icon, not a section (crow#1987).
  const kind = ROW_KIND_ICON[s.kind];
  if (kind) {
    const mark = el('span', 'kind-icon kind-' + s.kind);
    mark.title = kind.label;
    mark.setAttribute('role', 'img');
    mark.setAttribute('aria-label', kind.label);
    mark.appendChild(icon(kind.icon, 12));
    lead.appendChild(mark);
  }
  lead.appendChild(el('span', 'name', s.name));
  if (liveFor(s.id).remote_control_active) lead.appendChild(rcGlyph());
  top.appendChild(lead);

  const trail = el('div', 'row-trail');
  // Gateway + transcript-upload glyphs (debug mode, CROW-1423). Shown
  // regardless of hideSessionDetails: "is Corveil recording this?" is the
  // at-a-glance part.
  const rec = recordingGlyphs(s);
  if (rec) trail.appendChild(rec);
  const rounds = roundsBadge(s);
  if (rounds) trail.appendChild(rounds);
  // Context size (CROW-1493). On the top line so a Manager card stays one line.
  const ctxBadge = contextBadge(s);
  if (ctxBadge) trail.appendChild(ctxBadge);
  if (s.locked) trail.appendChild(el('span', 'lock', '🔒'));
  // The auto-merge ⛙ used to live here, untinted and structurally divorced from
  // the PR pill. It now lives IN the pill (see prAutoMergeGlyph), where a color
  // can distinguish "armed" from "Crow gave up" — two ⛙ marks on one row
  // meaning different things would be worse than the bug (#888, CROW-773).
  // Trailing glowing status dot.
  const dot = el('span', 'dot glow' + (ind.pulse ? ' pulse' : '') + (sdk || termPill ? ' sdk-dot' : ''));
  dot.style.background = ind.color;
  dot.style.color = ind.color; // drives the glow ring (box-shadow: currentColor)
  trail.appendChild(dot);
  top.appendChild(trail);
  content.appendChild(top);

  if (!uiConfig.hideSessionDetails) {
    if (s.ticket_title) content.appendChild(el('div', 'subtle', s.ticket_title));
    if (s.repo) content.appendChild(el('div', 'meta', s.repo + (s.branch ? ' · ' + s.branch : '')));
    // Ticket/review label pills — native `SessionRow` showed these below the
    // repo line, capped at 2, behind the same hideSessionDetails gate (CROW-773).
    if (s.labels && s.labels.length) content.appendChild(labelPills(s.labels, 2));
  }
  const review = reviewLineText(s);
  if (review) content.appendChild(el('div', 'meta row-review-line', review));
  const recDetail = recordingDetail(s);
  if (recDetail) content.appendChild(recDetail);

  const badges = el('div', 'row-badges');
  // Woke from its snooze, until it's opened; or, under Later, when it comes
  // back (crow#1828).
  const woke = snoozeWokeView(s);
  if (woke) badges.appendChild(snoozeWokeBadge(woke));
  const snoozed = snoozeBadgeView(s);
  if (snoozed) badges.appendChild(snoozeBadge(snoozed));
  // Ticket pill — purple once the linked issue is closed, mirroring the
  // merged-PR pill so the row shows issue state at a glance (#792).
  if (s.ticket_badge) {
    const tb = el('span', 'badge', s.ticket_badge);
    if (s.ticket_state === 'closed') {
      tb.classList.add('badge-closed');
      tb.title = 'Issue closed';
      tb.setAttribute('aria-label', s.ticket_badge + ', issue closed');
    }
    badges.appendChild(tb);
  }
  // Workspace an extra Manager was tagged with (CROW-1382). A removed
  // workspace still shows that the Manager is tagged.
  if (s.kind === 'manager' && s.manager_workspace_id) {
    const name = s.manager_workspace_name || 'removed workspace';
    const ws = el('span', 'badge workspace-badge', name);
    ws.title = 'Workspace: ' + name + ' — sets this Manager’s gateway and transcript upload';
    badges.appendChild(ws);
  } else if (s.kind === 'manager' && !isPrimaryManager(s)) {
    // An extra Manager from before every one needed a workspace (CROW-1386).
    // It keeps running as it was; tags can't be added later, so say so.
    const ws = el('span', 'badge workspace-badge workspace-badge-untagged', 'untagged');
    ws.title = 'No workspace — created before extra Managers required one. It uses the Manager gateway and ships no transcripts.';
    badges.appendChild(ws);
  }
  // Usage limit (CROW-1541) as text, not just the dot's color: the web UI is
  // driven from a phone, where there's no hover.
  // On an SDK row the pill says it when it is the row's state (#1627).
  const showsUsageLimit = !isTerminal(s) && !!s.usage_limit;
  if (showsUsageLimit && !(pill && pill.kind === 'usage_limit')) {
    const ul = el('span', 'badge usage-limit-badge', usageLimitLabel(s.usage_limit));
    ul.title = (s.usage_limit.message || 'The agent hit its usage limit.')
      + '\nCrow holds automated prompts until it resets.';
    badges.appendChild(ul);
  }
  // Agent exited (CROW-1540) as text too, for the same reason. A session in
  // review counts: auto-respond acts on those.
  if (agentExited(s) && !(pill && pill.kind === 'exited')) {
    const ex = el('span', 'badge agent-exited-badge', 'Agent exited');
    ex.title = 'The agent is not running: its terminal is back at a shell.'
      + '\nCrow holds automated prompts, and crow send refuses, until it is relaunched.';
    badges.appendChild(ex);
  }
  // The review ended without a verdict (crow#1921): its clone was deleted.
  if (s.review_failure) {
    const rf = el('span', 'badge review-failed-badge', 'Review failed');
    rf.title = s.review_failure + '.\nNo verdict was posted. Start the review again.';
    badges.appendChild(rf);
  }
  // Crow stopped prompting about its review (crow#1919).
  if (reviewPromptStopped(s)) {
    const rs = el('span', 'badge review-stopped-badge', 'Review needs you');
    rs.title = s.review_prompt_stop.message;
    badges.appendChild(rs);
  }
  for (const view of needBadgesView(s, pill)) badges.appendChild(needBadge(view));
  if (s.is_explore) {
    const exp = el('span', 'explore-badge', 'Exploring');
    exp.title = 'Exploration session — read/explain only, no build';
    badges.appendChild(exp);
  }
  // Light org-goal indicator (#723) — glyph only to keep the card compact; the
  // full goal text lives in the tooltip and the detail header.
  if (s.org_goal) {
    const g = el('span', 'badge goal-badge', '🎯');
    g.title = 'Goal: ' + s.org_goal;
    badges.appendChild(g);
  }
  // PR badge — shown whenever a PR link exists (stored, or live from the app
  // when it's only in memory); colored AND glyphed by live status when
  // available. The glyphs mirror the retired native `PRBadge` (CROW-773): a
  // color-only pill can't distinguish failing checks from changes-requested.
  const prLink = (s.links || []).find((l) => l.type === 'pr') || liveFor(s.id).pr_link;
  if (prLink) {
    const pr = liveFor(s.id).pr;
    const color = prBadgeColor(pr);
    const prb = el('span', 'pr-badge', prLink.label || 'PR');
    prb.style.color = color;
    prb.style.borderColor = color;
    const parts = prBadgeParts(pr, liveFor(s.id).auto_merge_state, s.auto_merge,
                               liveFor(s.id).auto_rebase_state, liveFor(s.id).ci_full);
    for (const part of parts) {
      const ico = part.icon ? icon(part.icon, 10) : el('span', 'pr-ico', part.glyph);
      ico.style.color = part.color;
      prb.appendChild(ico);
    }
    // Glyph + color must not be the only channel — mirrors native PRBadge's
    // `accessibilityDescription` ("#123, Checks pass, Approved").
    const desc = [prLink.label || 'PR', ...parts.map((p) => p.a11yLabel || p.label)].join(', ');
    // The auto-merge part carries a whole sentence — too long for the comma
    // list, but it IS the answer to "why is nothing happening?", so it gets its
    // own tooltip line and rides the aria-label rather than being sighted-only.
    const detail = parts.map((p) => p.detail).filter(Boolean).join(' ');
    prb.title = detail ? desc + '\n' + detail : desc;
    prb.setAttribute('aria-label', detail ? desc + '. ' + detail : desc);
    badges.appendChild(prb);
    const reviewing = pr && reviewingBadge(pr.reviewing_by);
    if (reviewing) badges.appendChild(reviewing);
  }
  // Who merges it (crow#1977), and the question an approved Ask me PR asks.
  const merge = mergeSettingRowView(s);
  if (merge) {
    badges.appendChild(mergeSettingControl(s, merge));
    if (merge.asked) badges.appendChild(mergeAskControl(s));
  }
  // Its children's chips, after its own PR badge (crow#1830).
  const kids = childChips(s, childrenBelowRow(s));
  if (kids) badges.appendChild(kids);
  // Activity badge (Working/Waiting/Done/…) is redundant on managers — they
  // already show the trailing status dot, and the badge forces a second line.
  // At a usage limit the indicator's label is the usage-limit badge's text, so
  // it would say it twice; a permission prompt on top still gets its badge.
  const labelIsUsageLimit = showsUsageLimit && !attentionOf(s);
  // Same for an exited agent (CROW-1540), whose badge is already there.
  // An SDK row shows its pill instead (#1627), and the running subagents; so
  // does a terminal row drawing a pill (crow#1819).
  if (!sdk && !termPill && ind.label && s.kind !== 'manager' && !labelIsUsageLimit && !agentExited(s)
    && !hasNeed(s, 'run_failed')) {
    const activity = el('span', 'activity-badge', ind.label);
    activity.style.color = ind.color;
    badges.appendChild(activity);
  }
  if (pill) badges.appendChild(sdkPillNode(pill));
  // With no turn open, background work is one badge, "2 running"
  // (crow#1698), which counts the subagents too; during a turn the bot badge
  // counts them.
  const background = sdk ? sdkBackgroundWork(s) : [];
  if (background.length) badges.appendChild(backgroundWorkBadge(background));
  const subagents = sdk && !exited && !background.length ? Number(s.running_subagents) || 0 : 0;
  if (subagents > 0) badges.appendChild(subagentBadge(subagents));
  if (badges.children.length) content.appendChild(badges);

  // Visible actions affordance (tap = same menu as right-click / long-press).
  // The row reserves a right gutter (.session-row padding-right) so this sits in
  // the bottom-right corner clear of the status dot, incl. single-line manager
  // cards. Omitted in multi-select mode, where the checkbox is the action.
  if (!selectionMode) {
    const kebab = el('button', 'row-kebab', '⋮');
    kebab.type = 'button';
    kebab.title = 'Actions';
    kebab.setAttribute('aria-label', 'Session actions');
    kebab.onclick = (e) => {
      e.stopPropagation();
      const r = e.currentTarget.getBoundingClientRect();
      showSessionMenu({ preventDefault() {}, clientX: r.right, clientY: r.bottom }, latestSession(s));
    };
    row.appendChild(kebab);
  }
  return row;
}

// ---------------------------------------------------------------------------
// Snooze badges (crow#1828)
// ---------------------------------------------------------------------------

// What each wake reason (`last_snooze_wake_reason`) means, for the Woke pill's
// tooltip. The same words as crowd's log line.
const SNOOZE_WAKE_PHRASE = {
  timer: 'its snooze time came',
  approval: 'the agent asked for an approval',
  question: 'the agent asked a question',
  failed_run: 'a run failed',
  operator_message: 'you sent it a message',
  review: 'its PR got a change request',
  checks: 'a check on its PR failed',
  closed: 'its PR was merged or closed',
  attention: 'the agent raised something',
  agent_exited: 'its agent exited',
  merge_ask: 'its PR is approved and waits for Ship or Hold',
  merge_blocked: 'Crow couldn\u2019t merge its PR',
  rebase_stuck: 'Crow couldn\u2019t rebase its PR',
  review_stopped: 'its review needs you',
  second_pr: 'it opened a second PR',
  release: 'its release waits for you',
};
const SNOOZE_PR_WAKE_LABEL = { review: 'a change request', checks: 'a failing check', closed: 'a merge or close' };

// An indefinite snooze is until the last second of year 9999.
function snoozeIsIndefinite(until) {
  const t = Date.parse(until);
  return isNaN(t) || new Date(t).getUTCFullYear() >= 9999;
}

// When a snooze ends, short: `6:00 PM` today, `Tomorrow 9:00 AM`, `Mon 9:00 AM`
// within the week, else `Dec 28, 9:00 AM` (with the year when it isn't this
// one). `now` is for tests.
function snoozeTimeLabel(until, now) {
  if (snoozeIsIndefinite(until)) return 'Indefinitely';
  const at = new Date(until);
  const today = now || new Date();
  const time = at.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  const day = (d) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
  const days = Math.round((day(at) - day(today)) / 86400000);
  if (days === 0) return time;
  if (days === 1) return 'Tomorrow ' + time;
  if (days > 1 && days < 7) return at.toLocaleDateString([], { weekday: 'short' }) + ' ' + time;
  const opts = { month: 'short', day: 'numeric' };
  if (at.getFullYear() !== today.getFullYear()) opts.year = 'numeric';
  return at.toLocaleDateString([], opts) + ', ' + time;
}

// A row under Later: when it comes back, and what brings it back early. Null for
// any other row. One crowd set aside after a week idle (`snoozed_for_idle`)
// says so: nobody picked that.
function snoozeBadgeView(s, now) {
  if (typeof snoozedInSidebar !== 'function' || !snoozedInSidebar(s) || isTerminal(s)) return null;
  const events = (s.snooze_wake_on || []).map((e) => SNOOZE_PR_WAKE_LABEL[e]).filter(Boolean);
  const early = 'when it needs you' + (events.length ? ', when its PR gets ' + events.join(' or ') + ',' : '')
    + ' or when you message it.';
  if (s.snoozed_for_idle === true) {
    return { text: 'Idle for a week', title: 'Moved to Later after a week with nothing happening.\nIt comes back when it works again, '
      + early + ' Turn this off in Settings \u2192 General.' };
  }
  const indefinite = snoozeIsIndefinite(s.snoozed_until);
  const when = snoozeTimeLabel(s.snoozed_until, now);
  return { text: indefinite ? 'Snoozed' : 'Until ' + when,
    title: (indefinite ? 'Snoozed with no end time' : 'Snoozed until ' + when) + '\nIt comes back early ' + early };
}

function snoozeBadge(view) {
  const b = el('span', 'badge snooze-badge', view.text);
  b.title = view.title;
  b.setAttribute('aria-label', view.title.replace('\n', '. '));
  return b;
}

// The Woke pill: the snooze ended on its own after the session was last
// opened (`snooze_woke`). Null otherwise.
function snoozeWokeView(s) {
  if (!s || s.snooze_woke !== true || s.snoozed_until) return null;
  const why = SNOOZE_WAKE_PHRASE[s.last_snooze_wake_reason];
  return { reason: s.last_snooze_wake_reason || null,
    title: 'Woke from its snooze' + (why ? ': ' + why : '') + '.\nOpening the session clears this.' };
}

function snoozeWokeBadge(view) {
  const b = el('span', 'badge snooze-woke-badge', 'Woke');
  b.dataset.reason = view.reason || '';
  b.title = view.title;
  b.setAttribute('aria-label', view.title.replace('\n', ' '));
  return b;
}
