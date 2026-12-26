'use strict';
// Crow web UI — Session context menus, long-press, agent handoff, sessionAction.
// Extracted from sidebar.js (CROW-1238).

// ---------------------------------------------------------------------------
// Session right-click context menu (custom — suppresses the browser default).
// ---------------------------------------------------------------------------
// The outside-click closer, held module-level so closeContextMenu can remove it.
// Registered NOT as { once: true } on purpose: a click *inside* a menu that
// stopPropagations (a notification row, "Clear all") never reaches document, so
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
// The session's merge mode (crow#1817), while the session.autonomy trial flag
// is on for it: full-send (Crow labels the ready PR and merges it once the
// merge gate passes) or full-stop (only a person merges it). The mode in force
// carries a check mark; `autonomy` is null when the crow:merge label decides.
// "default" clears a mode set on the session, so it follows the ticketless
// default again (or the label, for a session with a ticket).
function autonomyMenuItems(s) {
  if (!s.autonomy_enabled) return [];
  const mark = (mode) => (s.autonomy === mode ? '  ✓' : '');
  const items = [
    { label: 'Merge mode: full-send' + mark('send'), action: () => sessionAction('set-autonomy', s.id, { autonomy: 'send' }) },
    { label: 'Merge mode: full-stop' + mark('stop'), action: () => sessionAction('set-autonomy', s.id, { autonomy: 'stop' }) },
  ];
  if (s.autonomy_set) {
    items.push({ label: 'Merge mode: default', action: () => sessionAction('set-autonomy', s.id, { autonomy: null }) });
  }
  return items;
}

// Settle (crow#1827), while the threads.settle trial flag is on: set the
// session aside as done for now, or bring it back, and keep auto-settle off
// it. Never for the primary Manager, a job run, or a finished session.
function settleMenuItems(s) {
  if (!settleOffered(s)) return [];
  const items = [s.settled_at
    ? { label: 'Unsettle', action: () => unsettleSession(s.id) }
    : { label: 'Settle (done for now)', action: () => settleSession(s) }];
  const auto = s.auto_settle !== false;
  items.push({
    label: auto ? 'Never auto-settle' : 'Allow auto-settle',
    action: () => sessionAction('set-auto-settle', s.id, { enabled: !auto }),
  });
  return items;
}

// What a settle RPC answered, onto the local row, so the sidebar moves it now
// rather than on the next poll.
function applySettleFields(id, res) {
  const s = sessions.find((x) => x.id === id);
  if (!s || !res) return;
  for (const key of ['settled_at', 'unsettled_at', 'auto_settle']) {
    if (key in res) s[key] = res[key];
  }
}

// Settle the session, then offer an Undo for 5 s.
async function settleSession(s) {
  let res;
  try {
    res = await rpc('settle-session', { session_id: s.id });
  } catch (e) {
    alertModal('settle-session failed: ' + (e.message || e));
    return;
  }
  applySettleFields(s.id, res);
  renderSidebar();
  showSettleToast(s);
  refreshSessions();
}

async function unsettleSession(id) {
  let res;
  try {
    res = await rpc('unsettle-session', { session_id: id });
  } catch (e) {
    alertModal('unsettle-session failed: ' + (e.message || e));
    return;
  }
  applySettleFields(id, res);
  renderSidebar();
  refreshSessions();
}

// The Undo toast after a settle (crow#1827): one at a time, gone after
// SETTLE_UNDO_MS or once Undo is clicked, which unsettles the session.
const SETTLE_UNDO_MS = 5000;
let settleToast = null; // { node, timer, id }

function dismissSettleToast() {
  if (!settleToast) return;
  clearTimeout(settleToast.timer);
  settleToast.node.remove();
  settleToast = null;
}

function showSettleToast(s) {
  dismissSettleToast();
  const node = el('div', 'settle-toast');
  node.setAttribute('role', 'status');
  node.appendChild(el('span', 'settle-toast-text', 'Settled ' + s.name));
  const undo = el('button', 'settle-toast-undo', 'Undo');
  undo.type = 'button';
  undo.onclick = (e) => {
    e.stopPropagation();
    dismissSettleToast();
    unsettleSession(s.id);
  };
  node.appendChild(undo);
  document.body.appendChild(node);
  settleToast = { node, timer: setTimeout(dismissSettleToast, SETTLE_UNDO_MS), id: s.id };
}

function sessionMenuItems(s) {
  const items = [];
  const prUrl = prUrlForSession(s);
  // Copy-link items first — available for any session with an issue and/or PR.
  if (s.ticket_url) items.push({ label: 'Copy issue link', action: () => copyToClipboard(s.ticket_url) });
  if (prUrl) items.push({ label: 'Copy PR link', action: () => copyToClipboard(prUrl) });
  if (s.ticket_url || prUrl) items.push({ sep: true });
  // Snooze or unsnooze it (crow#1828), behind the threads.snooze trial flag.
  const snooze = typeof snoozeMenuItems === 'function' ? snoozeMenuItems(s) : [];
  if (snooze.length) items.push(...snooze, { sep: true });
  // Org-goal tagging (#723) — any non-manager session can ladder its work up to
  // an org KPI/goal. Managers are excluded from PR/issue tracking, so no goal.
  if (s.kind !== 'manager') {
    items.push({ label: s.org_goal ? 'Edit org goal…' : 'Set org goal…', action: () => setSessionGoal(s.id, s.org_goal) });
    if (s.org_goal) items.push({ label: 'Clear org goal', action: () => clearSessionGoal(s.id) });
    // Sidebar groups (crow#1826), while the threads.groups flag is on.
    if (typeof groupMenuItems === 'function') items.push(...groupMenuItems(s));
    items.push({ sep: true });
  }
  const hasPR = (s.links || []).some((l) => l.type === 'pr');
  // Not offered once the PR has it (crow#1979).
  const pr = liveFor(s.id).pr;
  const canAddMergeLabel = hasPR && !(pr && pr.has_merge_label);
  if (s.kind === 'manager') {
    // Maintenance actions (restart manager / reload tmux) live in Settings → About;
    // the manager row menu stays minimal: rename and delete.
    items.push({ label: 'Rename', action: () => renameSession(s.id, s.name) });
    // Extra Managers can switch coding agents mid-flight (CROW-1283); the
    // primary Manager stays on Settings + restart, so it never gets this item.
    if (!s.is_primary_manager) {
      items.push({ label: 'Switch agent…', action: () => openHandoffAgentMenu(s, null) });
    }
    // An extra Manager can be settled (crow#1827); settleMenuItems leaves
    // the primary out.
    items.push(...settleMenuItems(s));
    // Every Manager gets the MCP opt-out (CROW-1562). send_prompt never
    // reaches the primary, but answer_question can, so it needs the switch too.
    items.push(mcpWritesMenuItem(s));
    // Move the Manager's conversation between the terminal and the SDK
    // runtime (crow#1634), the primary included.
    const managerRuntime = typeof runtimeSwitchMenuItem === 'function' ? runtimeSwitchMenuItem(s) : null;
    if (managerRuntime) items.push(managerRuntime);
    items.push({ sep: true });
    items.push({ label: 'Delete', danger: true, action: () => deleteSession(s.id, s.name) });
    return items;
  }
  if (s.kind === 'review') {
    if (canAddMergeLabel) items.push({ label: 'Add label crow:merge to PR', action: () => sessionAction('add-merge-label', s.id) });
    // Retention deletes completed and archived sessions. Offer the same
    // Lock/Unlock a work session gets, so a finished review can outlive
    // cleanup.retentionHours (CROW-1304). An in-progress review keeps this
    // shorter menu — it is not eligible until it completes or is archived.
    if (s.status === 'completed' || s.status === 'archived') {
      items.push({ label: s.locked ? 'Unlock' : 'Lock', action: () => sessionAction('set-locked', s.id, { locked: !s.locked }) });
    }
    items.push(...settleMenuItems(s));
    items.push({ label: 'Switch agent…', action: () => openHandoffAgentMenu(s, null) });
    // A review moves between the terminal and the SDK runtime too (crow#1635).
    const reviewRuntimeItem = typeof runtimeSwitchMenuItem === 'function' ? runtimeSwitchMenuItem(s) : null;
    if (reviewRuntimeItem) items.push(reviewRuntimeItem);
    items.push(mcpWritesMenuItem(s));
    items.push({ label: 'Delete', danger: true, action: () => deleteSession(s.id, s.name) });
    return items;
  }
  if (s.status === 'active' && s.ticket_url && s.can_set_project_status) {
    items.push({ label: 'Mark as In Review', action: () => sessionAction('mark-in-review', s.id) });
  }
  if ((s.status === 'active' || s.status === 'inReview') && s.ticket_url) {
    const closes = s.provider === 'github' || s.provider === 'gitlab';
    items.push({ label: closes ? 'Close Issue' : 'Mark Issue Done', action: () => sessionAction('mark-issue-done', s.id) });
  }
  if (s.status === 'active' || s.status === 'inReview') {
    items.push({ label: 'Mark as Completed', action: () => sessionAction('complete-session', s.id) });
  }
  // A full-stop session's PR never gets crow:merge: crowd refuses it (crow#1817).
  if (canAddMergeLabel && s.autonomy !== 'stop') {
    items.push({ label: 'Add label crow:merge to PR', action: () => sessionAction('add-merge-label', s.id) });
  }
  items.push(...autonomyMenuItems(s));
  items.push(...settleMenuItems(s));
  // Catch up (crow#1829), behind the skills.catchUp trial flag: a Manager
  // checks whether this session's work still matters, without messaging it.
  if (typeof catchUpMenuItems === 'function') items.push(...catchUpMenuItems(s));
  items.push({ label: s.locked ? 'Unlock' : 'Lock', action: () => sessionAction('set-locked', s.id, { locked: !s.locked }) });
  items.push(mcpWritesMenuItem(s));
  // Mid-session agent switch when credits run out (CROW-627).
  items.push({ label: 'Switch agent…', action: () => openHandoffAgentMenu(s, null) });
  // Move the conversation between the terminal and the SDK runtime (crow#1624).
  const runtimeItem = typeof runtimeSwitchMenuItem === 'function' ? runtimeSwitchMenuItem(s) : null;
  if (runtimeItem) items.push(runtimeItem);
  items.push({ sep: true });
  items.push({ label: 'Delete', danger: true, action: () => deleteSession(s.id, s.name) });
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
// (e.g. the crow:merge label landed but the auto-merge watcher is off). That's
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
      // flight — which for `add-merge-label` or `complete-session` is a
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

// "In Review" with an in-flight spinner — mirrors native's ProgressView swap
// while `isMarkingInReview` (CROW-749). On success the status transition pushes
// a re-render that drops the button (status leaves `active`); on error we
// restore the button and surface the failure.
async function markInReviewAction(btn, id) {
  if (!btn || btn.disabled) return;
  btn.disabled = true;
  const saved = btn.innerHTML;
  btn.innerHTML = '';
  btn.appendChild(el('span', 'action-spinner'));
  try {
    const res = await rpc('mark-in-review', { session_id: id });
    // The session moved but the board didn't — e.g. GitLab, or a board with no
    // column mapping to In Review (#876). Not an error, but the button's name
    // promises a board move, so say so rather than looking like a clean success.
    if (res && typeof res.warning === 'string' && res.warning) alertModal(res.warning);
    // Leave the button disabled: the ensuing state push re-renders the header.
  } catch (e) {
    btn.disabled = false;
    btn.innerHTML = saved;
    alertModal('mark-in-review failed: ' + (e.message || e));
  }
}
