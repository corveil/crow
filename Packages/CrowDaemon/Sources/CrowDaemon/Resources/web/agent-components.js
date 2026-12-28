'use strict';
// Crow web UI — components in the SDK session view (crow#1638). The agent
// shows one with Crow's `show_component` tool (agent-runtime/components.mjs),
// and the runtime turns each successful call into a `component` item: a
// title, rows with an optional status chip and up to 4 buttons each, and up
// to 4 buttons below the rows. This file:
//
//   - draws it with DOM nodes and `textContent` only. Every string is the
//     agent's, so none is ever markup;
//   - keeps one per key: a newer component with the same `key` replaces the
//     older one, which shrinks to one "Updated below" line, or goes when the
//     newer one comes right after it, so an update looks like one in place;
//   - keeps a finished turn's components out of its "Worked for" fold, and
//     hides the `show_component` calls that showed one (the component is
//     their result). A refused call keeps its row, with the reason;
//   - sends a button's `message` as the operator's next message through
//     `send`, with a command id. Idle, it starts a turn. While a turn runs it
//     queues, the default (crow#1638): a card can be several steps old, so a
//     plain click never cuts into the agent's work. ⌘/Ctrl-click steers it
//     in instead, unless a request is open. A harness that can't steer, or
//     has no queue, gets the mode it has, and one with neither gets nothing
//     until the turn ends (crow#1873). That is the reverse of the
//     composer, whose Send steers and ⌘/Ctrl-Send queues: on both the
//     modifier picks the control's other mode, so it means opposite things on
//     the two, and each button's hint says what its own does. The button
//     disables at the first click, so a double tap sends once;
//   - tags the bubble of a message a button sent "from {title}".
//
// Sent and Queued are read from the log and crowd's queue (a later message
// with the button's text, or a queued one), so every browser and a reload
// show the same. The click's own state covers the moment before they arrive.
//
// agent-timeline.js calls `agentComponentIndex`, `agentComponentRow` and
// `agentComponentCollapse`; the rest is drawing and the click.

const AGENT_COMPONENT_TOOL = 'mcp__crow_session_view__show_component';
const AGENT_COMPONENT_STATUS_LABELS = { ok: 'OK', warn: 'Warning', error: 'Error', info: 'Info', running: 'Running' };
const AGENT_COMPONENT_STATE_LABELS = { sending: 'Sending…', queued: 'Queued', sent: 'Sent' };

// Clicks this browser made: `${session}|${item_id}|${slot}` → 'sending', then
// 'sent' (a click crowd queued hands over to its queue, which shows it).
const agentComponentClicks = new Map();
// Bumped on every change to a click, so each card redraws: a click changes
// its button before any redraw, and a failed one must redraw it back.
let agentComponentClickGen = 0;

function agentComponentSetClick(key, state) {
  if (state) agentComponentClicks.set(key, state);
  else agentComponentClicks.delete(key);
  agentComponentClickGen += 1;
}

// A component's buttons with a slot each, stable across redraws: `row:<id>:<n>`
// for a row's, `component:<n>` for the ones below the rows.
function agentComponentButtons(spec) {
  const out = [];
  const rows = spec && Array.isArray(spec.rows) ? spec.rows : [];
  for (const r of rows) {
    const buttons = r && Array.isArray(r.buttons) ? r.buttons : [];
    buttons.forEach((button, n) => { if (button) out.push({ slot: 'row:' + r.id + ':' + n, button }); });
  }
  const own = spec && Array.isArray(spec.buttons) ? spec.buttons : [];
  own.forEach((button, n) => { if (button) out.push({ slot: 'component:' + n, button }); });
  return out;
}

// What the timeline needs to know about components, from the entries in the
// order the session first saw them, and crowd's queue (`agent_queue.entries`):
//   latest  key → the newest component with that key
//   hidden  the item ids of `show_component` calls not to draw
//   from    a user message's item id → the title of the component whose
//           button sent it
//   done    a component's item id → Map slot → 'sent' | 'queued'
function agentComponentIndex(entries, queue) {
  const latest = new Map();
  const hidden = new Set();
  const from = new Map();
  const done = new Map();
  // A button's message → the buttons with it shown so far, oldest first.
  const byMessage = new Map();
  const mark = (itemId, slot, state) => {
    if (!done.has(itemId)) done.set(itemId, new Map());
    const slots = done.get(itemId);
    if (slots.get(slot) !== 'sent') slots.set(slot, state);
  };
  for (const e of entries || []) {
    if (!e) continue;
    if (e.kind === 'tool_call' && e.tool_name === AGENT_COMPONENT_TOOL) {
      if (agentToolState(e) !== 'failed') hidden.add(e.item_id);
    } else if (e.kind === 'component' && e.component && typeof e.component.key === 'string') {
      latest.set(e.component.key, e);
      for (const { slot, button } of agentComponentButtons(e.component)) {
        if (typeof button.message !== 'string') continue;
        if (!byMessage.has(button.message)) byMessage.set(button.message, []);
        byMessage.get(button.message).push({ item: e, slot });
      }
    } else if (e.kind === 'user_message' && !e.parent_item_id && typeof e.text === 'string') {
      const hits = byMessage.get(e.text);
      if (!hits || e.status === 'cancelled') continue;
      from.set(e.item_id, hits[hits.length - 1].item.component.title);
      for (const h of hits) mark(h.item.item_id, h.slot, e.status === 'pending' ? 'queued' : 'sent');
    }
  }
  for (const q of Array.isArray(queue) ? queue : []) {
    const hits = q && typeof q.text === 'string' ? byMessage.get(q.text) : null;
    for (const h of hits || []) mark(h.item.item_id, h.slot, 'queued');
  }
  return { latest, hidden, from, done };
}

// A component item's row. One a newer component of its key replaced carries
// that one as `superseded` and draws as the "Updated below" line.
function agentComponentRow(item, ctx) {
  const index = ctx && ctx.components;
  const key = item.component && item.component.key;
  const newest = index && typeof key === 'string' ? index.latest.get(key) : null;
  return {
    type: 'component', key: item.item_id, item,
    superseded: newest && newest !== item ? newest : null,
    done: (index && index.done.get(item.item_id)) || null,
  };
}

// An "Updated below" line whose newer component is the very next row goes:
// the update then reads as one in place.
function agentComponentCollapse(rows) {
  const keyOf = (r) => (r && r.type === 'component' && r.item.component ? r.item.component.key : null);
  return rows.filter((r, i) => !(r.superseded && keyOf(r) != null && keyOf(rows[i + 1]) === keyOf(r)));
}

// What a click does now: 'start' a turn; while one runs, 'queue' (⌘/Ctrl-
// click steers), 'queue-only' while a request is open, 'queue-no-steer' when
// the harness can't steer, 'steer-only' when it has no queue, or 'wait' when
// it can do neither (crow#1873): the button waits for the turn to end. The
// composer's rule decides (agent-composer.js `agentComposerRunningMode`).
function agentComponentMode() {
  const view = typeof agentView !== 'undefined' ? agentView : null;
  if (!view || typeof agentComposerTurnRunning !== 'function') return 'start';
  const s = agentComposerRow(view.sessionId);
  if (!agentComposerTurnRunning(view, s)) return 'start';
  const plain = agentComposerRunningMode(view, s, true);
  if (!plain) return 'wait';
  if (plain === 'steer') return 'steer-only';
  if (agentComposerRunningMode(view, s, false) === 'steer') return 'queue';
  return agentComposerRequestPending(view, s) ? 'queue-only' : 'queue-no-steer';
}

function agentComponentClickKey(item, slot) {
  const view = typeof agentView !== 'undefined' ? agentView : null;
  return (view ? view.sessionId : '') + '|' + item.item_id + '|' + slot;
}

// A button's state: what the log and the queue say, else this browser's click.
function agentComponentState(row, slot) {
  const seen = row.done && row.done.get(slot);
  if (seen) return seen;
  return agentComponentClicks.get(agentComponentClickKey(row.item, slot)) || null;
}

agentRowSigs.component = (row) => {
  if (row.superseded) return 'superseded|' + agentStamp(row.item) + '|' + row.superseded.item_id;
  const states = agentComponentButtons(row.item.component).map((b) => agentComponentState(row, b.slot) || '');
  return [agentStamp(row.item), states.join(','), agentComponentMode(), agentComponentClickGen].join('|');
};

agentRowRenderers.component = (row) => {
  if (row.superseded) return agentComponentStub(row);
  const item = row.item;
  const spec = item.component || {};
  const node = el('section', 'agent-component');
  node.dataset.itemId = item.item_id;
  node.setAttribute('aria-label', String(spec.title || 'Component'));
  node.appendChild(el('div', 'agent-component-title', String(spec.title || '')));
  const rows = Array.isArray(spec.rows) ? spec.rows : [];
  if (rows.length) {
    const list = el('ul', 'agent-component-rows');
    for (const r of rows) {
      if (!r) continue;
      const li = el('li', 'agent-component-row');
      const main = el('div', 'agent-component-row-main');
      if (r.status != null) main.appendChild(agentComponentChip(r.status));
      main.appendChild(el('span', 'agent-component-text', String(r.text == null ? '' : r.text)));
      li.appendChild(main);
      const actions = agentComponentActions(row, r.buttons, (n) => 'row:' + r.id + ':' + n);
      if (actions) li.appendChild(actions);
      list.appendChild(li);
    }
    node.appendChild(list);
  }
  const foot = agentComponentActions(row, spec.buttons, (n) => 'component:' + n);
  if (foot) {
    foot.classList.add('agent-component-foot');
    node.appendChild(foot);
  }
  return node;
};

// A status chip, with its word: the colour is never the only sign. A status
// this build doesn't know shows as itself.
function agentComponentChip(status) {
  const known = Object.prototype.hasOwnProperty.call(AGENT_COMPONENT_STATUS_LABELS, status);
  const chip = el('span', 'agent-chip agent-component-chip status-' + (known ? status : 'other'),
    known ? AGENT_COMPONENT_STATUS_LABELS[status] : String(status));
  return chip;
}

function agentComponentActions(row, buttons, slotOf) {
  const list = Array.isArray(buttons) ? buttons : [];
  if (!list.length) return null;
  const box = el('div', 'agent-component-actions');
  list.forEach((button, n) => { if (button) box.appendChild(agentComponentButton(row, button, slotOf(n))); });
  return box;
}

function agentComponentButton(row, button, slot) {
  const label = String(button.label == null ? '' : button.label);
  const message = String(button.message == null ? '' : button.message);
  const b = el('button', 'agent-component-btn', label);
  b.type = 'button';
  b.dataset.slot = slot;
  const state = agentComponentState(row, slot);
  if (state) {
    b.disabled = true;
    b.classList.add('done');
    b.textContent = AGENT_COMPONENT_STATE_LABELS[state] || state;
    b.setAttribute('aria-label', label + ': ' + b.textContent);
    b.title = message;
    return b;
  }
  const mode = agentComponentMode();
  const mod = typeof agentComposerIsMac === 'function' && agentComposerIsMac() ? '⌘' : 'Ctrl';
  let hint = '';
  if (mode === 'queue') hint = 'Queues until the agent is free; ' + mod + '-click to steer it in now';
  else if (mode === 'queue-only') hint = 'Queues until the turn ends: the agent waits on a request';
  else if (mode === 'queue-no-steer') hint = 'Queues until the turn ends: this agent can\'t take a message mid-turn';
  else if (mode === 'steer-only') hint = 'Steers it into the agent\'s work now';
  else if (mode === 'wait') {
    hint = 'Can be sent once the turn ends: this agent can\'t take a message mid-turn';
    b.disabled = true;
  }
  b.title = hint ? message + '\n\n' + hint : message;
  b.addEventListener('click', (ev) => agentComponentClick(row.item, message, slot, b, ev));
  return b;
}

// The line an older component of the key leaves: its title, and a jump to
// the newer one.
function agentComponentStub(row) {
  const node = el('div', 'agent-component-stub');
  node.dataset.itemId = row.item.item_id;
  const spec = row.item.component || {};
  node.appendChild(el('span', 'agent-component-stub-title', String(spec.title || '')));
  const jump = el('button', 'agent-component-jump', 'Updated below');
  jump.type = 'button';
  const target = row.superseded.item_id;
  jump.addEventListener('click', () => {
    const view = typeof agentView !== 'undefined' ? agentView : null;
    if (!view) return;
    view.focus = { thread: view.thread, itemId: target };
    scheduleAgentRender();
  });
  node.appendChild(jump);
  return node;
}

// A click sends the button's message once: the button disables before the
// send goes, and a second click on it, or on its redrawn node, does nothing.
async function agentComponentClick(item, message, slot, node, ev) {
  const view = typeof agentView !== 'undefined' ? agentView : null;
  if (!view || !message.trim()) return;
  const key = agentComponentClickKey(item, slot);
  if (agentComponentClicks.has(key) || node.disabled) return;
  const s = agentComposerRow(view.sessionId);
  const params = { session_id: view.sessionId, text: message, raw: true, command_id: agentComposerNewId() };
  if (agentComposerTurnRunning(view, s)) {
    // Queue is the default; ⌘/Ctrl picks the other mode, steer, while the
    // agent is free to take it. (The composer's Send is the other way round:
    // steer by default, ⌘/Ctrl to queue.) The composer's rule decides, so a
    // harness that can't steer, or has no queue, gets the one it has, and
    // one with neither gets nothing until the turn ends (crow#1873).
    const mode = agentComposerRunningMode(view, s, !(ev && (ev.metaKey || ev.ctrlKey)));
    if (!mode) return;
    params.mode = mode;
  }
  agentComponentSetClick(key, 'sending');
  node.disabled = true;
  node.textContent = AGENT_COMPONENT_STATE_LABELS.sending;
  scheduleAgentRender();
  let result = null;
  try {
    result = await rpc('send', params);
  } catch (e) {
    agentComponentSetClick(key, null);
    if (agentView === view) {
      view.sendError = 'Couldn’t send: ' + ((e && e.message) || String(e));
      renderAgentSendState();
      scheduleAgentRender();
    }
    return;
  }
  // Queued: crowd's queue holds it now (agentComposerSent shows it at once),
  // and the button reads Queued from there; removed from the queue, it can
  // be pressed again. A queue entry without an id stays Queued here.
  if (result && result.queued && result.queue_id) agentComponentSetClick(key, null);
  else agentComponentSetClick(key, result && result.queued ? 'queued' : 'sent');
  if (agentView !== view) return;
  view.stuck = true;
  if (view.sendError) {
    view.sendError = null;
    renderAgentSendState();
  }
  if (typeof agentComposerSent === 'function') agentComposerSent(view, { text: message }, result);
  scheduleAgentRender();
}
