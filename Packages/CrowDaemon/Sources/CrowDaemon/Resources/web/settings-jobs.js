'use strict';
// Crow web UI — Settings → Jobs (CROW-1160).
// Job list, stacked sub-form, and schedule editors.
(function () {
  const T = window.CrowSettingsTabs = window.CrowSettingsTabs || {};
  const S = new Proxy({}, {
    get(_, k) { return window.CrowSettings[k]; },
    set(_, k, v) { window.CrowSettings[k] = v; return true; },
  });

  const WEEKDAYS = [[1, 'Sun'], [2, 'Mon'], [3, 'Tue'], [4, 'Wed'], [5, 'Thu'], [6, 'Fri'], [7, 'Sat']];
  // Where a job runs (CROW-1606). Missing `target` is a repo job.
  const TARGETS = [
    ['repo', 'A repo (a fresh worktree and session each run)'],
    ['manager', 'A Manager (its prompts go to that Manager)'],
    ['newManager', 'A new Manager each run'],
  ];
  // A shared job runs on whichever machine claims its period: in a repo or a
  // fresh Manager there (#1709), never an existing Manager, which is one
  // machine's (CROW-1606).
  const SHARED_TARGETS = TARGETS.filter((t) => t[0] !== 'manager');
  const NEW_MANAGER_HELP = 'No repo or worktree. Each run opens a Manager tagged with this workspace, seeded with the first prompt. '
    + 'On the Agent SDK when new Managers run there; the run ends with its last turn. '
    + 'Those Managers stay open until you close them, so a short interval piles them up: schedule this in hours or days.';
  // Where a repo job's runs run their agent (crow#1633). '' is the default:
  // follow Settings → Experimental "Scheduled jobs run in". Local jobs keep it as
  // `agentRuntime` in config.json, shared jobs as `agent_runtime` (job-edit).
  const RUNTIMES = [['terminal', 'Terminal'], ['sdk', 'Agent SDK']];

  function sdkRuntimeOn() {
    return !!(S.cfg.sdkRuntime && S.cfg.sdkRuntime.enabled === true);
  }

  function defaultJobRuntime() {
    const byKind = S.cfg.sdkRuntime && S.cfg.sdkRuntime.byKind;
    return byKind && byKind.job === 'sdk' ? 'sdk' : 'terminal';
  }

  function jobRuntimeLabel(value) {
    const hit = RUNTIMES.find((r) => r[0] === value);
    return hit ? hit[1] : value;
  }

  // The job's Runtime select. Shown only while the SDK runtime flag is on and
  // only for repo jobs: a Manager job runs on its Manager's runtime.
  function runtimeField(d, key) {
    const sel = el('select', 'st-select st-job-runtime');
    const options = [['', 'Default (' + jobRuntimeLabel(defaultJobRuntime()) + ')']].concat(RUNTIMES);
    for (const [val, lab] of options) {
      const o = el('option', null, lab);
      o.value = val;
      if ((d[key] || '') === val) o.selected = true;
      sel.appendChild(o);
    }
    sel.onchange = () => {
      if (sel.value) d[key] = sel.value;
      else if (key === 'agentRuntime') delete d[key];
      else d[key] = null;
      S.markDirty();
    };
    return S.field('Runtime', sel,
      'Agent SDK runs each prompt as one turn, the next sent once the last one finished, and opens the run in the SDK view. '
        + 'Claude Code, and Codex and OpenCode where the host check says they start: with another agent the run uses a terminal. CLI: crow job edit --runtime terminal|sdk|default.');
  }

  // Manager sessions from the sidebar's list (sidebar.js), for the picker.
  function managerSessions() {
    const list = (typeof sessions !== 'undefined' && Array.isArray(sessions)) ? sessions : [];
    return list.filter((s) => s.kind === 'manager');
  }
  function managerName(id) {
    const m = managerSessions().find((s) => String(s.id).toLowerCase() === String(id || '').toLowerCase());
    return m ? m.name : (id ? 'missing Manager ' + String(id).slice(0, 8) : '(no Manager)');
  }

  // Shared jobs (CROW-1607, ADR 0036) live in the shared jobs repo, not in
  // cfg.jobs, so they're read with job-list and changed with the job-* RPCs
  // right away rather than by the Settings Save. Refetched when the tab is
  // drawn and the last fetch is older than STALE_MS, and after every change.
  const STALE_MS = 15000;
  const shared = { jobs: [], repo: null, loadedAt: 0, loading: false, error: null };

  async function loadShared() {
    shared.loading = true;
    try {
      const [list, repo] = await Promise.all([rpc('job-list', {}), rpc('job-shared-repo-get', {})]);
      shared.jobs = ((list && list.jobs) || []).filter((j) => j.shared);
      shared.repo = repo || null;
      shared.error = null;
    } catch (e) {
      shared.error = e.message || String(e);
    }
    shared.loading = false;
    shared.loadedAt = Date.now();
    // Settings may have closed while the fetch was out: render() would reopen it.
    if (S.backdrop && S.activeTab === 'jobs' && !S.subForm) S.render();
  }

  // Re-read config.json after share/unshare moved a job in or out of it, so a
  // later Save doesn't put back what the daemon just took out.
  async function reloadConfig() {
    const res = await rpc('get-config', {});
    if (res && res.config) S.cfg = JSON.parse(res.config);
  }

  async function sharedAction(btn, fn) {
    if (S.dirty) {
      S.setRowIcon(btn, 'cross'); btn.title = 'Save changes first';
      setTimeout(() => { if (S.backdrop) S.render(); }, 1200);
      return;
    }
    btn.disabled = true; S.setRowIcon(btn, 'dots');
    try { await fn(); }
    catch (e) { alertModal('Shared job change failed: ' + (e.message || e)); }
    await loadShared();
  }

  // ---- Jobs ---------------------------------------------------------------

  function renderJobs(body) {
    S.cfg.jobs = S.cfg.jobs || [];
    body.appendChild(S.group('Auto-permission mode'));
    body.appendChild(S.toggleField('Run scheduled jobs in auto permission mode', S.cfg, 'jobsAutoPermissionMode',
      'Passes --permission-mode auto so jobs can run crow/gh/git without per-call approval (a run on the Agent SDK starts in auto mode). An OpenCode run on the Agent SDK asks you anyway: OpenCode has no sandbox, so letting it run without asking is its own choice in Experimental. Takes effect on next run.'));

    body.appendChild(S.group('Jobs'));
    if (!S.cfg.jobs.length) body.appendChild(el('div', 'st-empty', 'No jobs configured.'));
    const canShare = !!(S.cfg.sharedJobs && shared.repo && shared.repo.configured);
    for (const job of S.cfg.jobs) {
      const last = (job.runs || [])[0];
      const row = S.listRow(
        job.name || '(unnamed)',
        jobScope(job) + ' · ' + scheduleSummary(job.schedule)
          + (job.agentRuntime === 'sdk' && job.target !== 'manager' && job.target !== 'newManager' ? ' · Agent SDK' : '')
          + (job.enabled ? '' : ' · disabled')
          + (last ? ' · last run ' + runOutcome(last) : ''),
        () => { S.subForm = { kind: 'job', draft: S.deepCopy(job), isNew: false }; S.render(); },
        () => { S.cfg.jobs = S.cfg.jobs.filter((x) => x.id !== job.id); S.markDirty(); S.render(); });
      const dup = S.iconBtn('copy', 'Duplicate');
      dup.onclick = () => {
        const copy = S.deepCopy(job);
        copy.id = S.uuid();
        copy.name = (job.name || 'job') + ' copy';
        copy.enabled = false;
        delete copy.lastRunAt;
        copy.runs = [];
        S.cfg.jobs.push(copy);
        S.markDirty();
        S.render();
      };
      row.querySelector('.st-row-actions').insertBefore(dup, row.querySelector('.st-row-actions').firstChild);
      // Run this job on demand (mirrors the desktop's play button). Acts on the
      // persisted job, so nudge the user to save pending edits first (CROW-593).
      const run = S.iconBtn('play', 'Run now');
      run.onclick = async () => {
        if (S.dirty) { S.setRowIcon(run, 'cross'); run.title = 'Save changes first'; setTimeout(() => { S.setRowIcon(run, 'play'); run.title = 'Run now'; }, 1200); return; }
        run.disabled = true; run.title = 'Running…'; S.setRowIcon(run, 'dots');
        try { await rpc('run-job', { job_id: job.id }); run.title = 'Started'; S.setRowIcon(run, 'check'); }
        catch (e) { run.title = 'Failed'; S.setRowIcon(run, 'cross'); }
        setTimeout(() => { run.disabled = false; run.title = 'Run now'; S.setRowIcon(run, 'play'); }, 1500);
      };
      row.querySelector('.st-row-actions').insertBefore(run, row.querySelector('.st-row-actions').firstChild);
      // Inline enable/disable (CROW-615) — same dirty/save path as Duplicate/Delete.
      const enable = el('input', 'st-switch st-row-switch');
      enable.type = 'checkbox';
      enable.checked = !!job.enabled;
      enable.title = job.enabled ? 'Disable job' : 'Enable job';
      enable.setAttribute('aria-label', enable.title);
      enable.onchange = () => {
        job.enabled = enable.checked;
        S.markDirty();
        S.render();
      };
      row.querySelector('.st-row-actions').insertBefore(enable, row.querySelector('.st-row-actions').firstChild);
      if (last && last.detail) row.querySelector('.st-row-sub').title = last.detail;
      // A job that targets an existing Manager stays local: that Manager is
      // on this machine (CROW-1606). A fresh-Manager job can go (#1709).
      if (canShare && job.target !== 'manager') {
        const share = S.iconBtn('share', 'Share: move to the shared jobs repo');
        share.onclick = () => sharedAction(share, async () => {
          await rpc('job-share', { job_id: job.id });
          await reloadConfig();
        });
        row.querySelector('.st-row-actions').insertBefore(share, row.querySelector('.st-row-actions').firstChild);
      }
      body.appendChild(row);
    }
    const add = el('button', 'st-add', '+ Add job');
    add.onclick = () => {
      S.subForm = {
        kind: 'job', isNew: true,
        draft: { id: S.uuid(), name: '', target: 'repo', workspace: '', repo: '', prompts: [''], schedule: { type: 'interval', seconds: 86400 }, enabled: true },
      };
      S.render();
    };
    body.appendChild(add);
    renderShared(body);
  }

  // ---- Shared jobs --------------------------------------------------------

  function renderShared(body) {
    if (!shared.loading && Date.now() - shared.loadedAt > STALE_MS) loadShared();

    body.appendChild(S.group('Shared jobs'));
    body.appendChild(S.readonlyNote(
      'A shared job has one definition every operator sees, and one machine fires it per period. '
      + 'Every operator picks the same repo; Crow keeps the jobs in its refs/crow/* refs, never in a branch.'));
    S.cfg.workspaces = S.cfg.workspaces || [];
    const repoDraft = S.cfg.sharedJobs ? S.deepCopy(S.cfg.sharedJobs) : { workspace: '', repo: '' };
    const commitRepo = () => {
      const ws = (repoDraft.workspace || '').trim(), repo = (repoDraft.repo || '').trim();
      S.cfg.sharedJobs = ws && repo ? { workspace: ws, repo: repo } : null;
    };
    const wsOptions = [['', '(none: no shared jobs on this machine)']]
      .concat(S.cfg.workspaces.map((w) => [w.name, w.name]));
    const wsField = S.selectField('Shared repo workspace', repoDraft, 'workspace', wsOptions);
    wsField.querySelector('select').addEventListener('change', commitRepo);
    body.appendChild(wsField);
    const repoField = S.textField('Shared repo', repoDraft, 'repo', { placeholder: 'owner/repo' });
    repoField.querySelector('input').addEventListener('input', commitRepo);
    body.appendChild(repoField);

    const r = shared.repo;
    if (r && r.configured) {
      const when = r.last_refresh_at ? new Date(r.last_refresh_at).toLocaleString() : 'not yet';
      // Every operator should see the same remote here; a fork each means two
      // separate sets of shared jobs.
      const where = r.remote_url ? 'Remote ' + r.remote_url + '. ' : '';
      body.appendChild(S.readonlyNote(r.error ? 'Shared repo: ' + r.error : where + 'Last fetched ' + when + '.'));
    } else if (shared.error) {
      body.appendChild(S.readonlyNote('Shared jobs: ' + shared.error));
    }

    if (!shared.jobs.length) {
      body.appendChild(el('div', 'st-empty',
        r && r.configured ? 'No shared jobs yet. Use the share button on a job above.' : 'No shared jobs repo set.'));
      return;
    }
    for (const job of shared.jobs) {
      const row = S.listRow(
        job.name || '(unnamed)',
        sharedSummary(job),
        () => { S.subForm = { kind: 'job', draft: S.deepCopy(job), isNew: false }; S.render(); },
        async () => {
          if (!await confirmModal('Delete "' + job.name + '" for every operator?',
            { title: 'Delete shared job', okLabel: 'Delete', danger: true })) return;
          try { await rpc('job-delete', { job_id: job.id }); }
          catch (e) { alertModal('Delete failed: ' + (e.message || e)); }
          await loadShared();
        });
      const actions = row.querySelector('.st-row-actions');
      const unshare = S.iconBtn('unshare', 'Unshare: keep it on this machine only');
      unshare.onclick = () => sharedAction(unshare, async () => {
        await rpc('job-unshare', { job_id: job.id });
        await reloadConfig();
      });
      actions.insertBefore(unshare, actions.firstChild);
      const run = S.iconBtn('play', 'Run now on this machine');
      run.onclick = async () => {
        run.disabled = true; S.setRowIcon(run, 'dots');
        try { await rpc('run-job', { job_id: job.id }); S.setRowIcon(run, 'check'); }
        catch (e) { S.setRowIcon(run, 'cross'); }
        setTimeout(() => { run.disabled = false; S.setRowIcon(run, 'play'); }, 1500);
      };
      actions.insertBefore(run, actions.firstChild);
      const enable = el('input', 'st-switch st-row-switch');
      enable.type = 'checkbox';
      enable.checked = !!job.enabled;
      enable.title = job.enabled ? 'Disable for everyone' : 'Enable for everyone';
      enable.setAttribute('aria-label', enable.title);
      enable.onchange = async () => {
        enable.disabled = true;
        try { await rpc(enable.checked ? 'job-enable' : 'job-disable', { job_id: job.id }); }
        catch (e) { alertModal('Change failed: ' + (e.message || e)); }
        await loadShared();
      };
      actions.insertBefore(enable, actions.firstChild);
      body.appendChild(row);
    }
  }

  function sharedSummary(job) {
    const parts = [jobScope(job), scheduleSummary(job.schedule) + (job.time_zone ? ' ' + job.time_zone : '')];
    if (job.agent_runtime === 'sdk' && job.target !== 'newManager') parts.push('Agent SDK');
    if (job.last_run_at) {
      parts.push('last run by ' + (job.last_run_by || '?') + ' on ' + (job.last_run_machine || '?')
        + ', ' + new Date(job.last_run_at).toLocaleString());
    } else {
      parts.push('not run yet');
    }
    if (job.edited_by) parts.push('edited by ' + job.edited_by + ' on ' + (job.edited_on || '?'));
    if (!job.enabled) parts.push('disabled');
    return parts.join(' · ');
  }

  // Save a shared job's edits straight to the shared repo (the sub-form's Done).
  async function commitSharedJob(d) {
    const before = shared.jobs.find((j) => j.id === d.id) || {};
    const params = { job_id: d.id, name: d.name.trim(), prompts: d.prompts, schedule: d.schedule };
    if (d.target === 'newManager') {
      // `manager` with a workspace name: a fresh Manager there each run.
      params.manager = d.workspace;
    } else {
      params.workspace = d.workspace;
      params.repo = d.repo;
      // Always present on a listed shared job (null = default), so this
      // restates the stored choice unless the Runtime select changed it. A
      // Manager job runs on its Manager's runtime, so it sends none.
      if ('agent_runtime' in d) params.agent_runtime = d.agent_runtime || 'default';
    }
    if (d.time_zone) params.time_zone = d.time_zone.trim();
    try {
      await rpc('job-edit', params);
      if (!!before.enabled !== !!d.enabled) await rpc(d.enabled ? 'job-enable' : 'job-disable', { job_id: d.id });
    } catch (e) {
      alertModal('Saving the shared job failed: ' + (e.message || e));
      return;
    }
    S.subForm = null;
    await loadShared();
    if (S.backdrop) S.render();
  }

  function jobScope(job) {
    if (job.target === 'manager') return 'Manager: ' + managerName(job.managerSessionId);
    if (job.target === 'newManager') return 'new Manager in ' + (job.workspace || '?');
    if ((job.repo || '').includes('/')) return job.repo;
    return job.workspace ? job.workspace + '/' + (job.repo || '') : (job.repo || '');
  }
  function scheduleSummary(s) {
    if (!s) return '';
    if (s.type === 'interval') {
      const sec = s.seconds || 0;
      if (sec % 86400 === 0) return 'every ' + (sec / 86400) + 'd';
      if (sec % 3600 === 0) return 'every ' + (sec / 3600) + 'h';
      return 'every ' + Math.max(1, Math.round(sec / 60)) + 'm';
    }
    const t = pad2(s.hour || 0) + ':' + pad2(s.minute || 0);
    const days = (s.weekdays || []).length
      ? s.weekdays.map((d) => (WEEKDAYS.find((w) => w[0] === d) || [0, '?'])[1]).join(',') + ' at ' + t
      : 'daily at ' + t;
    return days;
  }
  function pad2(n) { return String(n).padStart(2, '0'); }
  // One run record (CROW-1606) in a few words: "sent after 4m", "skipped".
  function runOutcome(run) {
    let text = run.outcome || '?';
    if (run.waitedSeconds) text += ' after ' + waitText(run.waitedSeconds);
    if (run.manual) text += ' (manual)';
    // An SDK run says when its last turn ends (crow#1980).
    if (run.running) text += ', still running';
    else if (run.finishedAt && run.outcome !== 'failed') text += ', finished';
    return text;
  }
  function waitText(sec) { return sec < 60 ? sec + 's' : Math.round(sec / 60) + 'm'; }
  // get-config encodes dates the Foundation default way: seconds since
  // 2001-01-01 UTC (978307200 s after the Unix epoch).
  function runTime(run) {
    const d = typeof run.at === 'number' ? new Date((run.at + 978307200) * 1000) : new Date(run.at);
    return isNaN(d.getTime()) ? String(run.at || '') : d.toLocaleString();
  }

  // ---- Job sub-form -------------------------------------------------------

  function renderJobForm(body) {
    const d = S.subForm.draft;
    S.cfg.workspaces = S.cfg.workspaces || [];
    body.appendChild(S.textField('Name', d, 'name', { placeholder: 'Nightly triage' }));
    const wsOptions = [['', '(choose workspace)']].concat(S.cfg.workspaces.map((w) => [w.name, w.name]));
    if (d.shared) {
      d.target = d.target === 'newManager' ? 'newManager' : 'repo';
      body.appendChild(targetField(d, SHARED_TARGETS, d.target === 'newManager'
        ? NEW_MANAGER_HELP + ' Each run gets $CROW_JOB_STATE_DIR: Crow restores it from the shared repo before the '
          + 'first prompt and saves it back when the run ends, so the next run, on any machine, starts from it.'
        : null));
      body.appendChild(S.selectField('Workspace', d, 'workspace', wsOptions));
      if (d.target === 'repo') {
        body.appendChild(S.textField('Repo', d, 'repo', { placeholder: 'owner/repo' }));
      }
      body.appendChild(S.readonlyNote('Shared job: Done saves it for every operator right away.'));
      body.appendChild(S.textField('Time zone', d, 'time_zone', { placeholder: 'America/New_York' }));
      if (d.target === 'repo' && sdkRuntimeOn()) body.appendChild(runtimeField(d, 'agent_runtime'));
    } else {
      d.target = d.target || 'repo';
      body.appendChild(targetField(d, TARGETS,
        d.target === 'manager'
          ? 'No repo or worktree. A scheduled run waits up to 30 minutes for a busy Manager (or one still taking another job\'s prompts, or with a draft in its prompt box), then skips; the run history says which. '
            + 'If the Manager no longer exists, the run opens another in its workspace and the job uses that one from then on.'
          : d.target === 'newManager' ? NEW_MANAGER_HELP : null));
      if (d.target === 'manager') {
        const managers = managerSessions();
        const opts = [['', '(choose Manager)']].concat(managers.map((m) => [m.id, m.name]));
        const match = managers.find((m) => String(m.id).toLowerCase() === String(d.managerSessionId || '').toLowerCase());
        if (match) d.managerSessionId = match.id;  // the select compares ids exactly
        else if (d.managerSessionId) opts.push([d.managerSessionId, managerName(d.managerSessionId)]);
        body.appendChild(S.selectField('Manager', d, 'managerSessionId', opts));
      } else if (d.target === 'newManager') {
        body.appendChild(S.selectField('Workspace', d, 'workspace', wsOptions));
      } else {
        body.appendChild(S.selectField('Workspace', d, 'workspace', wsOptions));
        body.appendChild(S.textField('Repo', d, 'repo', { placeholder: 'owner/repo' }));
        if (sdkRuntimeOn()) body.appendChild(runtimeField(d, 'agentRuntime'));
      }
    }

    body.appendChild(S.group('Prompts'));
    d.prompts = d.prompts && d.prompts.length ? d.prompts : [''];
    d.prompts.forEach((_, i) => {
      const row = el('div', 'st-field');
      const ta = el('textarea', 'st-textarea');
      ta.value = d.prompts[i];
      ta.oninput = () => { d.prompts[i] = ta.value; S.markDirty(); };
      row.appendChild(ta);
      if (d.prompts.length > 1) {
        const rm = el('button', 'action-btn action-danger', 'Remove prompt');
        rm.onclick = () => { d.prompts.splice(i, 1); S.markDirty(); S.render(); };
        row.appendChild(rm);
      }
      body.appendChild(row);
    });
    const addPrompt = el('button', 'st-add', '+ Add prompt');
    addPrompt.onclick = () => { d.prompts.push(''); S.markDirty(); S.render(); };
    body.appendChild(addPrompt);

    body.appendChild(S.group('Schedule'));
    d.schedule = d.schedule || { type: 'interval', seconds: 86400 };
    // Switching type replaces the schedule with a clean, fully-populated default
    // for that variant, so we never send Swift a half-filled shape (e.g. an
    // interval missing `seconds`, which fails to decode).
    const typeSel = el('select', 'st-select');
    for (const [val, lab] of [['interval', 'Every N …'], ['dailyAt', 'Daily at …']]) {
      const o = el('option', null, lab);
      o.value = val;
      if (d.schedule.type === val) o.selected = true;
      typeSel.appendChild(o);
    }
    typeSel.onchange = () => {
      d.schedule = typeSel.value === 'dailyAt'
        ? { type: 'dailyAt', hour: 9, minute: 0, weekdays: [] }
        : { type: 'interval', seconds: 86400 };
      S.markDirty();
      S.render();
    };
    body.appendChild(S.field('Type', typeSel));
    if (d.schedule.type === 'interval') renderIntervalEditor(body, d.schedule);
    else renderDailyEditor(body, d.schedule);

    body.appendChild(S.group('Status'));
    body.appendChild(S.toggleField('Enabled', d, 'enabled'));

    // Read-only run history (CROW-1606), newest first.
    const runs = d.runs || [];
    if (runs.length) {
      body.appendChild(S.group('Recent runs'));
      for (const run of runs.slice(0, 10)) {
        const line = el('div', 'st-help', runTime(run) + ' · ' + runOutcome(run) + (run.detail ? ' — ' + run.detail : ''));
        body.appendChild(line);
      }
    }
  }

  // The "Runs in" select over `targets`.
  function targetField(d, targets, help) {
    const targetSel = el('select', 'st-select');
    for (const [val, lab] of targets) {
      const o = el('option', null, lab);
      o.value = val;
      if (d.target === val) o.selected = true;
      targetSel.appendChild(o);
    }
    targetSel.onchange = () => {
      d.target = targetSel.value;
      S.markDirty();
      S.render();
    };
    return S.field('Runs in', targetSel, help);
  }

  function renderIntervalEditor(body, sched) {
    if (sched.seconds == null) sched.seconds = 86400;
    const sec = sched.seconds || 86400;
    let unit = 'minutes', value = Math.max(1, Math.round(sec / 60));
    if (sec % 86400 === 0) { unit = 'days'; value = sec / 86400; }
    else if (sec % 3600 === 0) { unit = 'hours'; value = sec / 3600; }
    const state = { value, unit };
    const recompute = () => {
      const mult = state.unit === 'days' ? 86400 : state.unit === 'hours' ? 3600 : 60;
      sched.seconds = Math.max(1, state.value) * mult;
      // interval schedules carry no hour/minute/weekdays.
      delete sched.hour; delete sched.minute; delete sched.weekdays;
      S.markDirty();
    };
    body.appendChild(S.textField('Every', state, 'value', { number: true, type: 'number' }));
    // rebind value onchange to recompute (textField mutates state.value already)
    body.lastChild.querySelector('input').oninput = function () {
      state.value = S.parseIntOr(this.value, state.value); recompute();
    };
    body.appendChild(S.selectField('Unit', state, 'unit',
      [['minutes', 'minutes'], ['hours', 'hours'], ['days', 'days']]));
    body.lastChild.querySelector('select').onchange = function () {
      state.unit = this.value; recompute();
    };
  }

  function renderDailyEditor(body, sched) {
    if (sched.hour == null) sched.hour = 9;
    if (sched.minute == null) sched.minute = 0;
    sched.weekdays = sched.weekdays || [];
    delete sched.seconds;
    body.appendChild(S.textField('Hour (0–23)', sched, 'hour', { number: true, type: 'number' }));
    body.appendChild(S.textField('Minute (0–59)', sched, 'minute', { number: true, type: 'number' }));
    const f = el('div', 'st-field');
    f.appendChild(el('label', 'st-label', 'Weekdays (none = every day)'));
    for (const [num, label] of WEEKDAYS) {
      const row = el('label', 'st-switch-row');
      const cb = el('input', 'st-switch');
      cb.type = 'checkbox';
      cb.checked = sched.weekdays.includes(num);
      cb.onchange = () => {
        if (cb.checked) { if (!sched.weekdays.includes(num)) sched.weekdays.push(num); }
        else sched.weekdays = sched.weekdays.filter((x) => x !== num);
        sched.weekdays.sort((a, b) => a - b);
        S.markDirty();
      };
      row.appendChild(cb);
      row.appendChild(el('span', 'st-switch-label', label));
      f.appendChild(row);
    }
    body.appendChild(f);
  }

  // Settings → Jobs with one job's form open: the Inbox's Open job
  // (crow#1980). A shared job isn't in config.json, so only the tab opens.
  window.openJobSettings = async (id) => {
    await window.openSettings('jobs');
    if (!S.backdrop) return;
    const job = ((S.cfg && S.cfg.jobs) || []).find((j) => String(j.id).toLowerCase() === String(id).toLowerCase());
    if (!job) return;
    S.subForm = { kind: 'job', draft: S.deepCopy(job), isNew: false };
    S.render();
  };

  T.jobs = renderJobs;
  T.jobForm = renderJobForm;
  T.commitSharedJob = commitSharedJob;
})();
