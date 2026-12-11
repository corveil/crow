'use strict';
// Crow web UI — Settings → General (CROW-1160).
(function () {
  const T = window.CrowSettingsTabs = window.CrowSettingsTabs || {};
  const S = new Proxy({}, {
    get(_, k) { return window.CrowSettings[k]; },
    set(_, k, v) { window.CrowSettings[k] = v; return true; },
  });

  // ---- General ------------------------------------------------------------

  function renderGeneral(body) {
    S.cfg.defaults = S.cfg.defaults || {};
    S.cfg.defaults.binaries = S.cfg.defaults.binaries || {};
    S.cfg.sidebar = S.cfg.sidebar || {};
    S.cfg.telemetry = S.cfg.telemetry || {};
    S.cfg.cleanup = S.cfg.cleanup || {};
    S.cfg.terminal = S.cfg.terminal || {};

    body.appendChild(S.group('Appearance'));
    const theme = appearanceField();
    body.appendChild(skinField(theme.select));
    body.appendChild(theme.field);

    body.appendChild(S.group('Development Root'));
    body.appendChild(S.textField('Path', { path: S.devRoot }, 'path',
      { readonly: true, help: 'The dev root is fixed for this daemon and managed in the desktop app.' }));

    renderAutostart(body);

    body.appendChild(S.group('Agent'));
    if (S.agents.length) {
      // Choose the default agent, like the desktop Settings picker. All known
      // agents are listed; off-PATH ones are disabled (a persisted default that
      // isn't launchable is exactly what the launch gate exists to prevent).
      body.appendChild(S.defaultAgentField('Default agent',
        'Used for new sessions unless overridden. Uninstalled agents are shown disabled — install the CLI and restart Crow to enable.'));
      // Per-action overrides (coding / reviews / scheduled jobs / Manager),
      // matching the desktop's four pickers. "Use default" clears the override.
      body.appendChild(S.agentOverrideField('Agent for coding', 'work'));
      body.appendChild(S.agentOverrideField('Agent for reviews', 'review'));
      body.appendChild(S.agentOverrideField('Agent for scheduled jobs', 'job'));
      body.appendChild(S.agentOverrideField('Agent for Manager', 'manager'));
    } else {
      // list-agents returned nothing — the daemon is unreachable, not a
      // one-agent install. Show the stored value read-only rather than an empty
      // dropdown.
      body.appendChild(S.textField('Default agent', S.cfg, 'defaultAgentKind',
        { readonly: true, help: 'Agent list unavailable — is crowd running?' }));
    }
    renderSdkRuntime(body);

    body.appendChild(S.group('Corveil CLI'));
    // The corveil binary is an absolute local path executed at agent launch, so
    // it stays local-only (CROW-593/665) — editable only from a local browser and
    // read-only when proxied/remote, mirroring the web password & AI gateways.
    // (Scheduled jobs, by contrast, are editable from any authenticated session.)
    // The local editor carries Verify / Reinstall skill with it (CROW-1011);
    // both run the binary on the daemon host, so a remote session gets neither.
    body.appendChild(S.isLocal
      ? corveilField()
      : S.textField('Path to corveil binary', S.cfg.defaults.binaries, 'corveil',
        { readonly: true, help: 'The corveil binary path is editable only from a local browser (on the machine running crowd).' }));
    if (typeof S.cfg.defaults.corveilAutoUpdate !== 'boolean') {
      S.cfg.defaults.corveilAutoUpdate = true;
    }
    S.cfg.defaults.corveilVersion = S.cfg.defaults.corveilVersion || 'latest';
    body.appendChild(S.toggleField('Auto-download corveil CLI', S.cfg.defaults, 'corveilAutoUpdate',
      'On by default. Crow downloads the host-platform binary from the public corveil/corveil-releases repo, verifies its checksum, and links it. When on, Crow owns the path above (a source-build is adopted). Turn this off to keep an operator path, including out/.'));
    body.appendChild(S.textField('corveil version', S.cfg.defaults, 'corveilVersion',
      { help: "Use 'latest' or pin a tag such as v0.4.32. The -releases mirror can trail source by a day." }));

    body.appendChild(S.group('Sidebar'));
    body.appendChild(S.toggleField('Hide session details', S.cfg.sidebar, 'hideSessionDetails',
      'Hides ticket title and repo/branch lines in sidebar rows.'));
    if (S.cfg.sidebar.brandmarkColor !== 'pink') S.cfg.sidebar.brandmarkColor = 'gold';
    body.appendChild(S.selectField('Brandmark color', S.cfg.sidebar, 'brandmarkColor', [
      ['gold', 'Gold, Crow\'s accent (default)'], ['pink', 'Pink, Corveil\'s'],
    ], { help: 'Colors the particle crow: the sidebar and empty-state animation, the favicon, the login card and About. The UI accent stays gold. CLI: crow ui set --brandmark-color gold|pink.' }));

    body.appendChild(S.group('Chat view (experimental)'));
    S.cfg.chatView = S.cfg.chatView || { enabled: false };
    body.appendChild(S.toggleField('Show the Terminal | Chat toggle', S.cfg.chatView, 'enabled',
      'Adds a Chat view to session headers: the agent\'s transcript as messages, with a / menu and context meter. Agents still run in the terminal. CLI: crow ui set --chat-view true|false.'));

    body.appendChild(S.group('Terminal Scroll'));
    body.appendChild(S.selectField('Wheel speed — plain shell', S.cfg.terminal, 'wheelScrollLines', [
      [1, '1 line / notch'], [2, '2 lines / notch'], [3, '3 lines / notch (default)'], [5, '5 lines / notch'], [8, '8 lines / notch'],
    ], { number: true, help: 'Local scrollback lines scrolled per wheel notch on shell/review surfaces.' }));
    body.appendChild(S.selectField('Wheel speed — agent surfaces', S.cfg.terminal, 'agentWheelNotches', [
      [1, '1 notch / notch (default)'], [2, '2 notches / notch'], [3, '3 notches / notch'],
    ], { number: true, help: 'Wheel reports forwarded to Claude Code / Cursor per physical notch. Raise if agent scrolling feels too slow.' }));

    body.appendChild(S.group('Telemetry'));
    body.appendChild(S.toggleField('Enable session analytics', S.cfg.telemetry, 'enabled',
      'Collects cost/token/tool metrics via OpenTelemetry. Requires app restart.'));
    body.appendChild(S.textField('OTLP receiver port', S.cfg.telemetry, 'port', { number: true, type: 'number' }));
    body.appendChild(S.selectField('Retention', S.cfg.telemetry, 'retentionDays', [
      [30, '30 days'], [90, '90 days'], [180, '6 months'], [365, '1 year'], [0, 'Forever'],
    ], { number: true }));

    body.appendChild(S.group('Session Cleanup'));
    body.appendChild(S.toggleField('Auto-delete completed sessions', S.cfg.cleanup, 'enabled',
      'Deletes completed/archived sessions after the retention period (incl. worktree + branch). Manager, virtual, and locked sessions are never deleted.'));
    body.appendChild(S.selectField('Retention', S.cfg.cleanup, 'retentionHours', [
      [1, '1 hour'], [4, '4 hours'], [8, '8 hours'], [24, '1 day'], [72, '3 days'], [168, '7 days'], [720, '30 days'],
    ], { number: true }));

    // Session-log upload tuning (CROW-1070). Global collector behavior only —
    // per-workspace opt-in (and the reused Corveil gateway) live on each workspace
    // under Settings → Workspaces. No credential here.
    S.cfg.logSync = S.cfg.logSync || {};
    body.appendChild(S.group('Session logs'));
    body.appendChild(el('div', 'st-help',
      'Timing and size limits for the session-transcript upload. Opt a workspace in — and configure its AI gateway — under Settings → Workspaces.'));
    body.appendChild(S.selectField('Quiet period', S.cfg.logSync, 'quietPeriodMinutes', [
      [5, '5 minutes'], [15, '15 minutes'], [30, '30 minutes (default)'], [60, '1 hour'], [120, '2 hours'],
    ], { number: true, help: 'Wait this long after a session’s last activity before capturing its transcript (a session is uploaded once, when quiescent).' }));
    body.appendChild(S.selectField('Ledger retention', S.cfg.logSync, 'retentionDays', [
      [30, '30 days (default)'], [90, '90 days'], [180, '6 months'], [365, '1 year'], [0, 'Forever'],
    ], { number: true, help: 'How long the local upload ledger keeps a record of each session before pruning.' }));
    body.appendChild(S.textField('Max upload size (bytes)', S.cfg.logSync, 'maxUploadBytes',
      { number: true, type: 'number', help: 'Per-transcript upload cap, measured after gzip compression (default 8388608, Corveil’s limit). Transcripts still larger once compressed are truncated and flagged.' }));
  }

  // ---- SDK runtime flag (#1614) --------------------------------------------
  //
  // Two layers: the global opt-in (sdkRuntime.enabled), then the runtime new
  // coding sessions, new reviews, scheduled job runs and new Managers get while
  // it is on (sdkRuntime.byKind.work, .review (crow#1635), .job (crow#1633) and
  // .manager (crow#1634)). Lives in the Agent group, apart from the Chat view,
  // which only changes how a terminal session's transcript is shown. Saved with
  // the rest of the config through set-config; `crow agents set --sdk-runtime /
  // --work-runtime / --review-runtime / --job-runtime / --manager-runtime`
  // writes the same fields. Below the selects, the suggested next message
  // (sdkRuntime.promptSuggestions, crow#1734; `--sdk-prompt-suggestions`), on
  // unless it is false.

  // The rendered controls, so syncSdkRuntime can update them in place.
  let sdkToggle = null;
  let sdkWorkSelect = null;
  let sdkReviewSelect = null;
  let sdkJobSelect = null;
  let sdkManagerSelect = null;
  let sdkSuggestionsToggle = null;

  // A config block as Swift might send it, or as a hand edit left it, reduced to
  // the two values the controls show. Anything unexpected reads as off/terminal.
  function normalizeSdkRuntime(block) {
    const src = (block && typeof block === 'object') ? block : {};
    const byKind = (src.byKind && typeof src.byKind === 'object' && !Array.isArray(src.byKind))
      ? src.byKind : {};
    return { enabled: src.enabled === true, byKind };
  }

  function renderSdkRuntime(body) {
    const fresh = normalizeSdkRuntime(S.cfg.sdkRuntime);
    const rt = S.cfg.sdkRuntime = Object.assign(S.cfg.sdkRuntime || {}, fresh);
    const toggle = S.toggleField('Run sessions on the Agent SDK (experimental)', rt, 'enabled',
      'Off by default. While off, every session runs its agent in a terminal. Turn it on to pick a runtime per session kind below. Separate from the Chat view. CLI: crow agents set --sdk-runtime true|false.');
    const select = S.selectField('New coding sessions run in', rt.byKind, 'work', [
      ['terminal', 'Terminal'], ['sdk', 'Agent SDK'],
    ], { help: 'Applies to new coding sessions while the toggle above is on. CLI: crow agents set --work-runtime terminal|sdk.' });
    const reviewSelect = S.selectField('New reviews run in', rt.byKind, 'review', [
      ['terminal', 'Terminal'], ['sdk', 'Agent SDK'],
    ], { help: 'Applies to new PR reviews by Claude Code while the toggle above is on. On the Agent SDK, the review loads none of the pull request\'s own .claude/ settings, CLAUDE.md or .mcp.json. CLI: crow agents set --review-runtime terminal|sdk.' });
    // Scheduled jobs (crow#1633): the default for jobs that don't pick their
    // own runtime in Settings → Jobs.
    const jobSelect = S.selectField('Scheduled jobs run in', rt.byKind, 'job', [
      ['terminal', 'Terminal'], ['sdk', 'Agent SDK'],
    ], { help: 'Applies to scheduled job runs while the toggle above is on, unless the job picks its own runtime in Jobs. On the Agent SDK each prompt is one turn. Claude Code only: jobs with another agent, and Manager jobs, run in a terminal. CLI: crow agents set --job-runtime terminal|sdk.' });
    // Managers (crow#1634).
    const managerSelect = S.selectField('New Managers run in', rt.byKind, 'manager', [
      ['terminal', 'Terminal'], ['sdk', 'Agent SDK'],
    ], { help: 'Applies to new Managers (New Manager, Scratch, crow:auto) while the toggle above is on, with Claude Code only. Move an existing Manager with its header pill. CLI: crow agents set --manager-runtime terminal|sdk.' });
    // The suggested next message (crow#1734). On unless stored as false, so
    // toggleField's own `!!value` is corrected below.
    const suggestions = S.toggleField('Suggest your next message', rt, 'promptSuggestions',
      'After each reply in an SDK session, Claude suggests what you might send next, grayed out in the message box. Tab or Option+click uses it. Each suggestion is a small extra model call. CLI: crow agents set --sdk-prompt-suggestions true|false.');
    sdkToggle = toggle.querySelector('input');
    sdkWorkSelect = select.querySelector('select');
    sdkReviewSelect = reviewSelect.querySelector('select');
    sdkJobSelect = jobSelect.querySelector('select');
    sdkManagerSelect = managerSelect.querySelector('select');
    sdkSuggestionsToggle = suggestions.querySelector('input');
    sdkToggle.classList.add('st-sdk-runtime-toggle');
    sdkWorkSelect.classList.add('st-sdk-runtime-work');
    sdkReviewSelect.classList.add('st-sdk-runtime-review');
    sdkJobSelect.classList.add('st-sdk-runtime-job');
    sdkManagerSelect.classList.add('st-sdk-runtime-manager');
    sdkSuggestionsToggle.classList.add('st-sdk-prompt-suggestions');
    sdkSuggestionsToggle.checked = rt.promptSuggestions !== false;
    // An absent byKind entry means Terminal; show it as such.
    sdkWorkSelect.value = rt.byKind.work === 'sdk' ? 'sdk' : 'terminal';
    sdkReviewSelect.value = rt.byKind.review === 'sdk' ? 'sdk' : 'terminal';
    sdkJobSelect.value = rt.byKind.job === 'sdk' ? 'sdk' : 'terminal';
    sdkManagerSelect.value = rt.byKind.manager === 'sdk' ? 'sdk' : 'terminal';
    const sels = [sdkWorkSelect, sdkReviewSelect, sdkJobSelect, sdkManagerSelect, sdkSuggestionsToggle];
    for (const sel of sels) sel.disabled = !rt.enabled;
    const onToggle = sdkToggle.onchange;
    sdkToggle.onchange = () => { onToggle(); for (const sel of sels) sel.disabled = !rt.enabled; };
    body.appendChild(toggle);
    body.appendChild(select);
    body.appendChild(reviewSelect);
    body.appendChild(jobSelect);
    body.appendChild(managerSelect);
    body.appendChild(suggestions);
  }

  // Called by loadUIConfig (rpc.js) on every config load, including the
  // `configReloaded` push a CLI write triggers. Refreshes the open modal's copy
  // of sdkRuntime and its controls, so `crow agents set --sdk-runtime` shows
  // here within the ~2 s poll. Skipped while Settings has unsaved edits: the
  // working copy is what the user is about to save. Values are updated in place
  // because the controls' handlers hold these objects.
  T.syncSdkRuntime = function (block) {
    if (!window.CrowSettings || !S.backdrop || !S.cfg || S.dirty) return;
    const fresh = normalizeSdkRuntime(block);
    const rt = S.cfg.sdkRuntime = S.cfg.sdkRuntime || {};
    rt.enabled = fresh.enabled;
    rt.byKind = (rt.byKind && typeof rt.byKind === 'object') ? rt.byKind : {};
    for (const k of Object.keys(rt.byKind)) delete rt.byKind[k];
    Object.assign(rt.byKind, fresh.byKind);
    // No control here, but a save writes the whole block back: keep the
    // value `crow agents set --sdk-continue-after-restart` stored (#1625).
    const cont = block && typeof block === 'object' ? block.continueAfterRestart : undefined;
    if (typeof cont === 'boolean') rt.continueAfterRestart = cont;
    else delete rt.continueAfterRestart;
    // Likewise `--sdk-prompt-suggestions` (#1734), which has a control.
    const sugg = block && typeof block === 'object' ? block.promptSuggestions : undefined;
    if (typeof sugg === 'boolean') rt.promptSuggestions = sugg;
    else delete rt.promptSuggestions;
    if (sdkToggle && sdkToggle.isConnected) sdkToggle.checked = rt.enabled;
    if (sdkWorkSelect && sdkWorkSelect.isConnected) {
      sdkWorkSelect.value = rt.byKind.work === 'sdk' ? 'sdk' : 'terminal';
      sdkWorkSelect.disabled = !rt.enabled;
    }
    if (sdkReviewSelect && sdkReviewSelect.isConnected) {
      sdkReviewSelect.value = rt.byKind.review === 'sdk' ? 'sdk' : 'terminal';
      sdkReviewSelect.disabled = !rt.enabled;
    }
    if (sdkJobSelect && sdkJobSelect.isConnected) {
      sdkJobSelect.value = rt.byKind.job === 'sdk' ? 'sdk' : 'terminal';
      sdkJobSelect.disabled = !rt.enabled;
    }
    if (sdkManagerSelect && sdkManagerSelect.isConnected) {
      sdkManagerSelect.value = rt.byKind.manager === 'sdk' ? 'sdk' : 'terminal';
      sdkManagerSelect.disabled = !rt.enabled;
    }
    if (sdkSuggestionsToggle && sdkSuggestionsToggle.isConnected) {
      sdkSuggestionsToggle.checked = rt.promptSuggestions !== false;
      sdkSuggestionsToggle.disabled = !rt.enabled;
    }
  };

  // Local to this browser (localStorage). Not part of the daemon config, so it
  // applies immediately and does not mark Settings dirty.
  function appearanceField() {
    const current = (window.CrowTheme && CrowTheme.preference()) || 'system';
    const sel = el('select', 'st-select');
    for (const [val, lab] of [['system', 'System'], ['light', 'Light'], ['dark', 'Dark']]) {
      const o = el('option', null, lab);
      o.value = val;
      if (val === current) o.selected = true;
      sel.appendChild(o);
    }
    sel.onchange = () => {
      if (window.CrowTheme) CrowTheme.setPreference(sel.value);
    };
    const help = el('div', 'st-help');
    const field = S.field('Theme', sel);
    field.appendChild(help);
    syncThemeAvailability(sel, help);
    return { field, select: sel, help };
  }

  // A dark-only skin (CROW-1333) pins dark, so Light is disabled while it is
  // selected and the help says why. The stored preference is left alone: it
  // comes back when the user picks a skin that has a light palette.
  function syncThemeAvailability(sel, help) {
    const lightOK = !window.CrowTheme || CrowTheme.lightAvailable();
    for (const o of sel.options) {
      if (o.value === 'light') o.disabled = !lightOK;
    }
    help.textContent = lightOK
      ? 'Follows this device’s appearance unless you choose Light or Dark. Saved in this browser.'
      : 'This skin is dark only, so Crow stays dark here. Saved in this browser.';
  }

  // Skin (CROW-1333): the palette, from crowd's /skins.json. Per browser, like
  // Theme. Switching repaints everything, live terminals included, with no reload.
  function skinField(themeSelect) {
    const sel = el('select', 'st-select');
    const current = (window.CrowTheme && CrowTheme.skin()) || 'corveil';
    const placeholder = el('option', null, current === 'corveil' ? 'Corveil' : current);
    placeholder.value = current;
    placeholder.selected = true;
    sel.appendChild(placeholder);
    const field = S.field('Skin', sel,
      'The palette for this browser. Saved in this browser; Default follows the skin set with `crow skin default`.');
    if (!window.CrowTheme) { sel.disabled = true; return field; }

    // The first option follows the daemon-wide default (`crow skin default`,
    // CROW-1334); picking a named skin pins this browser to it. Custom skins
    // sit beside the built-ins.
    const label = (s) => s.light === false ? s.name + ' (dark only)' : s.name;
    const render = (catalog) => {
      if (!catalog || !catalog.skins.length) return;
      sel.textContent = '';
      const chosen = CrowTheme.chosenSkin();
      const def = catalog.skins.find((s) => s.id === catalog.default) || catalog.skins[0];
      const follow = el('option', null, 'Default (' + label(def) + ')');
      follow.value = '';
      follow.selected = !chosen;
      sel.appendChild(follow);
      for (const s of catalog.skins) {
        const o = el('option', null, s.builtin === false ? label(s) + ' — custom' : label(s));
        o.value = s.id;
        if (s.id === chosen) o.selected = true;
        sel.appendChild(o);
      }
      // The catalog is what tells theme.js whether this skin has a light
      // palette when nothing is cached yet, so re-sync Light now rather than
      // waiting for the next crow-theme.
      syncThemeFromSkin();
    };
    CrowTheme.skins().then(render)
      .catch(() => { /* keep the placeholder; the current skin still applies */ });
    // A skin added, removed or made default elsewhere (`crow skin …`) reaches
    // this page through theme.js's poll; re-list so the picker matches.
    const onSkins = (e) => {
      if (!sel.isConnected) { window.removeEventListener('crow-skins', onSkins); return; }
      render(e.detail);
    };
    window.addEventListener('crow-skins', onSkins);

    sel.onchange = () => {
      sel.disabled = true;
      CrowTheme.setSkin(sel.value || null)
        .catch(() => { sel.value = CrowTheme.chosenSkin() || ''; }) // crowd unreachable: show what still applies
        .finally(() => { sel.disabled = false; });
    };
    // Re-sync the Theme control off the event the skin switch fires.
    function syncThemeFromSkin() {
      const help = themeSelect.parentNode && themeSelect.parentNode.querySelector('.st-help');
      if (help) syncThemeAvailability(themeSelect, help);
    }
    const onTheme = () => {
      if (!sel.isConnected) { window.removeEventListener('crow-theme', onTheme); return; }
      syncThemeFromSkin();
    };
    window.addEventListener('crow-theme', onTheme);
    return field;
  }

  // Path + Verify + Reinstall skill for the Corveil CLI (CROW-1011).
  //
  // Both buttons existed in the retired macOS app and were lost with it; until
  // now this section told people to go use a desktop app that no longer exists.
  // Unlike the rest of General they are actions rather than config fields, so
  // they POST immediately (no Save) to a local-only endpoint — the daemon
  // executes the binary at this path, which is why the caller only builds this
  // for a local browser and renders a read-only field otherwise.
  //
  // The input is built here rather than by `textField` so the buttons can read
  // and watch it directly. That matters: they act on the value CURRENTLY IN THE
  // FIELD, saved or not, which is the point of a Verify button — you check a
  // path before committing it.
  function corveilField() {
    const wrap = el('div', 'st-field');
    wrap.appendChild(el('label', 'st-label', 'Path to corveil binary'));

    const input = el('input', 'st-input');
    input.type = 'text';
    input.placeholder = '/path/to/corveil';
    input.value = S.cfg.defaults.binaries.corveil || '';
    wrap.appendChild(input);
    wrap.appendChild(el('div', 'st-help',
      'Leave blank to let Crow auto-download (when enabled below), or point at a source build. When auto-download is on, Crow owns this path and will replace a source-build with the managed CLI. Turn auto-download off to keep an operator path.'));

    const row = el('div', 'st-row-actions');
    row.style.marginTop = '8px';
    const verify = el('button', 'action-btn', 'Verify');
    verify.type = 'button';
    const reinstall = el('button', 'action-btn', 'Reinstall skill');
    reinstall.type = 'button';
    row.appendChild(verify);
    row.appendChild(reinstall);
    wrap.appendChild(row);

    // One result line for both buttons — they report the same thing about the
    // same binary, and two lines would leave a stale verdict sitting next to a
    // fresh one. The retired desktop app coalesced them for that reason.
    const status = el('div', 'st-perm-status', '');
    status.style.marginTop = '6px';
    wrap.appendChild(status);

    let running = false;
    const reinstallHint = 'Reinstall the bundled /query-corveil skill from this binary — '
      + 'picks up a rebuilt corveil without restarting Crow.';
    // A blank path has nothing to run. Re-evaluated on every keystroke rather
    // than at build time, so typing a path enables the buttons without a save.
    function sync() {
      const empty = !input.value.trim();
      verify.disabled = running || empty;
      reinstall.disabled = running || empty;
      verify.title = empty ? 'Set the Corveil CLI path first.' : '';
      reinstall.title = empty ? 'Set the Corveil CLI path first.' : reinstallHint;
    }

    input.oninput = () => {
      S.cfg.defaults.binaries.corveil = input.value;
      S.markDirty();
      sync();
    };

    // Only one action at a time: a slow Verify must not land its answer under a
    // Reinstall clicked after it.
    async function act(button, action, runningLabel, idleLabel) {
      running = true;
      sync();
      button.textContent = runningLabel;
      status.textContent = '';
      try {
        const result = await S.postConfig('/config/corveil', { action, path: input.value.trim() });
        status.textContent = (result.ok ? '✓ ' : '✗ ') + (result.message || '');
      } catch (err) {
        status.textContent = '✗ ' + (err.message || err);
      }
      button.textContent = idleLabel;
      running = false;
      sync();
    }

    verify.onclick = () => act(verify, 'verify', 'Verifying…', 'Verify');
    reinstall.onclick = () => act(reinstall, 'reinstall-skill', 'Reinstalling…', 'Reinstall skill');

    sync();
    return wrap;
  }

  // "Start Crow at login" (CROW-769). Unlike the rest of General this is not a
  // config field: it registers a launch agent on the machine running crowd, so
  // the toggle POSTs immediately (no Save) and — like the web password and the
  // AI gateways — only a local browser may change it.
  function renderAutostart(body) {
    body.appendChild(S.group('Autostart'));
    if (!S.autostart) {
      body.appendChild(S.readonlyNote('Could not read the autostart status from crowd.'));
      return;
    }
    if (!S.autostart.supported || !S.isLocal) {
      body.appendChild(S.readonlyNote(S.autostart.supported
        ? S.autostart.message + ' Autostart is changed only from a local browser (on the machine running crowd).'
        : S.autostart.message));
      return;
    }

    const row = el('label', 'st-switch-row');
    const input = el('input', 'st-switch');
    input.type = 'checkbox';
    input.checked = !!S.autostart.enabled;
    input.onchange = async () => {
      input.disabled = true;
      try {
        S.autostart = await S.postConfig('/autostart', { enabled: input.checked });
      } catch (err) {
        alertModal('Could not change autostart: ' + (err.message || err));
        input.checked = !input.checked;
      }
      input.disabled = false;
      S.render();
    };
    row.appendChild(input);
    row.appendChild(el('span', 'st-switch-label', 'Start Crow at login'));
    const f = el('div', 'st-field');
    f.appendChild(row);
    f.appendChild(el('div', 'st-help', S.autostart.message));
    body.appendChild(f);

    // A plist left pointing at a crowd that has since moved — one click re-points it.
    if (S.autostart.stale) {
      const fix = el('button', 'action-primary', 'Re-point to this crowd');
      fix.onclick = async () => {
        fix.disabled = true;
        try { S.autostart = await S.postConfig('/autostart', { enabled: true }); }
        catch (err) { alertModal('Could not re-point autostart: ' + (err.message || err)); }
        S.render();
      };
      body.appendChild(S.field(null, fix));
    }
  }

  T.general = renderGeneral;
})();
