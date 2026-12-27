'use strict';
// Crow web UI — Session detail header: status chips, org-goal, PR/quick-actions.
// Extracted from session.js (CROW-1257).

// What the header last drew (#1772): `sig` is the session's identity and the
// handler inputs the markup doesn't show, plus the markup itself minus the
// parts that change on their own (the analytics strip and the chat meter);
// `strip` and `stripHTML` are that strip; `first` is a drawn node, to tell
// whether something emptied the header since.
let headerDrawn = null;

// Rebuild the header from scratch. For the paths that changed something the
// header shows (a click, a toggle, a selection) and want it redrawn now.
function renderHeader(s) {
  paintHeader(s, false);
}

// The polls' entry (#1772): `refreshLive` every 4s, the reviews board. A tick
// that changed nothing the header draws leaves its DOM alone, so buttons,
// spinners and the chat meter aren't thrown away and made again on the beat
// (WebKit, every browser on an iPad, shows that as a flicker). Two parts move
// on their own while the agent works, and a tick where only they moved swaps
// just that part: the analytics strip, and the Chat view's context meter.
function renderHeaderIfChanged(s) {
  paintHeader(s, true);
}

// The header's markup for the comparison, with the analytics strip left out
// and the chat meter reduced to its empty slot: those two are compared and
// swapped on their own. `fresh` is put back as it was.
function headerMarkup(fresh, strip, meter) {
  const stripAfter = strip ? strip.nextSibling : null;
  if (strip) strip.remove();
  let slot = null;
  if (meter) {
    slot = meter.cloneNode(false);
    slot.removeAttribute('hidden');
    meter.replaceWith(slot);
  }
  const markup = fresh.innerHTML;
  if (slot) slot.replaceWith(meter);
  if (strip) fresh.insertBefore(strip, stripAfter);
  return markup;
}

function paintHeader(s, ifChanged) {
  const root = document.getElementById('detail-header');
  if (!root) return;
  if (!s) { root.innerHTML = ''; headerDrawn = null; return; }
  // Build off-screen, then compare. Building is cheap; it's replacing what's
  // on screen that shows.
  const fresh = document.createElement('div');
  buildHeader(fresh, s);
  const strip = fresh.querySelector(':scope > .analytics-strip');
  const stripHTML = strip ? strip.outerHTML : '';
  const meter = fresh.querySelector('.chat-header-meter');
  const markup = headerMarkup(fresh, strip, meter);
  const pr = liveFor(s.id).pr;
  const sig = JSON.stringify([s.id, s.agent_kind, s.linked_scratch || null, (pr && pr.head_sha) || null])
    + '\n' + markup;
  const prev = headerDrawn;
  if (ifChanged && prev && prev.sig === sig && prev.first && root.contains(prev.first)) {
    const stripSame = stripHTML === prev.stripHTML;
    const stripSwappable = !!strip && !!prev.strip && root.contains(prev.strip);
    if (stripSame || stripSwappable) {
      // The chat meter is compared with what's on screen, not with what was
      // last drawn: `renderChatMeta` refills it in place when a transcript
      // page lands, so it's usually current already.
      const shown = meter && root.querySelector('.chat-header-meter');
      if (shown && shown.outerHTML !== meter.outerHTML) shown.replaceWith(meter);
      if (!stripSame) {
        prev.strip.replaceWith(strip);
        prev.strip = strip;
        prev.stripHTML = stripHTML;
      }
      return;
    }
    // The strip appeared or went away: redraw the lot below.
  }
  root.innerHTML = '';
  while (fresh.firstChild) root.appendChild(fresh.firstChild);
  headerDrawn = { sig, strip, stripHTML, first: root.firstChild };
}

function buildHeader(root, s) {
  const top = el('div', 'detail-top');
  const nameEl = el('div', 'detail-name', s.name);
  nameEl.title = 'Double-click to rename';
  nameEl.ondblclick = () => renameSession(s.id, s.name);
  top.appendChild(nameEl);
  if (liveFor(s.id).remote_control_active) top.appendChild(rcGlyph());
  const badge = el('span', 'status-badge', s.status);
  badge.style.color = STATUS_COLOR[s.status] || 'var(--text-muted)';
  top.appendChild(badge);
  if (s.is_explore) top.appendChild(el('span', 'explore-badge', 'Exploring'));
  // Terminal | SDK runtime pill for work sessions and Managers (crow#1624,
  // crow#1634, runtime-switch.js).
  const runtimePill = typeof runtimeSwitchControl === 'function' ? runtimeSwitchControl(s) : null;
  if (runtimePill) top.appendChild(runtimePill);
  // An SDK session has its own view (agent-view.js, crow#1626): none of the
  // Chat view's controls, and no terminal Reload or Attach below.
  const sdkView = typeof sessionUsesAgentView === 'function' && sessionUsesAgentView(s);
  if (!sdkView) {
    const chatToggle = typeof chatToggleControl === 'function' ? chatToggleControl() : null;
    if (chatToggle) top.appendChild(chatToggle);
    const autoRead = typeof chatAutoReadControl === 'function' ? chatAutoReadControl() : null;
    if (autoRead) top.appendChild(autoRead);
    const follow = typeof chatFollowControl === 'function' ? chatFollowControl() : null;
    if (follow) top.appendChild(follow);
  }
  root.appendChild(top);

  if (s.ticket_title) root.appendChild(el('div', 'subtle', s.ticket_title));
  // Org-goal tag (#723) — click to edit/clear. Only rendered when tagged; the
  // menu's "Set org goal…" is the entry point for untagged sessions.
  if (s.org_goal) {
    const goalRow = el('div', 'meta meta-goal');
    goalRow.appendChild(el('span', 'goal-badge', '🎯 ' + s.org_goal));
    goalRow.title = 'Org goal — click to edit';
    goalRow.style.cursor = 'pointer';
    goalRow.onclick = (ev) => { ev.stopPropagation(); setSessionGoal(s.id, s.org_goal); };
    root.appendChild(goalRow);
  }
  // Review sessions: surface the PR author. Prefer the live review request
  // (Reviews board), but fall back to the author persisted on the session at
  // review-creation so it still shows when the board is empty (CROW-593).
  const rev = reviewForSession(s.id);
  const reviewAuthor = (rev && rev.author) || s.review_author;
  if (reviewAuthor) root.appendChild(el('div', 'subtle', 'PR by @' + reviewAuthor));
  // A session another of the owner's machines sent here (crow#1824): the
  // Corveil run that started it and who asked.
  if (s.dispatch_run_id) {
    const sent = el('div', 'subtle dispatch-origin',
      'Sent through Corveil dispatch' + (s.dispatch_requested_by ? ' by ' + s.dispatch_requested_by : '')
        + ' · run ' + String(s.dispatch_run_id).slice(0, 8));
    sent.title = 'Corveil dispatch run ' + s.dispatch_run_id;
    root.appendChild(sent);
  }
  // Repo · branch on the left, worktree path pushed to the right (like the desktop).
  if (s.repo || s.branch || s.worktree_path) {
    const metaRow = el('div', 'meta meta-row');
    const left = [];
    if (s.repo) left.push(s.repo);
    if (s.branch) left.push(s.branch);
    if (left.length) metaRow.appendChild(el('span', null, left.join(' · ')));
    if (s.worktree_path) metaRow.appendChild(el('span', 'meta-path', shorten(s.worktree_path)));
    root.appendChild(metaRow);
  }
  root.appendChild(el('div', 'meta', 'Agent: ' + (s.agent_display_name || s.agent_kind || '—')));
  // Chat view: model + context-window meter beside the agent (filled by chat.js).
  if (!sdkView && typeof chatHeaderMeter === 'function') {
    root.lastChild.classList.add('meta-has-meter');
    root.lastChild.appendChild(chatHeaderMeter(s.id));
  }
  // Clickable agent row for non-manager sessions with a worktree (CROW-627).
  if (s.kind !== 'manager' && s.worktree_path) {
    const agentMeta = root.lastChild;
    agentMeta.classList.add('meta-agent');
    agentMeta.title = 'Switch coding agent (handoff)';
    agentMeta.style.cursor = 'pointer';
    agentMeta.onclick = (ev) => { ev.stopPropagation(); openHandoffAgentMenu(s, agentMeta); };
  }

  // Per-session analytics strip (CROW-722): cost / tokens / tools / active time,
  // mirroring the desktop SessionAnalyticsStrip. Sits between the session context
  // rows and the links/actions row.
  renderSessionAnalyticsStrip(s, root);

  // Links + actions on ONE row (issue/PR/repo chips + inline PR status on the
  // left, action buttons trailing) — matching the desktop detail header.
  const links = (s.links || []).slice();
  if (s.ticket_url && !links.some((l) => l.type === 'ticket')) {
    links.unshift({ label: s.ticket_badge || 'Issue', url: s.ticket_url, type: 'ticket' });
  }
  // Add the app's live PR link when it isn't in the stored links (e.g. derived
  // from the linked issue, not persisted).
  const livePr = liveFor(s.id).pr_link;
  if (livePr && !links.some((l) => l.type === 'pr')) {
    links.push({ label: livePr.label, url: livePr.url, type: 'pr' });
  }
  const pr = liveFor(s.id).pr;

  const headerRow = el('div', 'header-row');
  for (const link of links) {
    // Only render http(s) chips — a prompt-injected link (javascript:/data:)
    // must never become a clickable href (review).
    if (!/^https?:\/\//i.test(link.url || '')) continue;
    const chip = document.createElement('a');
    chip.className = 'link-chip link-' + (link.type || 'custom');
    chip.href = link.url;
    chip.target = '_blank';
    chip.rel = 'noopener';
    chip.textContent = (link.type === 'ticket' && s.ticket_badge) || link.label || link.type || 'link';
    headerRow.appendChild(chip);
  }
  if (pr && pr.has_pr) {
    headerRow.appendChild(prStatusInline(pr, liveFor(s.id).auto_merge_state, s.auto_merge,
                                         liveFor(s.id).auto_rebase_state, liveFor(s.id).ci_full));
    const reviewing = reviewingBadge(pr.reviewing_by);
    if (reviewing) headerRow.appendChild(reviewing);
  }
  // Who merges it (crow#1977), and the question an approved Ask me PR asks.
  const merge = typeof mergeSettingHeaderView === 'function' ? mergeSettingHeaderView(s) : null;
  if (merge) {
    headerRow.appendChild(mergeSettingControl(s, merge));
    if (merge.asked) headerRow.appendChild(mergeAskControl(s));
  }
  // Its children's chips, after its own PR (crow#1830): the same chips as its
  // sidebar row, each opening its child.
  const kids = childChips(s);
  if (kids) headerRow.appendChild(kids);

  // Right-aligned action cluster. Managers lead with Mark Scratch Done (when a
  // linked item is still open) and Delete, then Reload. Everyone else leads with
  // Reload, then PR quick-actions and status transitions.
  const actions = el('div', 'actions-cluster');
  // Terminal reload (CROW-979). `reloadTerminal()` was reachable only from the
  // terminal's right-click menu, which a touch device has no way to open — so on a
  // phone the cheap recovery for a corrupted surface didn't exist and the only way
  // out was leaving the session and coming back. Deliberately OUTSIDE the
  // `kind !== 'manager'` guard below: that guard is why a Manager session shows no
  // work-session buttons, and the Manager window is the common CROW-804
  // stuck-surface case (it has no tabs to hang a control off either, #680).
  const reloadBusy = terminalReloadPending;
  const reload = el('button', 'action-btn action-btn-reload', '');
  // Swap the ↻ glyph for the shared spinner ring rather than spinning the button,
  // so the chrome stays put while it turns (the CROW-797 tickets-refresh fix).
  reload.appendChild(reloadBusy ? el('span', 'action-spinner') : el('span', 'reload-glyph', '↻'));
  reload.appendChild(el('span', null, 'Reload'));
  reload.disabled = reloadBusy || !activeTerminal;
  reload.title = reloadBusy
    ? 'Reloading terminal…'
    : (activeTerminal
        ? 'Reload the terminal — reset the view and reconnect'
        : 'No terminal attached');
  reload.onclick = () => reloadTerminalAction();
  // Terminal "Attach file…" on touch (CROW-1587). A phone can't drag a file into
  // the tab, and the long-press menu that carries the same entry is hard to
  // find, so it gets a button here, beside Reload. A mouse has right-click and
  // drop, so desktop keeps the header as it was. CSS hides it in Chat view,
  // whose composer has its own attach button.
  const attachFile = isCoarsePointer() ? actionBtn('Attach', 'paperclip', 'attach', () => openTerminalFilePicker()) : null;
  if (attachFile) {
    attachFile.disabled = !activeTerminal;
    attachFile.title = activeTerminal ? 'Attach a file — its path is pasted into the terminal' : 'No terminal attached';
  }
  // Explore opens a Manager and links the Scratch item to it (CROW-1288).
  // Mark Scratch Done, then Delete, then Reload (CROW-1293). Delete is the
  // same confirm + `deleteSession` path as the row menu — the primary Manager
  // is still offered it, and the daemon's "Cannot delete manager session"
  // comes back through that path. Work sessions linked by `todo work` stay
  // out of this branch; they already have their own completion buttons.
  if (s.kind === 'manager') {
    const scratch = s.linked_scratch;
    const scratchBusy = scratchDoneBusy(s.id, scratch);
    if (scratch && scratch.id && scratch.state !== 'done' && scratchBusy !== 'done') {
      const text = (scratch.text || '').trim();
      let mark;
      if (scratchBusy === 'pending') {
        mark = busyActionBtn('Marking Done…', null);
        mark.title = 'Marking the Scratch item done…';
      } else {
        mark = actionBtn('Mark Scratch Done', 'check', null, () => markScratchDoneAction(s));
        mark.title = text
          ? ('Mark this Scratch item done: ' + text)
          : 'Mark the linked Scratch item done';
      }
      actions.appendChild(mark);
    }
    actions.appendChild(actionBtn('Delete', 'trash', 'danger', () => deleteSession(s.id, s.name)));
  }
  if (!sdkView) {
    actions.appendChild(reload);
    if (attachFile) actions.appendChild(attachFile);
  }
  // A "Merged" button stays until the board refresh drops Merge PR; once it
  // has, forget it so a later PR on this session gets a live button (CROW-1600).
  if (!(pr && pr.has_pr && !pr.is_merged && pr.ready_to_merge)) clearMergedPR(s.id);
  if (pr && pr.has_pr && !pr.is_merged) {
    // Quick-actions dispatch a prompt into the session's managed Claude Code
    // terminal — disable them when there is none (native `canDispatchQuickAction`;
    // CROW-749). `can_dispatch` is absent until the daemon ships it, so treat only
    // an explicit `false` as "no terminal".
    const canDispatch = liveFor(s.id).can_dispatch !== false;
    const qaOpts = { disabled: !canDispatch, title: canDispatch ? '' : 'No managed Claude Code terminal in this session' };
    if (pr.merge === 'conflicting') actions.appendChild(qaButton('Rebase & Fix Conflicts', 'fixConflicts', s.id, 'danger', 'merge', qaOpts));
    if (pr.review === 'changesRequested') {
      // Per-kind split (CROW-757): a reviewer must never modify the branch
      // under review, so review sessions get "Re-review" (re-run the review on
      // the author's latest head; never edits code) instead of "Address Review"
      // (author fixes code + pushes). The daemon also refuses the code-changing
      // actions on review sessions server-side (`dispatchManual` guard).
      if (s.kind === 'review') {
        actions.appendChild(qaButton('Re-review', 'reReview', s.id, 'primary', 'eye', qaOpts));
      } else {
        actions.appendChild(qaButton('Address Review', 'addressChanges', s.id, 'danger', 'pencil', qaOpts));
      }
    }
    if (pr.checks === 'failing') actions.appendChild(qaButton('Fix Checks', 'fixChecks', s.id, 'danger', 'warning', qaOpts));
    if (pr.ready_to_merge) {
      // GitHub merges through the daemon (CROW-1598): no agent turn, so no
      // terminal is needed and the button stays live with the agent exited.
      // The click carries the head this card was built from, so a push since
      // aborts the merge. GitLab (no `can_direct_merge`) keeps the prompt.
      if (liveFor(s.id).can_direct_merge === true) {
        actions.appendChild(mergePRButton(s.id, pr.head_sha || null));
      } else {
        actions.appendChild(qaButton('Merge PR', 'mergePR', s.id, 'primary', 'merge', qaOpts));
      }
    }
  }
  if (s.kind !== 'manager') {
    // Open the primary worktree on the host (native "Open in VS Code" / "Open
    // Terminal"; CROW-749). These launch apps on the daemon host, so they're
    // loopback-gated server-side and only shown to a local-direct session. VS
    // Code additionally needs the `code` CLI installed; both need a worktree.
    if (uiConfig.isLocal && s.worktree_path && uiConfig.vsCodeAvailable) {
      actions.appendChild(actionBtn('Open in VS Code', 'code', null, () => sessionAction('open-in-vscode', s.id)));
    }
    if (uiConfig.isLocal && s.worktree_path) {
      actions.appendChild(actionBtn('Open Terminal', 'terminal', null, () => sessionAction('open-terminal', s.id)));
    }
    // In Review — active + linked ticket + a project-board-capable provider
    // (native `canSetProjectStatus`). In-flight: swap to a spinner until the
    // status transition lands and the re-render drops the button (CROW-749).
    if (s.status === 'active' && s.ticket_url && s.can_set_project_status) {
      actions.appendChild(actionBtn('In Review', 'eye', null, (ev) => markInReviewAction(ev.currentTarget, s.id)));
    }
    if (s.status === 'active' || s.status === 'inReview') {
      actions.appendChild(actionBtn('Mark as Completed', 'check', null, () => sessionAction('complete-session', s.id)));
    }
    if (s.status === 'completed') {
      actions.appendChild(actionBtn('Move to Active', 'uturn', null, () => sessionAction('set-session-active', s.id)));
    }
    actions.appendChild(actionBtn('Delete', 'trash', 'danger', () => deleteSession(s.id, s.name)));
  }
  if (actions.children.length) headerRow.appendChild(actions);
  if (headerRow.children.length) root.appendChild(headerRow);
}

// Per-session analytics strip (CROW-722) — cost / tokens / tools / active time,
// mirroring the desktop SessionAnalyticsStrip. Chips-only: appends nothing when
// there's no analytics (telemetry off, or nothing recorded yet), so absence is
// the empty state. Source (live hook aggregate vs. end-of-session snapshot vs. a
// Manager's current-week rollup) is resolved server-side in list-sessions-live.
// A Manager never ends, so its numbers are week-to-date — the same row as the
// Scorecard's Manager Usage card — and carry `weekStartMillis`, which earns the
// strip a `This week` label so it isn't read as a lifetime total (CROW-1439).
//
// An SDK session whose harness reports no cost (Codex's turns carry usage but
// never `cost_usd`, crow#1873) shows no "Est. cost", from its first turn on:
// its tokens, from what all its turns used when there's no analytics (none
// when the view can't tell the whole session's), and its context window, as
// the composer's meter reads it (agent-view.js agentSessionUsage). Claude's
// keeps the chip, whatever its turns carry. The harness is known from the
// session's agent kind before its view has synced, so the chip never shows
// for a moment either (crow#1873 review).
function renderSessionAnalyticsStrip(s, root) {
  const a = liveFor(s.id).analytics;
  const usage = typeof agentSessionUsage === 'function' ? agentSessionUsage(s.id) : null;
  const noCost = (!!usage && usage.noCost) || (s.agent_runtime === 'sdk'
    && typeof agentHarnessReportsNoCost === 'function' && agentHarnessReportsNoCost(s.id));
  if (!a && !noCost) return;
  const strip = el('div', 'analytics-strip');
  if (!a) {
    if (usage && typeof usage.tokens === 'number') strip.appendChild(statChipEl('Tokens', fmtCount(usage.tokens)));
    appendContextChip(strip, usage && usage.context);
    if (strip.children.length) root.appendChild(strip);
    return;
  }
  if (a.weekStartMillis != null) {
    const label = el('span', 'analytics-window', 'This week');
    label.title = 'Week of ' + new Date(a.weekStartMillis).toLocaleDateString()
      + ' (ISO week, Monday start) — same as the Scorecard\'s Manager Usage card';
    strip.appendChild(label);
  }
  // An API-list-price estimate, not a bill (CROW-1440) — see COST_ESTIMATE_LABEL.
  if (!noCost) strip.appendChild(statChipEl(COST_ESTIMATE_LABEL, fmtCost(a.totalCost), COST_ESTIMATE_TOOLTIP));
  strip.appendChild(statChipEl('Tokens', fmtCount(a.totalTokens)));
  if (noCost) appendContextChip(strip, usage && usage.context);
  strip.appendChild(statChipEl('Tools', String(a.toolCallCount)));
  strip.appendChild(statChipEl('Active', fmtTime(a.activeTimeSeconds)));
  if (a.wallClockDurationSeconds != null) {
    strip.appendChild(statChipEl('Duration', fmtTime(a.wallClockDurationSeconds)));
  }
  if (a.linesAdded || a.linesRemoved) {
    strip.appendChild(statChipEl('Lines', '+' + a.linesAdded + ' −' + a.linesRemoved));
  }
  if (a.compactionCount > 0) {
    strip.appendChild(statChipEl('Compactions', String(a.compactionCount)));
  }
  if (a.apiErrorCount > 0) {
    const chip = statChipEl('Errors', String(a.apiErrorCount));
    chip.classList.add('chip-error');
    strip.appendChild(chip);
  }
  root.appendChild(strip);
}

// "Context 12.3K / 258.4K": the window the conversation fills, when known.
function appendContextChip(strip, context) {
  if (!context || typeof context.used_tokens !== 'number') return;
  const value = fmtCount(context.used_tokens) + (context.window_tokens ? ' / ' + fmtCount(context.window_tokens) : '');
  strip.appendChild(statChipEl('Context', value));
}

// Inline PR status, mirroring the desktop PRStatusDetail. Same glyph/color
// vocabulary as the sidebar row pill (`prBadgeParts`) — spelled out with labels
// here, glyph-only there (CROW-773).
function prStatusInline(pr, am, autoMergeEnabled, ar, ci) {
  const wrap = el('div', 'pr-status-inline');
  if (pr.is_merged) {
    wrap.appendChild(prStatusPart(PR_MERGED_GLYPH));
    return wrap;
  }
  for (const part of [...prChecksParts(pr, ci), prReviewGlyph(pr)]) {
    wrap.appendChild(prStatusPart(part));
  }
  if (pr.merge === 'conflicting') {
    wrap.appendChild(prStatusPart(PR_CONFLICT_GLYPH));
  }
  // Rebase before merge — same ordering rationale as `prBadgeParts`.
  const rebase = prAutoRebaseGlyph(ar);
  if (rebase) wrap.appendChild(prStatusPart(rebase));
  const auto = prAutoMergeGlyph(am, autoMergeEnabled);
  if (auto) wrap.appendChild(prStatusPart(auto));
  return wrap;
}

// One status chip: a monochrome SVG glyph (or geometric char) + its label, both
// tinted `part.color` — the SVG inherits it via currentColor so the checkmark
// matches the text instead of rendering as a black emoji (CROW-802).
function prStatusPart(part) {
  // The CI chip opens the page its place is on (merge-train.js).
  const chip = el(part.href ? 'a' : 'span', 'pr-stat');
  if (part.href) chip.href = part.href;
  chip.style.color = part.color;
  // The daemon's full sentence, when there is one — the chip label is a
  // two-word summary and the reason is the actionable half (#888).
  if (part.detail) chip.title = part.detail;
  chip.appendChild(part.icon ? icon(part.icon, 12) : el('span', 'pr-stat-glyph', part.glyph));
  chip.appendChild(el('span', 'pr-stat-label', part.label));
  return chip;
}

function qaButton(label, action, id, variant, iconName, opts) {
  const btn = el('button', 'action-btn' + (variant ? ' action-' + variant : ''), '');
  if (iconName) btn.appendChild(icon(iconName));
  btn.appendChild(el('span', null, label));
  btn.onclick = () => quickAction(id, action, label);
  // Disabled state (no managed Claude Code terminal to dispatch into) mirrors
  // native's `canDispatchQuickAction` gate; `.action-btn:disabled` styles it.
  if (opts && opts.disabled) btn.disabled = true;
  if (opts && opts.title) btn.title = opts.title;
  return btn;
}

// Busy state for the header actions whose RPC outlives a re-render (CROW-1600).
// `refreshLive` rebuilds the header every 4s and `refreshSessions` every 10s, so
// a spinner set on the clicked button was thrown away within seconds and the
// operator got a live, clickable button back mid-call. The state lives here,
// keyed by session, and `renderHeader` reads it — the `terminalReloadPending`
// pattern. Merge PR: `{ state: 'merging' }` until the RPC settles, then
// `{ state: 'merged', title }` until the board stops offering the merge.
// Mark Scratch Done: `{ scratchId, state: 'pending' | 'done' }`, 'done' holding
// the button off until `linked_scratch` says so too.
const mergePRState = new Map();
const scratchDoneState = new Map();

// The current session object for `id`, re-read so a repaint after an await
// uses what the refresh loops last stored rather than the click-time copy.
function currentSession(id, fallback) {
  return (Array.isArray(sessions) && sessions.find((x) => x.id === id)) || fallback || null;
}

function repaintHeaderFor(id, fallback) {
  if (selectedId !== id) return;
  const s = currentSession(id, fallback);
  if (s) renderHeader(s);
}

// A disabled, grayed-out button with a spinner and a "…ing" label — the
// in-flight face of a header action. Not clickable, so a second tap (or a tap
// on the re-rendered copy) can't send the RPC again.
function busyActionBtn(label, variant) {
  const btn = el('button', 'action-btn action-busy' + (variant ? ' action-' + variant : ''), '');
  btn.appendChild(el('span', 'action-spinner'));
  btn.appendChild(el('span', null, label));
  btn.disabled = true;
  btn.setAttribute('aria-busy', 'true');
  return btn;
}

// 'pending' / 'done' when this session's linked Scratch item has a Mark Scratch
// Done in flight or landed, else null. An entry for another item (the link
// moved) or one the server now reports done is stale and dropped.
function scratchDoneBusy(id, scratch) {
  const entry = scratchDoneState.get(id);
  if (!entry) return null;
  if (entry.state === 'done' && (!scratch || scratch.id !== entry.scratchId || scratch.state === 'done')) {
    scratchDoneState.delete(id);
    return null;
  }
  if (!scratch || scratch.id !== entry.scratchId) return null;
  return entry.state;
}

// Finish the Scratch item this Manager was opened from (CROW-1288).
// `todo-done` is idempotent. While the call runs the button reads "Marking
// Done…" across re-renders; the header drops it as soon as the call lands,
// `refreshSessions` confirms it from `linked_scratch`, and the Scratch board
// refresh updates the sidebar count. A failed call restores the button.
async function markScratchDoneAction(session) {
  const scratch = session && session.linked_scratch;
  if (!scratch || !scratch.id) return;
  if (scratchDoneState.has(session.id)) return;
  const id = session.id;
  scratchDoneState.set(id, { scratchId: scratch.id, state: 'pending' });
  repaintHeaderFor(id, session);
  try {
    await rpc('todo-done', { todo_id: scratch.id });
  } catch (e) {
    scratchDoneState.delete(id);
    repaintHeaderFor(id, session);
    alertModal('Mark Scratch Done failed: ' + (e.message || e));
    return;
  }
  // 'done' keeps the button off until `refreshSessions` brings a
  // `linked_scratch` that agrees; clearing it locally instead would let a copy
  // fetched before the call landed put a live button back.
  scratchDoneState.set(id, { scratchId: scratch.id, state: 'done' });
  repaintHeaderFor(id, session);
  refreshBoard('scratch');
  refreshSessions();
}

// A detail-header action button with a leading icon + click handler.
function actionBtn(label, iconName, variant, onclick) {
  const btn = el('button', 'action-btn' + (variant ? ' action-' + variant : ''), '');
  if (iconName) btn.appendChild(icon(iconName));
  btn.appendChild(el('span', null, label));
  btn.onclick = onclick;
  return btn;
}

// Dispatch a PR quick action: crowd sends its prompt to the session's agent.
// What came of it shows over the view, whichever runtime the session is on
// (crow#1979): the SDK view hides the terminal these lines used to go to. Only
// a prompt that reached the agent says "sent". crowd answers `dispatched:
// false` with a reason when it didn't (#730): `held` when Crow sends it later
// by itself, else refused (no agent terminal, no PR link).
async function quickAction(id, action, label, extra) {
  let res;
  try {
    res = await rpc('quick-action', Object.assign({ session_id: id, action }, extra || {}));
  } catch (e) {
    if (e && e.rpcTimeout) {
      alertModal(label + ' is taking longer than expected. It may still reach the agent.', { title: 'Still running' });
    } else {
      alertModal(label + ' failed: ' + ((e && e.message) || e));
    }
    return;
  }
  if (res && res.dispatched === false) {
    const reason = res.reason || 'no active agent terminal for this session';
    alertModal(label + (res.held ? ' is on hold: ' : " couldn't run: ") + reason + '.',
      { title: res.held ? 'Not sent yet' : 'Not sent' });
    return;
  }
  showNoticeToast(quickActionSentText(id, label));
}

// An SDK session's prompt is a queued message: with a turn running, the agent
// reads it once that turn ends.
function quickActionSentText(id, label) {
  const s = currentSession(id, null);
  const queued = !!s && s.agent_runtime === 'sdk' && s.agent_state === 'working';
  const who = s && id !== selectedId ? s.name : 'the agent';
  return queued ? label + ' sent. ' + (who === 'the agent' ? 'The agent' : who) + ' gets it when its current turn ends.'
    : label + ' sent to ' + who + '.';
}

// The direct Merge PR button, in whichever state `mergePRState` holds for this
// session: live, "Merging…" (disabled, spinner) or "Merged" (disabled).
function mergePRButton(id, headSha) {
  const entry = mergePRState.get(id);
  if (entry && entry.state === 'merging') {
    const btn = busyActionBtn('Merging…', 'primary');
    btn.title = 'Crow is re-checking and merging this PR on GitHub…';
    return btn;
  }
  if (entry && entry.state === 'merged') {
    const btn = el('button', 'action-btn action-primary', '');
    btn.appendChild(icon('check'));
    btn.appendChild(el('span', null, 'Merged'));
    btn.disabled = true;
    btn.title = entry.title || 'Merged';
    return btn;
  }
  const btn = actionBtn('Merge PR', 'merge', 'primary', () => mergePRAction(id, headSha));
  btn.title = 'Merge this PR now. Crow re-checks it on GitHub first; the agent isn\'t involved.';
  return btn;
}

function clearMergedPR(id) {
  const entry = mergePRState.get(id);
  if (entry && entry.state === 'merged') mergePRState.delete(id);
}

// "#12" from the session's PR link label ("PR #12"), or '' when there's none.
function prNumberLabel(id) {
  const live = liveFor(id).pr_link;
  const s = currentSession(id, null);
  const stored = s && (s.links || []).find((l) => l.type === 'pr');
  const label = (live && live.label) || (stored && stored.label) || '';
  const m = /#(\d+)/.exec(label);
  return m ? '#' + m[1] : '';
}

// Merge PR through the daemon (CROW-1598). It re-reads the PR, checks the
// gates and merges pinned to `headSha`, the head this card showed. The button
// reads "Merging…" from the click until the RPC settles, kept in
// `mergePRState` so the 4s header refresh can't hand back a live button
// (CROW-1600). A merge shows "Merged" until the board refresh drops it. A
// refusal or failure says why, and where the agent could still help it offers
// "Ask agent to merge", which sends the old prompt (`via_agent`).
async function mergePRAction(id, headSha) {
  if (mergePRState.has(id)) return;
  mergePRState.set(id, { state: 'merging' });
  repaintHeaderFor(id, null);
  const num = prNumberLabel(id);
  if (term) term.write('\r\n\x1b[33m[crow] Merging PR' + (num ? ' ' + num : '') + '…\x1b[0m\r\n');
  const restore = () => { mergePRState.delete(id); repaintHeaderFor(id, null); };
  let res;
  try {
    const params = { session_id: id, action: 'mergePR' };
    if (headSha) params.head_sha = headSha;
    res = await rpc('quick-action', params);
  } catch (e) {
    restore();
    alertModal('Merge PR failed: ' + (e.message || e));
    return;
  }
  if (!res || res.direct !== true) {
    // An older daemon, or one that took the prompt path after all.
    restore();
    if (res && res.dispatched === false) {
      alertModal("Merge PR couldn't run: " + (res.reason || 'no active agent terminal for this session'));
    } else {
      showNoticeToast(quickActionSentText(id, 'Merge PR'));
    }
    return;
  }
  if (res.result === 'merged') {
    const what = 'Merged PR #' + res.pr_number + (res.method ? ' (' + res.method + ')' : '');
    mergePRState.set(id, { state: 'merged', title: what });
    repaintHeaderFor(id, null);
    if (term) term.write('\r\n\x1b[32m[crow] ' + what + ' and deleted its branch\x1b[0m\r\n');
    refreshSessions();
    return;
  }
  restore();
  const reason = res.reason || "the merge didn't run";
  if (res.result === 'branch_updating') {
    alertModal(reason, { title: 'Updating the branch' });
    return;
  }
  const title = res.gate === 'head-changed' ? 'PR changed since you looked' : "Crow didn't merge this PR";
  if (res.can_ask_agent) {
    const ask = await confirmModal(reason.replace(/[.\s]+$/, '') + '. You can ask the session\'s agent to merge it instead.',
      { title, okLabel: 'Ask agent to merge' });
    if (ask) quickAction(id, 'mergePR', 'Merge PR', { via_agent: true });
    return;
  }
  alertModal(reason, { title });
}
