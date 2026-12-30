'use strict';
// Crow web UI — Session context menus, long-press, agent handoff, sessionAction.
// Extracted from sidebar.js (CROW-1238).

// ---------------------------------------------------------------------------
// Session right-click context menu (custom — suppresses the browser default).
// ---------------------------------------------------------------------------
// The outside-click closer, held module-level so closeContextMenu can remove it.
// Registered NOT as { once: true } on purpose: a click *inside* a menu that
// stopPropagations never reaches document, so
// a once-listener would stay armed with no menu on screen — and the next
// menu-open's own click would then bubble to it and tear the fresh menu straight
// back down. Tying the listener's lifetime to closeContextMenu instead of to
// "some outside click eventually happens" fixes that for all six menu sites
// (review, CROW-909).
let _ctxMenuCloser = null;
function closeContextMenu() {
  const m = document.querySelector('.ctx-menu');
  if (m) m.remove();
  if (_ctxMenuCloser) {
    document.removeEventListener('click', _ctxMenuCloser);
    _ctxMenuCloser = null;
  }
}
// Arm the outside-click close one tick out (so the opening click itself doesn't
// immediately close the menu). Shared by every menu opener; the deferred arm
// also means a listener still pending from a prior menu fires against an empty
// document before this one registers.
function armContextMenuClose() {
  setTimeout(() => {
    _ctxMenuCloser = closeContextMenu;
    document.addEventListener('click', _ctxMenuCloser);
  }, 0);
}

// Right-click a board card → a small menu to copy its link(s). Pass an array of
// { label, url }; entries with no url are dropped. Reuses ctx-menu styling,
// positioned at the cursor like showSessionMenu.
function showCardMenu(e, items) {
  e.preventDefault();
  closeContextMenu();
  const links = (items || []).filter((it) => it && it.url);
  if (!links.length) return;
  const menu = el('div', 'ctx-menu');
  for (const it of links) {
    const item = el('div', 'ctx-item', it.label);
    item.onclick = (ev) => { ev.stopPropagation(); closeContextMenu(); copyToClipboard(it.url); };
    menu.appendChild(item);
  }
  document.body.appendChild(menu);
  const x = Math.min(e.clientX, window.innerWidth - menu.offsetWidth - 8);
  const y = Math.min(e.clientY, window.innerHeight - menu.offsetHeight - 8);
  menu.style.left = Math.max(4, x) + 'px';
  menu.style.top = Math.max(4, y) + 'px';
  armContextMenuClose();
}

// Clipboard with a legacy fallback (execCommand) for non-secure contexts where
// navigator.clipboard is unavailable.
function copyToClipboard(text) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).catch(() => fallbackCopy(text));
  } else {
    fallbackCopy(text);
  }
}
function fallbackCopy(text) {
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.style.position = 'fixed';
  ta.style.opacity = '0';
  document.body.appendChild(ta);
  ta.select();
  try { document.execCommand('copy'); } catch (_) { /* best effort */ }
  document.body.removeChild(ta);
}

function showSessionMenu(e, s) {
  e.preventDefault();
  closeContextMenu();
  const menu = el('div', 'ctx-menu');
  for (const it of sessionMenuItems(s)) {
    if (it.sep) { menu.appendChild(el('div', 'ctx-sep')); continue; }
    const item = el('div', 'ctx-item' + (it.danger ? ' ctx-danger' : ''), it.label);
    item.onclick = (ev) => { ev.stopPropagation(); closeContextMenu(); it.action(); };
    menu.appendChild(item);
  }
  if (!menu.childElementCount) return; // nothing actionable for this session
  document.body.appendChild(menu);
  const x = Math.min(e.clientX, window.innerWidth - menu.offsetWidth - 8);
  const y = Math.min(e.clientY, window.innerHeight - menu.offsetHeight - 8);
  menu.style.left = Math.max(4, x) + 'px';
  menu.style.top = Math.max(4, y) + 'px';
  armContextMenuClose();
}

// Long-press → context-menu bridge for touch devices. Fires `handler(x, y)` at
// the touch point after ~500ms if the finger hasn't moved (a scroll/drag past a
// small threshold cancels it), then swallows the trailing click so the row
// isn't also selected. Desktop right-click keeps its own oncontextmenu path.
function attachLongPress(node, handler) {
  let timer = null, sx = 0, sy = 0, fired = false;
  const clear = () => { if (timer) { clearTimeout(timer); timer = null; } };
  node.addEventListener('touchstart', (e) => {
    if (e.touches.length !== 1) { clear(); return; }
    fired = false;
    sx = e.touches[0].clientX;
    sy = e.touches[0].clientY;
    clear();
    timer = setTimeout(() => { fired = true; timer = null; handler(sx, sy); }, 500);
  }, { passive: true });
  node.addEventListener('touchmove', (e) => {
    if (!timer) return;
    const t = e.touches[0];
    if (Math.abs(t.clientX - sx) > 10 || Math.abs(t.clientY - sy) > 10) clear();
  }, { passive: true });
  node.addEventListener('touchend', (e) => {
    clear();
    if (fired) { e.preventDefault(); fired = false; } // swallow the emulated click
  });
  node.addEventListener('touchcancel', clear, { passive: true });
}

// The PR URL for a session, from its stored links or the live PR surface.
function prUrlForSession(s) {
  const link = (s.links || []).find((l) => l.type === 'pr');
  if (link && link.url) return link.url;
  const live = liveFor(s.id).pr_link;
  return live && live.url ? live.url : null;
}

// The per-session MCP opt-out (CROW-1562): with this set, no MCP client can
// type into the session (sessions:prompt) or change its status
// (sessions:status, CROW-1564). Only here and `crow set-mcp-writes-blocked`
// change it; no MCP tool can.
function mcpWritesMenuItem(s) {
  const blocked = !!s.mcp_writes_blocked;
  return {
    label: blocked ? 'Allow MCP writes' : 'Block MCP writes',
    action: () => sessionAction('set-mcp-writes-blocked', s.id, { blocked: !blocked }),
  };
}

// Menu items mirror the desktop sessionContextMenu, gated by kind/status/provider/PR.
// Mount `menu` at (x, y), kept on screen, and arm its outside-click close.
function placeContextMenu(menu, x, y) {
  document.body.appendChild(menu);
  const left = Math.min(x || 16, window.innerWidth - menu.offsetWidth - 8);
  const top = Math.min(y || 80, window.innerHeight - menu.offsetHeight - 8);
  menu.style.left = Math.max(4, left) + 'px';
  menu.style.top = Math.max(4, top) + 'px';
  armContextMenuClose();
}

// The one way to finish a session (crow#1987), null for a Manager, which has
// no end but Delete, and for one that is finished already. A review that failed
// is completed, and finishing it says you have seen that.
function canFinishSession(s) {
  return !!s && s.kind !== 'manager' && (!isTerminal(s) || hasNeed(s, 'review_failed'));
}

// Whether finishing it can close its issue too: it has one that isn't known to
// be closed. A review's ticket isn't its own.
function finishClosesTicket(s) {
  return !!s.ticket_url && s.kind !== 'review' && s.ticket_state !== 'closed' && !isTerminal(s);
}

// Finish a session. With an open issue it asks whether to close that too, so
// there is one Finish and not two. Reopen undoes the session's half of it.
async function finishSession(s) {
  if (!finishClosesTicket(s)) { await sessionAction('complete-session', s.id); await refreshSessions(); return; }
  const closes = s.provider === 'github' || s.provider === 'gitlab';
  const body = el('div', 'finish-dialog');
  const label = el('label', 'finish-close-ticket');
  const cb = el('input');
  cb.type = 'checkbox';
  label.append(cb, document.createTextNode((closes ? ' Close ' : ' Mark done: ') + (s.ticket_badge || 'its issue') + ' too'));
  body.append(el('div', 'finish-what', 'It moves to Done. Its worktree and terminals stay until it is deleted.'), label);
  if (!await modalDialog({ title: 'Finish ' + s.name, body, okLabel: 'Finish' })) return;
  await sessionAction(cb.checked ? 'mark-issue-done' : 'complete-session', s.id);
  await refreshSessions();
}

// What finishes a session or brings it back, and what sets it aside: the
// header's buttons and the menu's first items are these same ones.
function sessionStateItems(s) {
  const items = [];
  if (canFinishSession(s)) items.push({ label: 'Finish', icon: 'check', action: () => finishSession(latestSession(s)) });
  else if (s.kind !== 'manager' && isTerminal(s)) {
    items.push({ label: 'Reopen', icon: 'uturn', action: async () => { await sessionAction('set-session-active', s.id); await refreshSessions(); } });
  }
  for (const it of snoozeMenuItems(s)) items.push(Object.assign({ icon: 'clock' }, it));
  return items;
}

// Delete is for a finished session, and for a Manager, which never finishes.
// Finish an open one first; the sidebar's select mode deletes any.
function canDeleteSession(s) { return s.kind === 'manager' || isTerminal(s); }

function sessionMenuItems(s) {
  const items = [];
  const manager = s.kind === 'manager';
  const prUrl = prUrlForSession(s);
  // Copy items first: the links a session has, and its id on every one, the
  // UUID the `crow` CLI takes as --session.
  if (s.ticket_url) items.push({ label: 'Copy issue link', action: () => copyToClipboard(s.ticket_url) });
  if (prUrl) items.push({ label: 'Copy PR link', action: () => copyToClipboard(prUrl) });
  items.push({ label: 'Copy session ID', action: () => copyToClipboard(s.id) });
  items.push({ sep: true });
  const state = sessionStateItems(s);
  if (state.length) items.push(...state, { sep: true });
  // In the menu, not only behind the header's double-click, so it works on
  // touch (crow#1987).
  items.push({ label: 'Rename', action: () => renameSession(s.id, latestSession(s).name) });
  // Org-goal tagging (#723) — any non-manager session can ladder its work up to
  // an org KPI/goal. Managers are excluded from PR/issue tracking, so no goal.
  if (!manager) {
    items.push({ label: s.org_goal ? 'Edit org goal…' : 'Set org goal…', action: () => setSessionGoal(s.id, s.org_goal) });
    if (s.org_goal) items.push({ label: 'Clear org goal', action: () => clearSessionGoal(s.id) });
  }
  items.push({ sep: true });
  // The ticket's board column. The session stays where it is in the sidebar.
  if (!manager && s.kind !== 'review' && s.status === 'active' && s.ticket_url && s.can_set_project_status) {
    items.push({ label: 'Move ticket to In Review', action: () => sessionAction('mark-in-review', s.id) });
  }
  // Retention deletes completed and archived sessions, and Lock keeps one. A
  // review can be locked once it is finished (CROW-1304).
  if (!manager && (s.kind !== 'review' || isTerminal(s))) {
    items.push({ label: s.locked ? 'Unlock' : 'Lock', action: () => sessionAction('set-locked', s.id, { locked: !s.locked }) });
  }
  // Every session gets the MCP opt-out (CROW-1562), the primary Manager too:
  // send_prompt never reaches it, but answer_question can.
  items.push(mcpWritesMenuItem(s));
  const webhook = webhookMenuItem(s);
  if (webhook) items.push(webhook);
  // Mid-session agent switch when credits run out (CROW-627, CROW-1283). The
  // primary Manager stays on Settings + restart, so it never gets this item.
  if (!(manager && s.is_primary_manager)) {
    items.push({ label: 'Switch agent…', action: () => openHandoffAgentMenu(s, null) });
  }
  // Move the conversation between the terminal and the SDK runtime (crow#1624,
  // crow#1634, crow#1635), the primary Manager's included.
  const runtimeItem = typeof runtimeSwitchMenuItem === 'function' ? runtimeSwitchMenuItem(s) : null;
  if (runtimeItem) items.push(runtimeItem);
  if (canDeleteSession(s)) {
    items.push({ sep: true });
    items.push({ label: 'Delete', danger: true, action: () => deleteSession(s.id, s.name) });
  }
  return items;
}

async function handoffAgent(sessionId, agentKind) {
  try {
    await rpc('handoff-agent', { session_id: sessionId, agent_kind: agentKind });
    await refreshSessions();
    if (selectedId === sessionId) {
      renderHeader(sessions.find((x) => x.id === sessionId));
      await refreshTerminals();
    }
  } catch (e) {
    alertModal('Switch agent failed: ' + (e.message || e));
  }
}

// Pick a different coding agent for an existing work/job session (CROW-627).
// Uses the list-agents ctx-menu pattern (as the new-Manager dialog does), with the
// #879 surface-but-disable treatment: off-PATH agents show as disabled rows
// (handing off to one only fails server-side with a raw internal error).
async function openHandoffAgentMenu(session, anchorEl) {
  let agents = [];
  try { const r = await rpc('list-agents'); agents = (r && r.agents) || []; } catch (_) { /* app down */ }
  const others = agents.filter((a) => a.kind && a.kind !== session.agent_kind);
  // Keep the honest empty-state: if no *other* agent is actually installed, say
  // so instead of listing rows that can only fail (#879). Off-PATH others don't
  // count as somewhere you can switch to.
  if (!others.some((a) => a.available !== false)) {
    alertModal('No other coding agents are available. Install Cursor, Codex, OpenCode, Grok Build, or Muse Code to switch.');
    return;
  }
  closeContextMenu();
  const menu = el('div', 'ctx-menu');
  for (const a of others) {
    const enabled = a.available !== false;
    const label = 'Hand off to ' + (a.name || a.kind) + (enabled ? '' : '   (not installed)');
    const item = el('div', 'ctx-item' + (enabled ? '' : ' disabled'), label);
    if (enabled) {
      item.onclick = (ev) => { ev.stopPropagation(); closeContextMenu(); handoffAgent(session.id, a.kind); };
    } else {
      item.title = agentUnavailableHint(a);
      // Info-only: never launch a handoff that can only fail, never close the menu.
      item.onclick = (ev) => { ev.stopPropagation(); };
    }
    menu.appendChild(item);
  }
  document.body.appendChild(menu);
  const rect = (anchorEl && anchorEl.getBoundingClientRect)
    ? anchorEl.getBoundingClientRect()
    : { left: 16, bottom: 80, top: 80 };
  const x = Math.min(rect.left || 16, window.innerWidth - menu.offsetWidth - 8);
  const y = Math.min((rect.bottom || 80) + 4, window.innerHeight - menu.offsetHeight - 8);
  menu.style.left = Math.max(4, x) + 'px';
  menu.style.top = Math.max(4, y) + 'px';
  armContextMenuClose();
}

// Fire a session RPC from the row menu. A verb can succeed and still not have
// done the whole job: the RPC returns `ok:true` plus an additive `warning`
// (e.g. the PR is set to Ship but the auto-merge watcher is off). That's
// not an error — but staying quiet about it is exactly how #888 happened, so
// surface it. Read generically rather than per-verb: any of these verbs may
// grow a warning, and a special case for one is how the next one gets missed.
// Deliberately a modal and NOT quickAction's terminal line — `term` is the
// SELECTED session's surface while this runs from any row's context menu, so a
// terminal write would land in an unrelated session's scrollback.
async function sessionAction(method, id, extra) {
  // Identity for the advisory this call may raise. A fresh object per call, so a
  // late reply can only ever retract the modal *it* put up.
  const token = {};
  let advisoryUp = false;
  try {
    const res = await rpc(method, Object.assign({ session_id: id }, extra || {}), {
      // Fires only when the response beat us back after the deadline. The
      // advisory below promised this window would update; this is that update.
      onLate: (result, error) => {
        if (!advisoryUp) return;
        advisoryUp = false;
        if (error) {
          // We said "still running"; the daemon has now said it failed. The
          // truth changed — replace the advisory rather than stacking on it.
          dismissModalDialog(token);
          alertModal(method + ' failed: ' + (error.message || error));
          return;
        }
        const dismissed = dismissModalDialog(token);
        // An additive `warning` is information the user still needs even if they
        // already closed the advisory (that omission is #888), so it is shown
        // either way. A clean late success just takes the advisory down.
        const warning = result && typeof result.warning === 'string' ? result.warning : '';
        if (warning) alertModal(warning);
        else if (!dismissed) { /* user moved on and it worked — stay quiet */ }
      },
    });
    if (res && typeof res.warning === 'string' && res.warning) alertModal(res.warning);
  } catch (e) {
    if (e && e.rpcTimeout) {
      // NOT "failed": we stopped waiting, the daemon did not stop working.
      // Saying otherwise invites the user to retry an action that is already in
      // flight — which for `set-autonomy` or `complete-session` is a
      // duplicate write, and for all of them is a lie (#931).
      advisoryUp = true;
      alertModal(
        method + ' is taking longer than expected. It is still running on the daemon — '
        + 'this message will update when it finishes.',
        { title: 'Still running', token });
    } else {
      alertModal(method + ' failed: ' + (e.message || e));
    }
  }
}
