'use strict';
// Crow web UI — subagents in the SDK session view (crow#1629). A subagent is
// the `task` tool call that launched it. Its own items (messages, thinking,
// tool calls) name that call as their `parent_item_id` and arrive on the
// session's one stream, with the main thread's.
//
//   - Rows. A launch draws as one button: a status dot and label, the title,
//     a detail line (its latest progress while it runs: its task's
//     `task_progress` description when the view has its task, crow#1698;
//     its result once it has settled), elapsed time and a chevron. It opens
//     the subagent's thread. Two or more adjacent launches draw as one
//     collapsible group, whose header counts them ("2 working · 1 done").
//     agent-timeline.js calls `agentSubagentRow` / `agentSubagentGroupRow`
//     to build them; the renderers and signatures are registered here.
//   - Threads. `#/sessions/<id>/thread/<item id>` (router.js) shows one
//     subagent's own items with the timeline's renderers, read-only, under a
//     bar naming the session and the subagent, with a Back control.
//     agent-view.js switches threads; `agentThreadRows` builds the rows and
//     `renderAgentThreadChrome` draws the bar.
//   - Status line. While subagents run, "Running · {title}" for one, and
//     "Running N subagents" or "Waiting on N subagents" for several. N is
//     crowd's `running_subagents` (the sidebar badge's count), never a count
//     of items: the items only name the one that runs.
//   - A subagent whose launch is older than the loaded items keeps a row and
//     a thread through its stand-in (agent-timeline.js `agentWithStandIns`).
//   - A thread's own items page in on their own (agent-history.js,
//     crow#1732): opening one fetches its newest page, and scrolling up pages
//     back to its start, under its prompt.
//   - Requests. Claude's subagents ask on the main query: a request names its
//     tool call (`item_id`), and that call's `parent_item_id` is the
//     subagent. An approval's card (agent-requests.js) is drawn where its call
//     is, so in the subagent's thread; the bar above the composer repeats it
//     with "from {title}" (`agentRequestFromLine`). A question is answered in
//     the main thread's panel, which needs the composer: a subagent's thread
//     points there, and to a nested subagent's thread for its approvals.

// status → its label. The dot's color repeats it; the label is the text.
const AGENT_SUBAGENT_LABEL = {
  queued: 'Queued', running: 'Running', waiting: 'Waiting', idle: 'Idle',
  completed: 'Completed', failed: 'Failed', stopped: 'Stopped',
};
const AGENT_SUBAGENT_OPEN = new Set(['queued', 'running', 'waiting', 'idle']);

for (const type of ['subagent', 'subagent-group', 'subagent-prompt', 'subagent-result']) AGENT_LAYOUT_ROWS.add(type);

// ---------------------------------------------------------------------------
// One subagent
// ---------------------------------------------------------------------------

// Its description, else its type. A stand-in has neither.
function agentSubagentTitle(item) {
  if (item && item.stand_in) return 'Earlier subagent';
  const input = agentInput(item);
  const pick = [input.description, input.subagent_type].find((v) => typeof v === 'string' && v.trim());
  return pick ? pick.trim() : 'Subagent';
}

// queued | running | waiting | idle | completed | failed | stopped. A
// subagent with an open request in its thread is waiting on the operator.
function agentSubagentStatus(item, request) {
  const status = item && item.status;
  if (request && AGENT_OPEN_ITEM.has(status)) return 'waiting';
  switch (status) {
    case 'pending': return 'queued';
    case 'running': return 'running';
    case 'waiting': return 'waiting';
    case 'failed': return 'failed';
    case 'cancelled': case 'interrupted': return 'stopped';
    case 'completed': return item.is_error === true ? 'failed' : 'completed';
    default: return 'idle';
  }
}

// As agent-requests.js answers them: a question in the panel, anything else
// on an approval card.
function agentRequestIsQuestion(request) {
  return !!request && request.kind === 'user_input';
}

// One line: what it asks, its latest progress (its task's `task_progress`
// description, crow#1698), what it is doing now (its newest item), or how it
// ended (the first line of its result).
function agentSubagentDetail(item, status, kids, request, task) {
  if (status === 'waiting' && request) {
    if (agentRequestIsQuestion(request)) return 'Waiting for your answer';
    return 'Waiting for your approval' + (request.tool_name ? ': ' + request.tool_name : '');
  }
  if (AGENT_SUBAGENT_OPEN.has(status)) {
    const progress = task && task.status === 'running' && typeof task.description === 'string'
      ? task.description.trim() : '';
    if (progress && progress !== agentSubagentTitle(item)) return agentFirstLine(progress);
    for (let k = kids.length - 1; k >= 0; k--) {
      // A call with a request is drawn as that request; its progress is the call's.
      const kid = kids[k].kind === 'request' && kids[k].tool ? kids[k].tool : kids[k];
      if (kid.kind === 'tool_call') {
        return agentLaunchesSubagent(kid) ? 'Running · ' + agentSubagentTitle(kid) : agentToolLabel(kid);
      }
      if (kid.kind === 'reasoning') return AGENT_OPEN_ITEM.has(kid.status) ? 'Thinking' : 'Thought';
      if (kid.kind === 'assistant_message') return agentFirstLine(kid.text) || 'Writing';
    }
    if (status === 'queued') return 'Queued';
    return agentFirstLine(agentInput(item).prompt) || 'Starting';
  }
  const result = agentFirstLine(item.output_text);
  if (result) return result;
  if (status === 'failed') return 'Failed';
  if (status === 'stopped') return 'Stopped';
  return 'Done';
}

// Running: `since` (its start), ticked by the view's shared timer. Settled:
// `text`, how long it ran. Queued: neither.
function agentSubagentElapsed(item, status) {
  if (status === 'running' || status === 'waiting') return { since: item.started_at || null, text: '' };
  if (AGENT_SUBAGENT_OPEN.has(status)) return { since: null, text: '' };
  const start = agentTime(item.started_at);
  const end = agentTime(item.completed_at);
  return { since: null, text: start != null && end != null && end >= start ? agentFormatDuration(end - start) : '' };
}

// item id → item, for the items a build saw (cached per build).
const agentSubagentIndexes = new WeakMap();
function agentItemIndex(items) {
  if (!items) return new Map();
  let index = agentSubagentIndexes.get(items);
  if (!index) {
    index = new Map();
    for (const i of items) if (i && i.item_id) index.set(i.item_id, i);
    agentSubagentIndexes.set(items, index);
  }
  return index;
}

// subagent item id → the open request raised in its thread (or a thread
// under it). A request names its tool call; the call's parent chain names
// the subagents. Approvals ahead of questions, as crowd orders them.
const agentSubagentRequestMaps = new WeakMap();
function agentRequestsBySubagent(requests, items) {
  if (!requests || !requests.length) return new Map();
  let map = agentSubagentRequestMaps.get(requests);
  if (map) return map;
  map = new Map();
  const byId = agentItemIndex(items);
  const ordered = requests.slice().sort((a, b) => agentRequestIsQuestion(a) - agentRequestIsQuestion(b));
  for (const request of ordered) {
    const item = request && byId.get(request.item_id);
    let parent = item ? item.parent_item_id : null;
    for (let depth = 0; parent && depth < 16; depth++) {
      if (!map.has(parent)) map.set(parent, request);
      const up = byId.get(parent);
      parent = up ? up.parent_item_id : null;
    }
  }
  agentSubagentRequestMaps.set(requests, map);
  return map;
}

// The row for one launch. `ctx` is the timeline's: `children` (parent id →
// its items), `requests`, `items` and `taskOf` (launch id → its task).
function agentSubagentRow(item, ctx) {
  const c = ctx || {};
  const kids = (c.children && c.children.get(item.item_id)) || [];
  const request = agentRequestsBySubagent(c.requests, c.items).get(item.item_id) || null;
  const task = (c.taskOf && c.taskOf.get(item.item_id)) || null;
  const status = agentSubagentStatus(item, request);
  const elapsed = agentSubagentElapsed(item, status);
  return {
    type: 'subagent', key: item.item_id, item, status,
    title: agentSubagentTitle(item),
    detail: agentSubagentDetail(item, status, kids, request, task),
    since: elapsed.since, elapsed: elapsed.text,
  };
}

// How a group's launches stand, as its header counts them: "2 working · 1
// done". Queued counts as working; a stand-in that runs nothing as idle.
const AGENT_SUBAGENT_TALLY = [
  ['waiting', ['waiting'], 'waiting'],
  ['working', ['running', 'queued'], 'working'],
  ['idle', ['idle'], 'idle'],
  ['failed', ['failed'], 'failed'],
  ['stopped', ['stopped'], 'stopped'],
  ['done', ['completed'], 'done'],
];
function agentSubagentSummary(statuses) {
  const counts = new Map();
  for (const s of statuses) counts.set(s, (counts.get(s) || 0) + 1);
  return AGENT_SUBAGENT_TALLY
    .map(([, members, word]) => [members.reduce((n, m) => n + (counts.get(m) || 0), 0), word])
    .filter(([n]) => n > 0)
    .map(([n, word]) => n + ' ' + word).join(' · ');
}

// Two or more adjacent launches. Its elapsed time runs from the first start
// while any of them runs, else spans first start to last end.
function agentSubagentGroupRow(items, ctx) {
  const rows = items.map((i) => agentSubagentRow(i, ctx));
  const statuses = rows.map((r) => r.status);
  const starts = items.map((i) => agentTime(i.started_at)).filter((t) => t != null);
  const ends = items.map((i) => agentTime(i.completed_at)).filter((t) => t != null);
  const first = starts.length ? Math.min(...starts) : null;
  const running = statuses.some((s) => s === 'running' || s === 'waiting');
  let since = null;
  let elapsed = '';
  if (running) since = first != null ? new Date(first).toISOString() : null;
  else if (first != null && ends.length && !statuses.some((s) => AGENT_SUBAGENT_OPEN.has(s))) {
    elapsed = agentFormatDuration(Math.max(...ends) - first);
  }
  return {
    type: 'subagent-group', key: 'subagents:' + items[0].item_id, items, statuses,
    summary: agentSubagentSummary(statuses), since, elapsed, children: rows,
  };
}

agentRowSigs.subagent = (row) => [agentStamp(row.item), row.status, row.detail, row.since, row.elapsed].join('|');
agentRowSigs['subagent-group'] = (row) => [row.statuses.join(','), row.summary, row.since, row.elapsed].join('|');
agentRowSigs['subagent-result'] = (row) => agentStamp(row.item) + '|' + agentMdGeneration;

// ---------------------------------------------------------------------------
// Renderers
// ---------------------------------------------------------------------------

function agentSubagentDot(status) {
  const dot = el('span', 'agent-subagent-dot status-' + status);
  dot.setAttribute('aria-hidden', 'true');
  return dot;
}

// Elapsed time: a ticking `[data-since]` node while it runs (the view's
// shared timer writes its text), else fixed text.
function agentSubagentTime(since, text) {
  const t = el('span', 'agent-subagent-time agent-timer', text || '');
  if (since) {
    t.dataset.since = since;
    t.textContent = agentFormatDuration(Math.max(0, Date.now() - (agentTime(since) || Date.now())));
  }
  return t;
}

// The whole row is one button, "Open {title}", that opens the thread. A
// redraw (its progress moved on) fills the same button, so keyboard focus
// stays on it.
agentRowRenderers.subagent = (row, ctx) => {
  const held = ctx && ctx.previous;
  let b = held && held.tagName === 'BUTTON' && held.classList.contains('agent-subagent') ? held : null;
  if (!b) {
    b = el('button');
    b.type = 'button';
    b.addEventListener('click', () => agentOpenThread(b.dataset.itemId));
  }
  b.className = 'agent-subagent status-' + row.status;
  b.dataset.itemId = row.item.item_id;
  b.setAttribute('aria-label', 'Open ' + row.title);
  b.textContent = '';
  const state = el('span', 'agent-subagent-state');
  state.appendChild(agentSubagentDot(row.status));
  state.appendChild(el('span', 'agent-subagent-label', AGENT_SUBAGENT_LABEL[row.status] || row.status));
  b.appendChild(state);
  const main = el('span', 'agent-subagent-main');
  main.appendChild(el('span', 'agent-subagent-title', row.title));
  if (row.detail) main.appendChild(el('span', 'agent-subagent-detail', row.detail));
  b.appendChild(main);
  if (row.since || row.elapsed) b.appendChild(agentSubagentTime(row.since, row.elapsed));
  const chevron = el('span', 'agent-subagent-chevron', '›');
  chevron.setAttribute('aria-hidden', 'true');
  b.appendChild(chevron);
  return b;
};

// The group's toggle is redrawn in place too; its rows draw into its body.
agentRowRenderers['subagent-group'] = (row, ctx) => {
  const held = ctx && ctx.previous;
  let d = held && held.tagName === 'DETAILS' && held.__agentBody ? held : null;
  let sum;
  if (d) {
    sum = d.firstChild;
    sum.textContent = '';
  } else {
    d = agentDetails('agent-subagent-group', ctx);
    sum = el('summary', 'agent-subagent-group-head');
    d.appendChild(sum);
    const body = el('div', 'agent-subagent-group-body');
    d.appendChild(body);
    d.__agentBody = body;
  }
  const dots = el('span', 'agent-subagent-dots');
  dots.setAttribute('aria-hidden', 'true');
  row.statuses.slice(0, 3).forEach((s) => dots.appendChild(agentSubagentDot(s)));
  if (row.statuses.length > 3) dots.appendChild(el('span', 'agent-subagent-more', '+' + (row.statuses.length - 3)));
  sum.appendChild(dots);
  sum.appendChild(el('span', 'agent-subagent-group-count', row.statuses.length + ' subagents'));
  sum.appendChild(el('span', 'agent-subagent-group-summary', row.summary));
  if (row.since || row.elapsed) sum.appendChild(agentSubagentTime(row.since, row.elapsed));
  return d;
};

// The top of a subagent's thread: what the main agent asked it.
agentRowRenderers['subagent-prompt'] = (row) => {
  const input = agentInput(row.item);
  const node = el('div', 'agent-subagent-prompt');
  const head = el('div', 'agent-subagent-prompt-head', 'Prompt');
  if (typeof input.subagent_type === 'string' && input.subagent_type) {
    head.appendChild(el('span', 'agent-chip', input.subagent_type));
  }
  node.appendChild(head);
  const text = typeof input.prompt === 'string' ? input.prompt : '';
  node.appendChild(el('div', 'agent-subagent-prompt-text', text || agentSubagentTitle(row.item)));
  return node;
};

// A settled subagent whose thread holds no reply of its own: its result.
agentRowRenderers['subagent-result'] = (row) => {
  const node = el('div', 'agent-msg agent-assistant agent-subagent-result');
  const text = row.item.output_text || '';
  const body = el('div', 'agent-msg-body agent-md');
  agentRenderMarkdown(body, text, false);
  node.appendChild(body);
  agentMessageActions(node, body, null, text, () => text || null);
  return node;
};

// ---------------------------------------------------------------------------
// A subagent's thread
// ---------------------------------------------------------------------------

// The thread's rows: its prompt, then its own items laid out as the main
// thread's are, with the subagent standing in for the turn (its start, end
// and status), then its result when no reply of its own carries it.
function agentThreadRows(model) {
  const all = agentWithStandIns(model.entries || []);
  const task = agentItemIndex(all).get(model.thread);
  if (!task) return [];
  const request = agentRequestsBySubagent(model.requests, all).get(task.item_id) || null;
  const status = agentSubagentStatus(task, request);
  // At work, or about to be: the thread's run is live. Idle (a stand-in with
  // nothing open) reads as a finished run.
  const open = status === 'running' || status === 'waiting' || status === 'queued';
  const start = agentTime(task.started_at);
  const end = agentTime(task.completed_at);
  const turn = {
    status: open ? 'running' : status === 'failed' ? 'failed' : status === 'stopped' ? 'interrupted' : 'completed',
    started_at: task.started_at || null,
    ended_at: open ? null : task.completed_at || null,
    duration_ms: !open && start != null && end != null && end >= start ? end - start : null,
    failure: status === 'failed'
      ? { message: agentFirstLine(task.output_text) || 'the subagent ended in an error' } : null,
  };
  const own = all.filter((e) => e.parent_item_id === task.item_id);
  const turns = new Map();
  for (const e of own) if (e.turn_id && !turns.has(e.turn_id)) turns.set(e.turn_id, turn);
  const rows = agentBuildTimeline(Object.assign({}, model, {
    entries: all, turns, doingNow: null,
    workingSince: open && status !== 'queued' ? task.started_at || null : null,
    approvalPending: !!request,
  }));
  rows.unshift(task.stand_in
    ? { type: 'placeholder', key: 'subagent-stand-in',
      text: 'This subagent started before the loaded history, so its prompt isn’t shown.' }
    : { type: 'subagent-prompt', key: 'subagent-prompt', item: task });
  // A subagent of an earlier turn read back from the transcript (crow#1686):
  // its own steps are in its own transcript, which isn't read.
  const taskTurn = model.turns && task.turn_id ? model.turns.get(task.turn_id) : null;
  if (taskTurn && taskTurn.imported && !own.length) {
    rows.push({ type: 'placeholder', key: 'subagent-imported',
      text: 'This subagent ran before the session switched to the SDK runtime: its steps are in the transcript only.' });
  }
  if (!open && task.output_text && !own.some((e) => e.kind === 'assistant_message')) {
    rows.push({ type: 'subagent-result', key: 'subagent-result', item: task });
  }
  return rows;
}

// The subagents a thread sits under, outermost first. `byId` holds the
// view's items and their stand-ins.
function agentThreadChain(byId, threadId) {
  const chain = [];
  let id = threadId;
  for (let depth = 0; id && depth < 16; depth++) {
    const item = byId.get(id);
    if (!item) break;
    chain.unshift(item);
    id = item.parent_item_id || null;
  }
  return chain;
}

// What a subagent's thread points to while something under it waits on the
// operator, or null: { request, text, label, to, leadsTo }. A question comes
// first: it is answered in the main thread's panel. Then an approval raised in
// a nested subagent, whose card is in that subagent's thread. An approval
// raised in this thread has its card here, and needs no pointer.
function agentThreadPointer(view, items, thread) {
  const byId = agentItemIndex(items);
  const gone = typeof agentDismissed !== 'undefined' ? agentDismissed.get(view.sessionId) : null;
  const under = (id) => {
    for (let depth = 0; id && depth < 16; depth++) {
      if (id === thread) return true;
      const up = byId.get(id);
      id = up ? up.parent_item_id : null;
    }
    return false;
  };
  const pending = [...view.requests.values()].filter((r) => r && r.status === 'pending');
  const ordered = typeof agentSortRequests === 'function' ? agentSortRequests(pending) : pending;
  let approval = null;
  for (const request of ordered) {
    const item = byId.get(request.item_id);
    const owner = item ? item.parent_item_id : null;
    if (!owner || !under(owner)) continue;
    if (agentRequestIsQuestion(request)) {
      if (gone && gone.has(request.request_id)) continue;
      const top = agentThreadChain(byId, thread)[0];
      return { request, text: 'Waiting for your answer in the main thread', label: 'Open question',
        to: null, leadsTo: top ? top.item_id : thread };
    }
    if (!approval && owner !== thread) {
      approval = { request, text: 'Waiting for your approval in ' + agentSubagentTitle(byId.get(owner)),
        label: 'Open approval', to: owner, leadsTo: request.item_id };
    }
  }
  return approval;
}

// The bar above a subagent's thread (Back, the breadcrumb, its status and
// time) and the note where the composer would be. `view` null clears both.
function renderAgentThreadChrome(view) {
  const root = document.getElementById('agent-view');
  const bar = document.getElementById('agent-thread-bar');
  const note = document.getElementById('agent-thread-note');
  const thread = view && view.thread;
  if (root) root.classList.toggle('thread-open', !!thread);
  if (!thread) {
    if (bar) { bar.hidden = true; bar.textContent = ''; bar.__sig = null; }
    if (note) { note.hidden = true; note.textContent = ''; note.__sig = null; }
    return;
  }
  const s = sessions.find((x) => x.id === view.sessionId) || {};
  // Until the stream syncs, the thread's subagent may not be known yet: the
  // bar still names the session and goes back to it.
  const items = agentWithStandIns(view.order.map((id) => view.items.get(id)).filter(Boolean));
  const chain = agentThreadChain(agentItemIndex(items), thread);
  const task = chain[chain.length - 1] || null;
  const requests = [...view.requests.values()];
  const request = task ? agentRequestsBySubagent(requests, items).get(task.item_id) || null : null;
  const status = task ? agentSubagentStatus(task, request) : null;
  const elapsed = task ? agentSubagentElapsed(task, status) : { since: null, text: '' };
  const sessionName = s.name || 'Session';
  const title = task ? agentSubagentTitle(task) : 'Subagent';

  if (bar) {
    const sig = JSON.stringify([sessionName, chain.map((i) => [i.item_id, agentSubagentTitle(i)]), status, elapsed]);
    if (bar.__sig !== sig) {
      bar.__sig = sig;
      bar.textContent = '';
      bar.hidden = false;
      const up = chain.length > 1 ? chain[chain.length - 2] : null;
      const back = el('button', 'agent-thread-back', '‹ Back');
      back.type = 'button';
      back.setAttribute('aria-label', 'Back to ' + (up ? agentSubagentTitle(up) : sessionName));
      back.onclick = () => agentGoToThread(up ? up.item_id : null);
      bar.appendChild(back);
      const crumbs = el('nav', 'agent-thread-crumbs');
      crumbs.setAttribute('aria-label', 'Thread');
      const link = (text, id) => {
        const a = el('button', 'agent-thread-crumb', text);
        a.type = 'button';
        a.onclick = () => agentGoToThread(id);
        return a;
      };
      crumbs.appendChild(link(sessionName, null));
      chain.slice(0, -1).forEach((i) => {
        crumbs.appendChild(el('span', 'agent-thread-sep', '›'));
        crumbs.appendChild(link(agentSubagentTitle(i), i.item_id));
      });
      crumbs.appendChild(el('span', 'agent-thread-sep', '›'));
      const here = el('span', 'agent-thread-title', title);
      here.setAttribute('aria-current', 'page');
      crumbs.appendChild(here);
      bar.appendChild(crumbs);
      if (status) {
        const state = el('span', 'agent-thread-state status-' + status);
        state.appendChild(agentSubagentDot(status));
        state.appendChild(el('span', 'agent-subagent-label', AGENT_SUBAGENT_LABEL[status] || status));
        if (elapsed.since || elapsed.text) state.appendChild(agentSubagentTime(elapsed.since, elapsed.text));
        bar.appendChild(state);
      }
      agentTickNow();
    }
  }

  if (note) {
    const show = task ? agentThreadPointer(view, items, thread) : null;
    const sig = show ? [show.request.request_id, show.text, show.label, show.to].join('|') : '';
    if (note.__sig !== sig) {
      note.__sig = sig;
      note.textContent = '';
      note.hidden = !show;
      if (show) {
        note.appendChild(el('span', 'agent-thread-note-text', show.text));
        const open = el('button', 'agent-thread-note-open', show.label);
        open.type = 'button';
        // The card or the panel there, else the row that leads to it.
        const focus = { requestId: show.request.request_id, itemId: show.leadsTo };
        open.onclick = () => agentGoToThread(show.to, focus);
        note.appendChild(open);
      }
    }
  }
}

// ---------------------------------------------------------------------------
// The status line and requests
// ---------------------------------------------------------------------------

// The status line while subagents run, or null to show crowd's `doing_now`:
// { text }; the timer beside it stays crowd's `working_since`. How many run is crowd's `running_subagents` alone, so the
// line and the sidebar badge agree, and neither outlives what crowd reports
// (an item a dead runner left `running` stays so). The items only name the
// one that runs, and say whether they all wait. A pending request keeps
// crowd's line, which names it.
function agentSubagentStatusLine(view, s) {
  if (!view || !s || s.pending_request) return null;
  const n = Number(s.running_subagents) || 0;
  if (!n) return null;
  const open = view.order.map((id) => view.items.get(id))
    .filter((i) => agentLaunchesSubagent(i) && (i.status === 'running' || i.status === 'waiting'));
  const waiting = open.length > 0 && open.every((i) => i.status === 'waiting');
  if (n === 1) {
    const one = open.find((i) => !i.parent_item_id) || open[0];
    if (!one) return { text: 'Running a subagent' };
    return { text: (one.status === 'waiting' ? 'Waiting' : 'Running') + ' · ' + agentSubagentTitle(one) };
  }
  return { text: (waiting ? 'Waiting on ' : 'Running ') + n + ' subagents' };
}

// The subagent a request was raised in, or null for the main thread's own:
// { item_id, title }.
// A subagent whose launch isn't loaded (a stand-in's) has no title:
// { item_id, title: null }.
function agentRequestSubagent(request) {
  const view = agentView;
  if (!view || !request) return null;
  const item = view.items.get(request.item_id);
  if (!item || !item.parent_item_id) return null;
  const parent = view.items.get(item.parent_item_id);
  if (!parent) return { item_id: item.parent_item_id, title: null };
  return agentLaunchesSubagent(parent) ? { item_id: parent.item_id, title: agentSubagentTitle(parent) } : null;
}

// A request card's "from {title}" line, or null for the main thread's own.
function agentRequestFromLine(request) {
  const sub = agentRequestSubagent(request);
  if (!sub) return null;
  return sub.title ? 'from ' + sub.title : 'from a subagent';
}
