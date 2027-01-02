'use strict';
// Crow web UI — Settings modal (CROW-581). Full-parity editor over the same
// AppConfig the desktop app edits. The whole config travels as one opaque JSON
// string (get-config / set-config), so we JSON.parse it, mutate leaf values in
// place, and JSON.stringify it back — any Swift encoding shape (incl. the
// enum-keyed notification dict) round-trips untouched. Credential VALUES are
// stripped in transport; secrets (the web password and AI gateways) are edited
// via local-only POSTs (SecretRoutes) and shown read-only from a remote/proxied
// session (CROW-593).
//
// Depends on globals from the classic client scripts: `el(tag, className, text)` and `rpc()`.
// Tab bodies live in settings-*.js (CROW-1160) and register on window.CrowSettingsTabs.
(function () {
  let cfg = null;          // working copy of AppConfig (parsed)
  let devRoot = '';
  let dirty = false;
  let activeTab = 'general';
  let agents = [];         // [{kind, name, default, available, binary}] from list-agents (local, not remote)
  let subForm = null;      // { kind: 'workspace'|'job', draft, isNew }
  let backdrop = null;
  let escHandler = null;
  // Whether THIS connection may manage secrets (web password, AI gateways).
  // Set from GET /auth/context when the modal opens: true for a local-direct
  // browser (loopback, no proxy), false for a proxied/remote session — which
  // sees those settings read-only (CROW-593).
  let isLocal = false;
  // Route to restore when the modal closes (CROW-936) — the view the user was
  // on before Settings opened over it.
  let routeBeforeSettings = null;
  // Login-item state from GET /autostart (CROW-769). Not part of config.json —
  // it's a host-machine registration, so the toggle acts immediately instead of
  // riding the Save button. null when the read failed.
  let autostart = null;

  // [key, label, group]. Rows of one group sit together in the left rail, with
  // a divider between groups (crow#1786). router.js's ROUTE_SETTINGS_TABS
  // mirrors the keys, in this order (router.test.js checks it).
  const TABS = [
    ['general', 'General', 0],
    ['automation', 'Automation', 0],
    ['workspaces', 'Workspaces', 0],
    ['jobs', 'Jobs', 0],
    ['notifications', 'Notifications', 1],
    ['webaccess', 'Web access', 1],
    ['integrations', 'Integrations', 1],
    ['experimental', 'Experimental', 2],
    ['about', 'About', 2],
  ];

  // Rail icons: stroked 16px glyphs in the ROW_ICONS style below.
  const TAB_ICONS = {
    general: '<path d="M2.5 4h2.5M8 4h5.5M2.5 8h7M12.5 8h1M2.5 12h1.5M7 12h6.5"/>'
      + '<circle cx="6.5" cy="4" r="1.5"/><circle cx="11" cy="8" r="1.5"/><circle cx="5.5" cy="12" r="1.5"/>',
    automation: '<path d="M9 1.8 3.5 9h4.2l-.9 5.2L12.5 7H8.3z"/>',
    workspaces: '<path d="M2 4.5a1 1 0 0 1 1-1h3l1.5 1.5H13a1 1 0 0 1 1 1V12a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1z"/>',
    jobs: '<circle cx="8" cy="8" r="5.5"/><path d="M8 5v3l2 1.5"/>',
    notifications: '<path d="M4 11V7a4 4 0 0 1 8 0v4l1 1.5H3z"/><path d="M6.5 14a1.5 1.5 0 0 0 3 0"/>',
    webaccess: '<circle cx="8" cy="8" r="5.5"/><path d="M2.5 8h11"/>'
      + '<path d="M8 2.5c1.5 1.6 2.3 3.4 2.3 5.5S9.5 11.9 8 13.5C6.5 11.9 5.7 10.1 5.7 8S6.5 4.1 8 2.5z"/>',
    integrations: '<path d="M6 2v3M10 2v3"/><path d="M4.5 5h7v2.5a3.5 3.5 0 0 1-7 0z"/><path d="M8 11v3"/>',
    experimental: '<path d="M6 2h4"/><path d="M7 2v4.2L3.3 12.4A1 1 0 0 0 4.2 14h7.6a1 1 0 0 0 .9-1.6L9 6.2V2"/><path d="M5 10.5h6"/>',
    about: '<circle cx="8" cy="8" r="5.5"/><path d="M8 7.3V11"/><path d="M8 5h.01"/>',
  };
  function tabIconSVG(key) {
    return '<svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" '
      + 'stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
      + (TAB_ICONS[key] || '') + '</svg>';
  }

  // What the rail's search box matches before a section has been opened: its
  // group headings and field labels, plus a few words people search for. A
  // section's own rendered text (labels and help) is added the first time it is
  // shown in this page (`seenText`), so help text is searchable from then on.
  // Rendering every section up front to read its text would fire their RPCs and
  // rebind their live controls, so this list is kept by hand;
  // settings-rail.test.js fails when a group heading is missing from it.
  const SEARCH_TERMS = {
    general: ['Appearance', 'Skin', 'Theme', 'Dark', 'Light', 'Development Root', 'Path', 'Autostart',
      'Start Crow at login', 'Agent', 'Default agent', 'Agent for coding', 'Agent for reviews',
      'Agent for scheduled jobs', 'Agent for Manager', 'Corveil CLI', 'Path to corveil binary',
      'Auto-download corveil CLI', 'corveil version', 'Verify', 'Reinstall skill', 'Sidebar',
      'Hide session details', 'Brandmark color', 'Terminal Scroll', 'Wheel speed', 'Telemetry',
      'Enable session analytics', 'OTLP receiver port', 'Retention', 'Session Cleanup',
      'Auto-delete completed sessions', 'Session logs', 'Quiet period', 'Ledger retention',
      'Max upload size'],
    automation: ['Reviews', 'Show on GitHub when a review is running', 'crow/reviewing', 'Excluded repos', 'Ignored labels', 'Tickets',
      'Permission modes', 'auto permission mode', 'Enable remote control', 'Manager AI gateway',
      'Attribution', 'Crow-Session trailer', 'Include the model in Crow footers',
      'Auto-launch workspaces', 'crow:auto', 'crow:explore', 'Auto kick-off', 'Auto-merge',
      'crow:merge', 'Ship', 'Ask me', 'Hold', 'Auto-respond', 'changes requested', 'failed CI checks', 'Auto-update behind PRs',
      'resolve conflicts', 'PR update strategy', 'Re-request review', 'Context compaction',
      'Compact large idle sessions', 'Large context', 'Idle minutes before compacting'],
    workspaces: ['Defaults', 'Default provider', 'Branch prefix', 'Workspaces', 'GitHub', 'GitLab',
      'Jira', 'AI gateway', 'Session logs', 'Upload session logs'],
    jobs: ['Auto-permission mode', 'Run scheduled jobs in auto permission mode', 'Jobs', 'Scheduled jobs',
      'Schedule', 'Shared jobs', 'Shared repo workspace', 'Shared repo', 'Run now'],
    notifications: ['Global', 'Mute everything', 'Enable sound', 'Enable system notifications',
      'Browser notifications', 'Custom sounds', 'Voice', 'Speak notifications', 'Rate', 'Volume',
      'Chime before speaking', 'Task Complete', 'Agent Waiting', 'Review Requested', 'Changes Requested',
      'CI Failing', 'Auto-Workspace Created', 'PR Merged by Crow', 'Auto-Merge Blocked',
      'Branch Rebased', 'Rebase Conflicts', 'Rebase Stuck', 'Claude Outside Reads Blocked', 'CI Queue Needs You', 'Review Failed',
      'Agent Exited', 'SDK Runtime Fell Back', 'Config Reloaded', 'Play sound', 'System notification',
      'Spoken text'],
    webaccess: ['Web access password', 'Password', 'Tailscale', 'Open this Crow on my tailnet', 'Session', 'Sign out', 'Connect an MCP client', 'MCP',
      'Public URL', 'Claude Code', 'MCP client config', 'Header', 'MCP access tokens',
      'Connected apps (OAuth)', 'Remote access'],
    integrations: ['AWS', 'Profile name', 'Account number', 'Add profile', 'Releases', 'Version URL', 'Corveil', 'Connect', 'Organization', 'Gateway', 'Claude Code', 'Codex', 'OpenCode', 'Grok Build', 'Antigravity', 'Sign in', 'Sign out',
      'Claude account', 'Backfill history', 'This machine', 'Machine ID', 'Machine label', 'Heartbeat',
      'machines.identity', 'Machines', 'Machine weight', 'Prefer', 'Less often', 'Manual only',
      'machines.picker'],
    experimental: ['Chat view', 'Show the Terminal | Chat toggle', 'Agent SDK runtime',
      'Run sessions on the Agent SDK', 'New coding sessions run in', 'New reviews run in',
      'Scheduled jobs run in', 'New Managers run in', 'Suggest your next message',
      'Let OpenCode\'s scheduled jobs run without asking', 'Let OpenCode\'s Managers run without asking', 'sandbox',
      'Agent SDK host check', 'Recheck', 'Node', 'experimental', 'CI queue',
      'Serialize the ci:full suite across session PRs', 'ci:full', 'merge queue', 'Open the queue',
      'Trials',
      'Trial flags', 'Feature flags', 'Needs a verdict', 'Keep', 'Kill', 'Verdict'],
    about: ['Version', 'Updates', 'Check for upstream updates', 'Check interval',
      'Upstream status', 'Check now', 'Debug mode', 'Enable debug mode', 'Maintenance',
      'Restart Manager', 'tmux config', 'tmux server'],
  };
  // Lowercased rendered text of each section shown so far (see SEARCH_TERMS).
  const seenText = {};
  // The rail's search query. Kept across re-renders (render() rebuilds the
  // modal), cleared when Settings opens.
  let searchQuery = '';

  // ---- open / close -------------------------------------------------------

  async function openSettings(tab) {
    // Where to go when Settings closes. Captured before the hash becomes
    // #/settings/* so Close/Esc returns to the session or board underneath
    // rather than dumping the user at home (CROW-936).
    if (!backdrop && typeof currentRoute === 'function') {
      const before = currentRoute();
      routeBeforeSettings = before && before.view !== 'settings' ? before : { view: 'home' };
    }
    let res;
    try { res = await rpc('get-config'); }
    catch (err) {
      alertModal('Could not load settings: ' + (err.message || err));
      // The hash may already read #/settings/* — a deep link or Back put it
      // there and this open is what was meant to honour it. Failing without
      // rewinding leaves the user on the previous view under a Settings URL
      // (review). `replace`: an open that never happened isn't a history entry.
      if (typeof navigate === 'function' && typeof currentRoute === 'function') {
        const now = currentRoute();
        if (now && now.view === 'settings') {
          navigate(routeBeforeSettings || { view: 'home' }, { replace: true });
        }
      }
      routeBeforeSettings = null;
      return;
    }
    try { cfg = JSON.parse(res.config || '{}'); } catch (_) { cfg = {}; }
    devRoot = res.dev_root || '';
    // Local list of available agents for the Default-agent picker (#3 /
    // CROW-593). Best-effort — empty when the app is down/old.
    try { const ar = await rpc('list-agents'); agents = (ar && ar.agents) || []; } catch (_) { agents = []; }
    // Is this connection local-direct? Gates the secret editors (web password,
    // gateways) — editable locally, read-only when proxied/remote (CROW-593).
    try { const cr = await fetch('/auth/context'); isLocal = cr.ok ? !!(await cr.json()).local : false; }
    catch (_) { isLocal = false; }
    // Is crowd registered to start at login? Read-only for everyone; only a
    // local browser may change it (CROW-769).
    try { const ar2 = await fetch('/autostart'); autostart = ar2.ok ? await ar2.json() : null; }
    catch (_) { autostart = null; }
    // Custom sound library (CROW-1147). get-config does not scan the sounds
    // directory, so this is a second read — same payload the CLI `notifications
    // get` prints.
    try {
      const nr = await rpc('notifications-get');
      const n = (nr && nr.notifications) || {};
      if (window.CrowSettingsTabs && window.CrowSettingsTabs.applySoundLibraryFromGet) {
        window.CrowSettingsTabs.applySoundLibraryFromGet(n);
      }
    } catch (_) {
      if (window.CrowSettingsTabs && window.CrowSettingsTabs.applySoundLibraryFromGet) {
        window.CrowSettingsTabs.applySoundLibraryFromGet({});
      }
    }
    dirty = false;
    subForm = null;
    searchQuery = '';
    if (window.CrowSettingsTabs && window.CrowSettingsTabs.resetCorveilConnectState) {
      // Which org each stored gateway came from, so the org pickers open on it
      // (CROW-1478). Absent from an older daemon: the pickers fall back to the
      // placeholder for a set gateway, as before.
      window.CrowSettingsTabs.resetCorveilConnectState(res.gateway_orgs || null);
    }
    activeTab = TABS.some(([k]) => k === tab) ? tab : 'general';
    if (typeof navigate === 'function') navigate({ view: 'settings', tab: activeTab });
    render();
  }

  // Move to a tab in an *already open* modal, without re-entering openSettings.
  // Re-entry re-runs get-config, replaces `cfg` and resets `dirty`, so routing
  // Back between tabs through it silently threw away unsaved edits while
  // clicking the same tabs preserved them — same intent, two outcomes, and the
  // destructive one was the one with no prompt (review, CROW-936).
  function setSettingsTab(tab) {
    if (!backdrop) return false;
    activeTab = TABS.some(([k]) => k === tab) ? tab : 'general';
    subForm = null;
    render();
    return true;
  }

  // Returns false when the user cancelled the discard prompt and the modal is
  // therefore still open — the router needs to know so it can put the URL back
  // rather than navigate away from edits it just failed to discard.
  async function closeSettings(force) {
    if (!force && dirty && !(await confirmModal('Discard unsaved changes?', { title: 'Discard changes', okLabel: 'Discard', danger: true }))) return false;
    if (escHandler) { document.removeEventListener('keydown', escHandler); escHandler = null; }
    if (backdrop) { backdrop.remove(); backdrop = null; }
    subForm = null;
    // Return the URL to whatever was open behind the modal. Skipped when the
    // route already moved on — that's applyRoute closing us on the way past,
    // and overwriting its destination would fight it (CROW-936).
    if (typeof navigate === 'function' && typeof currentRoute === 'function') {
      const now = currentRoute();
      if (!now || now.view === 'settings') navigate(routeBeforeSettings || { view: 'home' });
    }
    routeBeforeSettings = null;
    return true;
  }

  function markDirty() {
    dirty = true;
    const b = backdrop && backdrop.querySelector('.settings-foot .action-primary');
    if (b) b.disabled = false;
  }

  async function save(btn) {
    btn.disabled = true;
    const orig = btn.textContent;
    btn.textContent = 'Saving…';
    try {
      const res = await rpc('set-config', { config: JSON.stringify(cfg) });
      if (res && res.config) { try { cfg = JSON.parse(res.config); } catch (_) { /* keep working copy */ } }
      dirty = false;
      // set-config doesn't push a `changed`, so nudge the sidebar to re-read
      // config-driven view options (e.g. Hide session details) immediately.
      if (window.reloadUIConfig) window.reloadUIConfig();
      btn.textContent = 'Saved ✓';
      setTimeout(() => { if (!dirty && backdrop) render(); }, 700);
    } catch (err) {
      btn.disabled = false;
      btn.textContent = orig;
      alertModal('Save failed: ' + (err.message || err));
    }
  }

  // ---- shell --------------------------------------------------------------

  // What the last render() drew, so the next one can tell a rebuild from an
  // opening: the section, and the editor stacked on top (null when none).
  let drawnTab = null;
  let drawnSubForm = null;

  function render() {
    // A new window node replays the slide-in, so replacing it made Settings jump
    // on every click in the rail. A window that is already open keeps its node
    // and gets new contents, which start where the old ones were scrolled to.
    const redraw = !!backdrop;
    const scrollOf = (sel) => {
      const n = redraw && backdrop.querySelector(sel);
      return n ? n.scrollTop : 0;
    };
    const railScroll = scrollOf('.settings-rail');
    const bodyScroll = drawnTab === activeTab ? scrollOf('.settings-main > .settings-body') : 0;
    const sameSubForm = redraw && !!subForm && drawnSubForm === subForm;
    const subFormScroll = sameSubForm ? scrollOf('.settings-subform-overlay .settings-body') : 0;
    drawnTab = activeTab;
    drawnSubForm = subForm;
    if (!backdrop) {
      backdrop = el('div', 'settings-backdrop');
      backdrop.onclick = (ev) => { if (ev.target === backdrop) closeSettings(); };
      // Escape backs out of the topmost overlay first (sub-form), then Settings.
      // The sub-form is intentionally *not* backdrop-dismissible (#851), so Esc
      // is its only key-driven close path.
      escHandler = (ev) => {
        if (ev.key !== 'Escape') return;
        if (subForm) { subForm = null; render(); return; }
        closeSettings();
      };
      document.addEventListener('keydown', escHandler);
      document.body.appendChild(backdrop);
    }
    let overlay = backdrop.querySelector('.settings-subform-overlay');
    if (overlay && !sameSubForm) { overlay.remove(); overlay = null; }
    const modal = backdrop.querySelector('.settings-modal-rail')
      || el('div', 'settings-modal settings-modal-rail');
    modal.replaceChildren();
    const head = el('div', 'settings-head');
    head.appendChild(el('div', 'settings-title', 'Settings'));
    const close = el('button', 'settings-close', '×');
    close.onclick = () => closeSettings();
    head.appendChild(close);
    modal.appendChild(head);

    // A left rail (crow#1786): search on top, then one row per section with
    // its icon, grouped by dividers. Below 640px the rail narrows to icons and
    // the search box spans the top (settings.css).
    const main = el('div', 'settings-main');
    const searchWrap = el('div', 'settings-search-wrap');
    const search = el('input', 'settings-search');
    search.type = 'search';
    search.placeholder = 'Search settings';
    search.setAttribute('aria-label', 'Search settings');
    search.value = searchQuery;
    search.oninput = () => { searchQuery = search.value; applySearch(); };
    search.onkeydown = (ev) => {
      if (ev.key === 'Enter') {
        ev.preventDefault();
        const first = matchingTabs()[0];
        if (first) selectTab(first, { jump: true });
      } else if (ev.key === 'Escape' && search.value) {
        // Esc clears the box first; the next Esc closes Settings.
        ev.preventDefault();
        ev.stopPropagation();
        search.value = '';
        searchQuery = '';
        applySearch();
      }
    };
    searchWrap.appendChild(search);
    main.appendChild(searchWrap);

    const rail = el('nav', 'settings-rail');
    rail.setAttribute('aria-label', 'Settings sections');
    let lastGroup = null;
    for (const [key, label, groupIdx] of TABS) {
      if (lastGroup !== null && groupIdx !== lastGroup) {
        const d = el('div', 'settings-rail-divider');
        d.dataset.group = String(groupIdx);
        rail.appendChild(d);
      }
      lastGroup = groupIdx;
      const item = el('button', 'settings-rail-item' + (key === activeTab ? ' active' : ''));
      item.type = 'button';
      item.dataset.tab = key;
      item.dataset.group = String(groupIdx);
      item.title = label;
      if (key === activeTab) item.setAttribute('aria-current', 'page');
      item.innerHTML = tabIconSVG(key);
      item.appendChild(el('span', 'settings-rail-label', label));
      item.onclick = () => selectTab(key, { jump: !!searchQuery.trim() });
      rail.appendChild(item);
    }
    rail.appendChild(el('div', 'settings-rail-empty', 'No matches'));
    main.appendChild(rail);

    const body = el('div', 'settings-body');
    renderTab(body);
    main.appendChild(body);
    modal.appendChild(main);

    const foot = el('div', 'settings-foot');
    foot.appendChild(el('div', 'settings-foot-spacer'));
    const closeBtn = el('button', 'action-btn', 'Close');
    closeBtn.onclick = () => closeSettings();
    foot.appendChild(closeBtn);
    const saveBtn = el('button', 'action-btn action-primary', 'Save');
    saveBtn.disabled = !dirty;
    saveBtn.onclick = () => save(saveBtn);
    foot.appendChild(saveBtn);
    modal.appendChild(foot);

    if (!modal.parentNode) backdrop.appendChild(modal);

    // Job/workspace editors open as a stacked child modal on top of the main
    // settings modal, instead of replacing its content in place (#7 / CROW-593).
    if (subForm) {
      const fresh = renderSubFormOverlay();
      if (overlay) overlay.firstChild.replaceChildren(...fresh.firstChild.childNodes);
      else { overlay = fresh; backdrop.appendChild(overlay); }
      overlay.querySelector('.settings-body').scrollTop = subFormScroll;
    }

    applySearch();
    rail.scrollTop = railScroll;
    body.scrollTop = bodyScroll;
    // render() rebuilt the box; keep typing where it was.
    if (searchHadFocus) {
      search.focus();
      searchHadFocus = false;
    }
    if (pendingJump) {
      pendingJump = false;
      jumpToMatch(body);
    }
  }

  function renderTab(body) {
    const tabs = window.CrowSettingsTabs || {};
    const fn = tabs[activeTab];
    if (typeof fn === 'function') fn(body);
    seenText[activeTab] = (body.textContent || '').toLowerCase();
  }

  // ---- rail + search (crow#1786) ------------------------------------------

  let pendingJump = false;
  let searchHadFocus = false;

  // Switch sections from the rail or the search box's Enter. Each section is
  // addressable (CROW-936), but `replace` — a switch inside an already-open
  // modal is the "UI noise" ADR 0018 says not to turn Back into an undo stack
  // for. navigate() lives in app.js's top-level scope, the same way this file
  // already reads rpc/el/alertModal.
  function selectTab(key, opts) {
    const box = backdrop && backdrop.querySelector('.settings-search');
    searchHadFocus = !!box && document.activeElement === box;
    activeTab = key;
    pendingJump = !!(opts && opts.jump);
    render();
    if (typeof navigate === 'function') {
      navigate({ view: 'settings', tab: key }, { replace: true });
    }
  }

  function tabMatches(key, label, q) {
    if (label.toLowerCase().includes(q)) return true;
    if ((SEARCH_TERMS[key] || []).some((t) => t.toLowerCase().includes(q))) return true;
    return !!seenText[key] && seenText[key].includes(q);
  }

  // Section keys whose label, terms or seen text contain the query, rail order.
  function matchingTabs() {
    const q = searchQuery.trim().toLowerCase();
    return TABS.filter(([key, label]) => !q || tabMatches(key, label, q)).map(([key]) => key);
  }

  // Filter the rail to the matching sections, and mark the matching fields in
  // the section on screen. In place: re-rendering would cost the box its focus.
  function applySearch() {
    if (!backdrop) return;
    const rail = backdrop.querySelector('.settings-modal .settings-rail');
    if (!rail) return;
    const q = searchQuery.trim().toLowerCase();
    const keep = new Set(matchingTabs());
    const shownGroups = new Set();
    for (const item of rail.querySelectorAll('.settings-rail-item')) {
      const show = keep.has(item.dataset.tab);
      item.hidden = !show;
      if (show) shownGroups.add(item.dataset.group);
    }
    // A divider shows only between two groups that both still have rows.
    let seenGroup = false;
    for (const node of rail.children) {
      if (node.classList.contains('settings-rail-item')) {
        if (!node.hidden) seenGroup = true;
      } else if (node.classList.contains('settings-rail-divider')) {
        node.hidden = !(seenGroup && shownGroups.has(node.dataset.group));
      }
    }
    rail.classList.toggle('settings-rail-filtered', !!q);
    const empty = rail.querySelector('.settings-rail-empty');
    if (empty) empty.hidden = !q || keep.size > 0;
    const body = backdrop.querySelector('.settings-modal .settings-body');
    if (body) markMatches(body, q);
  }

  // The fields (and group headings) in `body` whose text contains `q`. Label
  // matches come first, so the jump lands on the field named that.
  function fieldMatches(body, q) {
    if (!q) return [];
    const nodes = Array.from(body.querySelectorAll('.st-group, .st-field'));
    const labelOf = (n) => {
      if (n.classList.contains('st-group')) return n.textContent;
      const l = n.querySelector('.st-label, .st-switch-label');
      return l ? l.textContent : '';
    };
    const byLabel = nodes.filter((n) => labelOf(n).toLowerCase().includes(q));
    const byText = nodes.filter((n) => !byLabel.includes(n)
      && !n.classList.contains('st-group') && n.textContent.toLowerCase().includes(q));
    return byLabel.concat(byText);
  }

  function markMatches(body, q) {
    for (const n of body.querySelectorAll('.st-search-hit')) n.classList.remove('st-search-hit');
    for (const n of fieldMatches(body, q)) n.classList.add('st-search-hit');
  }

  function jumpToMatch(body) {
    const q = searchQuery.trim().toLowerCase();
    const first = fieldMatches(body, q)[0];
    if (first && typeof first.scrollIntoView === 'function') {
      first.scrollIntoView({ block: 'center' });
    }
  }

  // ---- control builders ---------------------------------------------------

  function group(text) { return el('div', 'st-group', text); }

  function field(labelText, control, help) {
    const f = el('div', 'st-field');
    if (labelText) f.appendChild(el('label', 'st-label', labelText));
    f.appendChild(control);
    if (help) f.appendChild(el('div', 'st-help', help));
    return f;
  }

  function toggleField(labelText, obj, key, help) {
    const row = el('label', 'st-switch-row');
    const input = el('input', 'st-switch');
    input.type = 'checkbox';
    input.checked = !!obj[key];
    input.onchange = () => { obj[key] = input.checked; markDirty(); };
    row.appendChild(input);
    row.appendChild(el('span', 'st-switch-label', labelText));
    const f = el('div', 'st-field');
    f.appendChild(row);
    if (help) f.appendChild(el('div', 'st-help', help));
    return f;
  }

  function textField(labelText, obj, key, opts) {
    opts = opts || {};
    const input = el('input', 'st-input');
    input.type = opts.type || 'text';
    input.value = obj[key] == null ? '' : String(obj[key]);
    if (opts.placeholder) input.placeholder = opts.placeholder;
    if (opts.readonly) { input.readOnly = true; input.classList.add('st-readonly'); }
    else input.oninput = () => {
      if (opts.number) obj[key] = parseIntOr(input.value, obj[key]);
      else obj[key] = input.value;
      markDirty();
    };
    return field(labelText, input, opts.help);
  }

  function selectField(labelText, obj, key, options, opts) {
    opts = opts || {};
    const sel = el('select', 'st-select');
    for (const [val, lab] of options) {
      const o = el('option', null, lab);
      o.value = String(val);
      if (String(obj[key] == null ? '' : obj[key]) === String(val)) o.selected = true;
      sel.appendChild(o);
    }
    sel.onchange = () => {
      const raw = sel.value;
      obj[key] = opts.number ? parseIntOr(raw, obj[key]) : (opts.nullable && raw === '' ? null : raw);
      markDirty();
      if (opts.rerender) render();
    };
    return field(labelText, sel, opts.help);
  }

  // Per-action agent override (coding / reviews / jobs / Manager), mirroring the
  // desktop's four pickers. Bound to cfg.agentsByKind[actionKey]. "Use default"
  // DELETES the key rather than setting null — `[String: AgentKind]` can't
  // decode a null value on the Swift side (CROW-593).
  function agentOverrideField(labelText, actionKey, help) {
    cfg.agentsByKind = cfg.agentsByKind || {};
    const sel = el('select', 'st-select');
    const def = el('option', null, 'Use default');
    def.value = '';
    if (cfg.agentsByKind[actionKey] == null) def.selected = true;
    sel.appendChild(def);
    for (const a of agents) {
      const enabled = a.available !== false;
      // Off-PATH agents stay in the list (so users see the harness exists) but
      // are disabled with an inline "(not installed)" suffix + tooltip so it's
      // obvious why they can't be picked (#879). `agentUnavailableHint` lives in
      // app.js, loaded first on the same page.
      const o = el('option', null, a.name + (enabled ? '' : ' (not installed)'));
      o.value = a.kind;
      o.disabled = !enabled;
      if (!enabled && typeof agentUnavailableHint === 'function') o.title = agentUnavailableHint(a);
      if (cfg.agentsByKind[actionKey] === a.kind) o.selected = true;
      sel.appendChild(o);
    }
    sel.onchange = () => {
      if (sel.value === '') delete cfg.agentsByKind[actionKey];
      else cfg.agentsByKind[actionKey] = sel.value;
      markDirty();
    };
    return field(labelText, sel, help);
  }

  // The Default agent for new sessions (the fallback the per-action overrides
  // defer to). Bound to cfg.defaultAgentKind. Like agentOverrideField, off-PATH
  // agents render disabled with the "(not installed)" suffix + tooltip so an
  // unlaunchable default can't be picked here (#879) — the generic selectField
  // has no disable support, which is how this picker escaped the first pass and
  // let users persist an unlaunchable defaultAgentKind. No "Use default" option:
  // this IS the default.
  function defaultAgentField(labelText, help) {
    const sel = el('select', 'st-select');
    for (const a of agents) {
      const enabled = a.available !== false;
      const o = el('option', null, a.name + (a.default ? ' (default)' : '') + (enabled ? '' : ' (not installed)'));
      o.value = a.kind;
      o.disabled = !enabled;
      if (!enabled && typeof agentUnavailableHint === 'function') o.title = agentUnavailableHint(a);
      if (cfg.defaultAgentKind === a.kind) o.selected = true;
      sel.appendChild(o);
    }
    sel.onchange = () => { cfg.defaultAgentKind = sel.value; markDirty(); };
    return field(labelText, sel, help);
  }
  // matches the desktop's token chips instead of a newline textarea. Enter or
  // comma adds a chip; × or Backspace-on-empty removes one.
  function listField(labelText, obj, key, help) {
    obj[key] = obj[key] || [];
    const box = el('div', 'st-chips');
    function paint(focusInput) {
      box.innerHTML = '';
      for (const val of obj[key]) {
        const chip = el('span', 'st-chip', val);
        const x = el('button', 'st-chip-x', '×');
        x.type = 'button';
        x.onclick = () => { obj[key] = obj[key].filter((v) => v !== val); markDirty(); paint(true); };
        chip.appendChild(x);
        box.appendChild(chip);
      }
      const input = el('input', 'st-chip-input');
      input.placeholder = obj[key].length ? '' : 'Add…';
      input.onkeydown = (ev) => {
        if (ev.key === 'Enter' || ev.key === ',') {
          ev.preventDefault();
          const v = input.value.trim();
          if (v && !obj[key].includes(v)) { obj[key].push(v); markDirty(); paint(true); }
          else { input.value = ''; }
        } else if (ev.key === 'Backspace' && !input.value && obj[key].length) {
          obj[key].pop(); markDirty(); paint(true);
        }
      };
      input.onblur = () => {
        const v = input.value.trim();
        if (v && !obj[key].includes(v)) { obj[key].push(v); markDirty(); paint(false); }
      };
      box.appendChild(input);
      if (focusInput) input.focus();
    }
    paint(false);
    return field(labelText, box, help);
  }

  function readonlyNote(text) { return el('div', 'st-note', text); }

  // POST a secret-config change to a local-only daemon endpoint (web password,
  // AI gateways). Resolves with the parsed JSON, throws with the server's error
  // message on failure (CROW-593).
  async function postConfig(path, body) {
    const r = await fetch(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body || {}),
    });
    if (!r.ok) {
      let m = 'HTTP ' + r.status;
      try { const j = await r.json(); if (j && j.error) m = j.error; } catch (_) {}
      throw new Error(m);
    }
    return r.json().catch(() => ({}));
  }

  // "Name: value" lines <-> header map, matching the desktop app's editor.
  function parseHeaderLines(text) {
    const out = {};
    (text || '').split('\n').forEach((line) => {
      const i = line.indexOf(':');
      if (i < 0) return;
      const k = line.slice(0, i).trim();
      if (k) out[k] = line.slice(i + 1).trim();
    });
    return out;
  }
  function headerLines(headers) {
    return Object.keys(headers || {}).map((k) => k + ': ' + headers[k]).join('\n');
  }

  // Editable AI-gateway control (base URL + auth headers), used for the Manager
  // and per-workspace gateways. `current` is the stored gateway
  // ({baseURL, customHeaders}) or null; `apply(gatewayOrNull)` performs the POST
  // and returns a Promise. Header VALUES are never sent to the browser (the
  // daemon strips them), so a set gateway shows its header names with blank
  // values — re-enter a value to change it. Only rendered on a local connection.
  function gatewayEditor(current, apply) {
    const wrap = el('div');
    const url = el('input', 'st-input');
    url.type = 'text';
    url.placeholder = 'https://gateway.example.com';
    url.value = (current && current.baseURL) || '';
    wrap.appendChild(field('Base URL', url, 'The AI-gateway endpoint (an Anthropic-compatible proxy).'));

    const ta = el('textarea', 'st-textarea');
    ta.placeholder = 'X-Api-Key: sk-…\nAnother-Header: value';
    ta.value = current ? headerLines(current.customHeaders || {}) : '';
    wrap.appendChild(field('Auth headers', ta,
      'One per line as "Name: value". Stored on the machine running crowd; re-enter values to change them.'));

    const msg = el('div', 'st-perm-status', '');
    const rowc = el('div', 'st-sound-row');
    const saveBtn = el('button', 'action-btn', current ? 'Update gateway' : 'Set gateway');
    saveBtn.type = 'button';
    saveBtn.onclick = async () => {
      const baseURL = url.value.trim();
      const headers = parseHeaderLines(ta.value);
      const hasURL = !!baseURL, hasHeaders = Object.keys(headers).length > 0;
      if (hasURL !== hasHeaders) {
        msg.textContent = 'Set both a base URL and at least one header, or clear both.';
        return;
      }
      saveBtn.disabled = true; msg.textContent = 'Saving…';
      try { await apply(hasURL ? { baseURL, customHeaders: headers } : null); }
      catch (e) { msg.textContent = 'Failed: ' + (e.message || e); saveBtn.disabled = false; }
    };
    rowc.appendChild(saveBtn);
    if (current) {
      const clearBtn = el('button', 'action-btn', 'Clear gateway');
      clearBtn.type = 'button';
      clearBtn.onclick = async () => {
        if (!await confirmModal('Clear this AI gateway?', { title: 'Clear gateway', okLabel: 'Clear', danger: true })) return;
        clearBtn.disabled = true; msg.textContent = 'Clearing…';
        try { await apply(null); } catch (e) { msg.textContent = 'Failed: ' + (e.message || e); clearBtn.disabled = false; }
      };
      rowc.appendChild(clearBtn);
    }
    wrap.appendChild(rowc);
    wrap.appendChild(msg);
    return wrap;
  }

  function parseIntOr(v, fallback) { const n = parseInt(v, 10); return isNaN(n) ? fallback : n; }


  // ---- list-row + sub-form scaffolding -----------------------------------

  // Compact row-action icon buttons (CROW-593): a stroked 16px glyph + a hover
  // tooltip (title) in place of a text label. Same visual language as app.js.
  const ROW_ICONS = {
    play: '<path d="M5 3.4 12.6 8 5 12.6z"/>',
    copy: '<rect x="5.5" y="5.5" width="8" height="8" rx="1.2"/><path d="M3.5 10.5A1 1 0 0 1 2.5 9.5v-6a1 1 0 0 1 1-1h6a1 1 0 0 1 1 1"/>',
    pencil: '<path d="M10.5 3 13 5.5l-7 7H3.5V10z"/>',
    trash: '<path d="M3 4.5h10"/><path d="M6.5 4.5V3h3v1.5"/><path d="M4.8 4.5l.6 8.5h5.2l.6-8.5"/>',
    check: '<path d="M3 8.5l3.2 3.2L13 4.5"/>',
    cross: '<path d="M4 4l8 8M12 4l-8 8"/>',
    dots: '<circle cx="4" cy="8" r="0.9"/><circle cx="8" cy="8" r="0.9"/><circle cx="12" cy="8" r="0.9"/>',
    share: '<path d="M8 10V2.5"/><path d="M5 5.5 8 2.5l3 3"/><path d="M3 9.5v3.5h10V9.5"/>',
    unshare: '<path d="M8 2.5V10"/><path d="M5 7l3 3 3-3"/><path d="M3 9.5v3.5h10V9.5"/>',
  };
  function rowIconSVG(name) {
    return '<svg width="15" height="15" viewBox="0 0 16 16" fill="none" stroke="currentColor" '
      + 'stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">' + (ROW_ICONS[name] || '') + '</svg>';
  }
  function setRowIcon(btn, name) { btn.innerHTML = rowIconSVG(name); }
  function iconBtn(name, title, extraClass) {
    const b = el('button', 'st-icon-btn' + (extraClass ? ' ' + extraClass : ''));
    b.type = 'button';
    b.title = title;
    b.setAttribute('aria-label', title);
    b.innerHTML = rowIconSVG(name);
    return b;
  }

  function listRow(title, sub, onEdit, onDelete) {
    const row = el('div', 'st-row');
    const main = el('div', 'st-row-main');
    main.appendChild(el('div', 'st-row-title', title));
    main.appendChild(el('div', 'st-row-sub', sub));
    row.appendChild(main);
    const actions = el('div', 'st-row-actions');
    const edit = iconBtn('pencil', 'Edit');
    edit.onclick = onEdit;
    actions.appendChild(edit);
    const del = iconBtn('trash', 'Delete', 'danger');
    del.onclick = onDelete;
    actions.appendChild(del);
    row.appendChild(actions);
    return row;
  }

  function subFormTitle() {
    const noun = subForm.kind === 'workspace' ? 'workspace' : 'job';
    return (subForm.isNew ? 'New ' : 'Edit ') + noun;
  }

  // A stacked child modal (own backdrop, higher z-index) for the job/workspace
  // editor, layered over the main settings modal (#7 / CROW-593). Its body is a
  // real `.settings-body` flex child so tall forms scroll instead of clipping.
  function renderSubFormOverlay() {
    const overlay = el('div', 'settings-backdrop settings-subform-overlay');
    // Backdrop click is intentionally a no-op for the job/workspace editor: an
    // accidental click off the modal must not silently discard in-progress edits
    // (#851). Close via Cancel / Add-Done / ✕ / Esc only.

    const modal = el('div', 'settings-modal');
    const head = el('div', 'settings-head');
    head.appendChild(el('div', 'settings-title', subFormTitle()));
    const close = el('button', 'settings-close', '×');
    close.onclick = () => { subForm = null; render(); };
    head.appendChild(close);
    modal.appendChild(head);

    const body = el('div', 'settings-body');
    const tabs = window.CrowSettingsTabs || {};
    if (subForm.kind === 'workspace') {
      if (typeof tabs.workspaceForm === 'function') tabs.workspaceForm(body);
    } else if (typeof tabs.jobForm === 'function') {
      tabs.jobForm(body);
    }
    modal.appendChild(body);

    const foot = el('div', 'settings-foot');
    foot.appendChild(el('div', 'settings-foot-spacer'));
    const cancel = el('button', 'action-btn', 'Cancel');
    cancel.onclick = () => { subForm = null; render(); };
    foot.appendChild(cancel);
    const done = el('button', 'action-btn action-primary', subForm.isNew ? 'Add' : 'Done');
    done.onclick = () => commitSubForm();
    foot.appendChild(done);
    modal.appendChild(foot);

    overlay.appendChild(modal);
    return overlay;
  }

  function commitSubForm() {
    const d = subForm.draft;
    if (!d.name || !d.name.trim()) { alertModal('Name is required.'); return; }
    if (subForm.kind === 'workspace') {
      d.cli = d.provider === 'gitlab' ? 'glab' : 'gh';
      upsertByID(cfg.workspaces, d);
    } else {
      d.prompts = (d.prompts || []).map((p) => p).filter((p) => p != null && p.trim() !== '');
      if (!d.prompts.length) { alertModal('At least one prompt is required.'); return; }
      // A shared job isn't in cfg.jobs: it's saved straight to the shared jobs
      // repo through job-edit, not by the Settings Save (CROW-1607).
      const tabs = window.CrowSettingsTabs || {};
      if (d.shared && typeof tabs.commitSharedJob === 'function') { tabs.commitSharedJob(d); return; }
      // A Manager job (CROW-1606) has no repo; only `manager` keeps a session id.
      d.target = d.target || 'repo';
      if (d.target === 'manager' && !d.managerSessionId) { alertModal('Choose a Manager.'); return; }
      if (d.target === 'newManager' && !d.workspace) { alertModal('Choose a workspace for the new Manager.'); return; }
      if (d.target !== 'repo') d.repo = '';
      if (d.target !== 'manager') delete d.managerSessionId;
      // A Manager job types into a Manager's terminal (crow#1633).
      if (d.target !== 'repo') delete d.agentRuntime;
      if (d.target === 'manager') d.workspace = '';
      upsertByID(cfg.jobs, d);
    }
    markDirty();
    subForm = null;
    render();
  }

  function upsertByID(arr, item) {
    const idx = arr.findIndex((x) => x.id === item.id);
    if (idx >= 0) arr[idx] = item; else arr.push(item);
  }

  // ---- utils --------------------------------------------------------------

  function deepCopy(o) { return JSON.parse(JSON.stringify(o)); }
  function uuid() {
    if (window.crypto && crypto.randomUUID) return crypto.randomUUID();
    return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
      const r = (Math.random() * 16) | 0;
      return (c === 'x' ? r : (r & 0x3) | 0x8).toString(16);
    });
  }

  // Live getters so tab scripts (loaded first, own IIFE) read the same
  // working copy this shell mutates. Function values close over these lets.
  window.CrowSettings = {
    get cfg() { return cfg; }, set cfg(v) { cfg = v; },
    get dirty() { return dirty; }, set dirty(v) { dirty = v; },
    get isLocal() { return isLocal; },
    get subForm() { return subForm; }, set subForm(v) { subForm = v; },
    get autostart() { return autostart; }, set autostart(v) { autostart = v; },
    get agents() { return agents; },
    get devRoot() { return devRoot; },
    get backdrop() { return backdrop; },
    get activeTab() { return activeTab; },
    markDirty, render, group, field, toggleField, textField, selectField,
    agentOverrideField, defaultAgentField, listField, readonlyNote,
    postConfig, parseHeaderLines, headerLines, gatewayEditor, parseIntOr,
    iconBtn, setRowIcon, listRow, deepCopy, uuid,
    get corveilConnected() { return (window.CrowSettingsTabs || {}).corveilConnected; },
    get orgGatewayEditor() { return (window.CrowSettingsTabs || {}).orgGatewayEditor; },
    get forgetPickedOrg() { return (window.CrowSettingsTabs || {}).forgetPickedOrg; },
  };

  window.openSettings = openSettings;
  // The router needs to close the modal when Back leaves #/settings/* (CROW-936),
  // and to move between tabs without the destructive re-entry openSettings does.
  window.settingsIsOpen = () => !!backdrop;
  window.settingsActiveTab = () => activeTab;
  window.closeSettings = closeSettings;
  window.setSettingsTab = setSettingsTab;
})();
