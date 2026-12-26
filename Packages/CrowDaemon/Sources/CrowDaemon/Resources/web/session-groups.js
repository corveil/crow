'use strict';
// Crow web UI — Session groups in the sidebar (crow#1826), behind the
// `threads.groups` trial flag.
//
// Inside each status section, every group with members there draws as a
// collapsible heading above the section's ungrouped rows, its members under
// it. A group with members in two sections has a heading in each, and each
// heading folds on its own: this browser remembers the folded ones
// (GROUPS_COLLAPSED_KEY), and a new heading starts open. A folded heading
// shows its member count and its most urgent member's pill, and the session
// you have open stays visible under it.
//
// crowd places sessions in groups (by parent and by epic) and keeps the groups
// in store.json; `list-sessions` carries each row's `group_id` and the groups
// (`groups`: id, name, origin), and the flag's state (`flags`), so `crow flag
// on|off threads.groups` and `crow group …` show within one poll. With the flag
// off none of this draws, and the sidebar is as it was. The row menu, the
// heading menu and the multi-select bar change groups through the same RPCs as
// `crow group`.

const GROUPS_FLAG_KEY = 'threads.groups';
let threadsGroupsOn = false;
// `groups` from the last `list-sessions`: [{ id, name, origin }], oldest first.
let sessionGroupList = [];
const GROUPS_COLLAPSED_KEY = 'crow.sidebar.groupsCollapsed';
// Folded headings, as `section|groupId`.
const groupsCollapsed = (() => {
  try {
    const raw = JSON.parse(localStorage.getItem(GROUPS_COLLAPSED_KEY) || '[]');
    return new Set(Array.isArray(raw) ? raw.filter((k) => typeof k === 'string') : []);
  } catch (_) { return new Set(); }
})();

function saveGroupsCollapsed() {
  try {
    if (groupsCollapsed.size) localStorage.setItem(GROUPS_COLLAPSED_KEY, JSON.stringify([...groupsCollapsed]));
    else localStorage.removeItem(GROUPS_COLLAPSED_KEY);
  } catch (_) { /* private mode: it holds for this page */ }
}

function groupHeadingKey(section, groupId) { return section + '|' + groupId; }

function isGroupCollapsed(section, groupId) {
  return groupsCollapsed.has(groupHeadingKey(section, groupId));
}

function setGroupCollapsed(section, groupId, collapsed) {
  const key = groupHeadingKey(section, groupId);
  if (collapsed) groupsCollapsed.add(key); else groupsCollapsed.delete(key);
  saveGroupsCollapsed();
  renderSidebar();
}

// Take in `groups` and the flag from a `list-sessions` reply. Forgets folded
// headings of groups that are gone, so a group made later starts open.
function applySessionGroups(flagOn, groups) {
  threadsGroupsOn = !!flagOn;
  sessionGroupList = Array.isArray(groups)
    ? groups.filter((g) => g && typeof g.id === 'string' && typeof g.name === 'string')
    : [];
  const ids = new Set(sessionGroupList.map((g) => g.id));
  let pruned = false;
  for (const key of [...groupsCollapsed]) {
    if (!ids.has(key.slice(key.lastIndexOf('|') + 1))) { groupsCollapsed.delete(key); pruned = true; }
  }
  if (pruned) saveGroupsCollapsed();
}

function sessionGroupById(id) {
  return sessionGroupList.find((g) => g.id === id) || null;
}

// The group a row draws under, or null: none while the flag is off, and none
// for a `group_id` the groups list doesn't name.
function sessionGroupOf(s) {
  if (!threadsGroupsOn || !s || !s.group_id) return null;
  return sessionGroupById(s.group_id);
}

// One section's rows, split: each group with members here, in the order its
// first member appears (so the section's own order, newest first under
// `threads.inbox`, carries over), then the ungrouped rows.
function splitSectionByGroup(rows) {
  const byId = new Map();
  const groups = [];
  const ungrouped = [];
  for (const s of rows) {
    const group = sessionGroupOf(s);
    if (!group) { ungrouped.push(s); continue; }
    let entry = byId.get(group.id);
    if (!entry) {
      entry = { group, rows: [] };
      byId.set(group.id, entry);
      groups.push(entry);
    }
    entry.rows.push(s);
  }
  return { groups, ungrouped };
}

// A section's rows in the order the sidebar draws them: each group's members,
// then the ungrouped rows (the rows as given while the flag is off). Folded
// members are listed too. The switcher's sidebar order follows it, as it
// follows the sections (CROW-1294, crow#1813).
function sectionRowsInGroupOrder(rows) {
  if (!threadsGroupsOn) return rows;
  const { groups, ungrouped } = splitSectionByGroup(rows);
  return groups.flatMap((g) => g.rows).concat(ungrouped);
}

// ---- A folded heading's pill ----------------------------------------------

// The order sdkStatusPill decides in: a request (an approval or a plan, then
// a question), Working, then the red states, then a parent waiting on its
// children (crow#1830), then an unseen completion. A child that needs you
// outranks its parent's Waiting on N, so a folded parent group says so.
const GROUP_PILL_RANK = {
  plan: 0, approval: 0, question: 1, working: 2, exited: 3, usage_limit: 4, failed: 5, review_failed: 5,
  waiting_children: 6, completed: 7,
};
// A folded section's order: the red states come ahead of Working, so a
// section with one session failed and another working says Failed.
const SECTION_PILL_RANK = Object.assign({}, GROUP_PILL_RANK, { working: 5.5 });

// The pill for a row's `attention`, or null. An exited agent's is stale.
function attentionPill(s) {
  if (!s.attention || agentExited(s)) return null;
  const inbox = threadsInboxOn;
  if (s.attention === 'question') {
    return inbox
      ? { kind: 'question', label: 'Needs you', color: 'var(--orange)', pulse: true, title: 'Needs you: the agent asked you a question' }
      : { kind: 'question', label: 'Awaiting input', color: 'var(--blue)', pulse: true, title: 'The agent asked you a question' };
  }
  return { kind: 'approval', label: inbox ? 'Needs you' : 'Pending approval', color: 'var(--orange)', pulse: true,
    title: 'Waiting for you to approve a tool' };
}

// A member's state as sdkStatusPill names it, for a terminal row too. An open
// session that isn't active (In review, Paused) says all of them but Working
// and an unseen completion, which its own row doesn't draw. One that is over
// says only that its review failed: a request it left behind is stale.
function groupMemberPill(s) {
  if (!s || s.kind === 'manager') return null;
  if (reviewPromptStopped(s)) {
    return { kind: 'question', label: 'Needs you', color: 'var(--orange)', pulse: true, title: s.review_prompt_stop.message };
  }
  if (isTerminal(s)) {
    return s.review_failure
      ? { kind: 'review_failed', label: 'Review failed', color: 'var(--red)',
        title: s.review_failure + '.\nNo verdict was posted. Start the review again.' }
      : null;
  }
  const pill = s.agent_runtime === 'sdk' ? sdkStatusPill(s) : terminalMemberPill(s);
  if (s.status === 'active') return pill;
  return pill && pill.kind !== 'working' && pill.kind !== 'completed' ? pill : attentionPill(s);
}

function terminalMemberPill(s) {
  if (agentExited(s)) return { kind: 'exited', label: 'Agent exited', color: 'var(--red)', title: 'The agent is not running' };
  if (s.attention) return attentionPill(s);
  if (s.usage_limit) return { kind: 'usage_limit', label: usageLimitLabel(s.usage_limit), color: 'var(--red)' };
  if (readsWorking(s, Date.now())) return { kind: 'working', label: 'Working', color: 'var(--green)', pulse: true, title: 'Working' };
  return null;
}

// The most urgent member's pill, or null when none has one. Ties go to the
// first in the section's order. The heading draws no Working timer.
function groupPill(rows, ranks = GROUP_PILL_RANK) {
  let best = null;
  let bestRank = Infinity;
  for (const s of rows) {
    const pill = groupMemberPill(s);
    if (!pill) continue;
    const rank = pill.kind in ranks ? ranks[pill.kind] : 99;
    if (rank < bestRank) { best = pill; bestRank = rank; }
  }
  return best && Object.assign({}, best, { since: null });
}

// ---- Headings -------------------------------------------------------------

// What a folded heading's pill draws, for its node's signature. Not its
// tooltip, which is `doing_now` for a working SDK session: patchHeading sets
// that on the kept node, as patchSessionRow does a row's (crow#1858).
function pillSignature(pill) {
  return pill ? [pill.kind, pill.label, pill.color, !!pill.pulse] : null;
}

function patchHeading(head, pill) {
  const node = head.querySelector('.sdk-pill');
  const title = (pill && pill.title) || '';
  if (node && node.title !== title) node.title = title;
}

// A heading whose shape is unchanged is updated in place (domMorph), so its
// toggle keeps its focus and a press on it when a count or a pill changes.
// Its handlers stay the ones it was built with: they read the folded state
// when clicked. Select-all closes over its ids, so those are in the shape.
function headingShape(selection) {
  return selection ? 'select' + JSON.stringify(selection) : 'open';
}

// What a heading draws, for its node's signature in sidebarPlan.
function groupHeadingSignature(section, group, rows, collapsed, pill, selection) {
  return JSON.stringify([
    section, group.name, rows.length, collapsed,
    pillSignature(pill),
    selection,
  ]);
}

function groupHeading(section, group, rows, collapsed, pill) {
  const head = el('div', 'group-heading' + (collapsed ? ' collapsed' : ''));
  head.dataset.groupId = group.id;
  head.dataset.section = section;
  const toggle = el('button', 'group-toggle');
  toggle.type = 'button';
  toggle.setAttribute('aria-expanded', String(!collapsed));
  toggle.title = (collapsed ? 'Show ' : 'Hide ') + group.name;
  toggle.appendChild(el('span', 'shelf-chevron', collapsed ? '▸' : '▾'));
  toggle.appendChild(el('span', 'group-name', group.name));
  const count = el('span', 'group-count', String(rows.length));
  count.title = rows.length + (rows.length === 1 ? ' session' : ' sessions');
  toggle.appendChild(count);
  if (collapsed && pill) toggle.appendChild(sdkPillNode(pill));
  toggle.onclick = (e) => {
    e.stopPropagation();
    setGroupCollapsed(section, group.id, !isGroupCollapsed(section, group.id));
  };
  head.appendChild(toggle);
  if (selectionMode) head.appendChild(selectAllButton(rows.map((s) => s.id)));
  const more = el('button', 'group-more', '⋯');
  more.type = 'button';
  more.title = 'Group actions';
  more.setAttribute('aria-label', 'Group actions for ' + group.name);
  more.onclick = (e) => {
    e.stopPropagation();
    const r = more.getBoundingClientRect();
    showGroupHeadingMenu({ preventDefault() {}, clientX: r.left, clientY: r.bottom + 2 }, group);
  };
  head.appendChild(more);
  head.oncontextmenu = (e) => showGroupHeadingMenu(e, group);
  attachLongPress(head, (x, y) => showGroupHeadingMenu({ preventDefault() {}, clientX: x, clientY: y }, group));
  return head;
}

function showGroupHeadingMenu(e, group) {
  if (e && e.preventDefault) e.preventDefault();
  closeContextMenu();
  const current = sessionGroupById(group.id) || group;
  const menu = el('div', 'ctx-menu');
  const items = [
    { label: 'Rename group…', action: () => renameSessionGroup(current) },
    { label: 'Delete group', danger: true, action: () => deleteSessionGroup(current) },
  ];
  for (const it of items) {
    const item = el('div', 'ctx-item' + (it.danger ? ' ctx-danger' : ''), it.label);
    item.onclick = (ev) => { ev.stopPropagation(); closeContextMenu(); it.action(); };
    menu.appendChild(item);
  }
  placeContextMenu(menu, e.clientX, e.clientY);
}

// Mount `menu` at (x, y), kept on screen, and arm its outside-click close.
function placeContextMenu(menu, x, y) {
  document.body.appendChild(menu);
  const left = Math.min(x || 16, window.innerWidth - menu.offsetWidth - 8);
  const top = Math.min(y || 80, window.innerHeight - menu.offsetHeight - 8);
  menu.style.left = Math.max(4, left) + 'px';
  menu.style.top = Math.max(4, top) + 'px';
  armContextMenuClose();
}

// ---- Changing groups ------------------------------------------------------

// Run a `group-*` RPC, then repaint from a fresh `list-sessions`. Returns the
// reply, or null when it failed (the failure is shown).
async function sessionGroupRPC(method, params) {
  try {
    const res = await rpc(method, params);
    await refreshSessions();
    return res;
  } catch (e) {
    alertModal(method + ' failed: ' + (e.message || e));
    return null;
  }
}

async function renameSessionGroup(group) {
  const name = await textPrompt('Rename group', group.name, { okLabel: 'Rename' });
  if (name == null || !name.trim() || name.trim() === group.name) return;
  await sessionGroupRPC('group-rename', { group_id: group.id, name: name.trim() });
}

async function deleteSessionGroup(group) {
  if (!await confirmModal('Delete the group "' + group.name + '"? Its sessions stay: they leave the group, '
    + 'and Crow won\'t group them again.', { title: 'Delete group', okLabel: 'Delete', danger: true })) return;
  await sessionGroupRPC('group-delete', { group_id: group.id });
}

// Put `ids` in a group, made first when `groupId` is null. True when it worked.
async function addSessionsToGroup(ids, groupId) {
  let target = groupId;
  if (!target) {
    const name = await textPrompt('New group', '', { okLabel: 'Create', placeholder: 'Group name' });
    if (name == null || !name.trim()) return false;
    try {
      const made = await rpc('group-create', { name: name.trim() });
      target = made && made.group && made.group.id;
    } catch (e) {
      alertModal('group-create failed: ' + (e.message || e));
      return false;
    }
    if (!target) return false;
  }
  return !!(await sessionGroupRPC('group-add', { group_id: target, session_ids: ids }));
}

// The groups to offer `ids`, then New group…, and Remove from group when one
// of them is in a group. `opts.onDone` runs after a change that worked.
function openGroupPicker(ids, anchor, opts) {
  const o = opts || {};
  const list = (ids || []).filter(Boolean);
  if (!list.length) return;
  const inGroups = new Set(list.map((id) => {
    const s = sessions.find((x) => x.id === id);
    return s && sessionGroupOf(s) ? s.group_id : null;
  }).filter(Boolean));
  closeContextMenu();
  const menu = el('div', 'ctx-menu group-picker');
  const choose = (fn) => async (ev) => {
    ev.stopPropagation();
    closeContextMenu();
    if (await fn() && o.onDone) o.onDone();
  };
  for (const g of sessionGroupList) {
    // Moving one session: its own group isn't a choice.
    if (list.length === 1 && inGroups.has(g.id)) continue;
    const item = el('div', 'ctx-item', g.name);
    item.onclick = choose(() => addSessionsToGroup(list, g.id));
    menu.appendChild(item);
  }
  if (menu.childElementCount) menu.appendChild(el('div', 'ctx-sep'));
  const make = el('div', 'ctx-item', 'New group…');
  make.onclick = choose(() => addSessionsToGroup(list, null));
  menu.appendChild(make);
  if (inGroups.size) {
    const out = el('div', 'ctx-item', 'Remove from group');
    out.onclick = choose(async () => !!(await sessionGroupRPC('group-remove', { session_ids: list })));
    menu.appendChild(out);
  }
  const rect = anchor && anchor.getBoundingClientRect ? anchor.getBoundingClientRect() : null;
  placeContextMenu(menu, rect ? rect.left : 16, rect ? rect.bottom + 4 : 80);
}

function sessionRowNode(id) {
  return Array.from(document.querySelectorAll('#sidebar .session-row'))
    .find((n) => n.dataset.sessionId === id) || null;
}

// The row menu's group items: Add to group… for a session in none, Move to
// group… and Remove from group for one in a group. None for a Manager, or
// while the flag is off.
function groupMenuItems(s) {
  if (!threadsGroupsOn || !s || s.kind === 'manager') return [];
  if (!sessionGroupOf(s)) {
    return [{ label: 'Add to group…', action: () => openGroupPicker([s.id], sessionRowNode(s.id)) }];
  }
  return [
    { label: 'Move to group…', action: () => openGroupPicker([s.id], sessionRowNode(s.id)) },
    { label: 'Remove from group', action: () => sessionGroupRPC('group-remove', { session_ids: [s.id] }) },
  ];
}

// The multi-select bar's Group button: every ticked session but Managers.
function groupSelectedSessions(anchor) {
  const ids = [...selectedSessionIDs].filter((id) => {
    const s = sessions.find((x) => x.id === id);
    return s && s.kind !== 'manager';
  });
  if (!ids.length) {
    alertModal('Managers aren\'t grouped: tick a work session, a review or a job.');
    return;
  }
  openGroupPicker(ids, anchor, {
    onDone: () => {
      selectionMode = false;
      selectedSessionIDs.clear();
      renderSidebar();
    },
  });
}
