'use strict';
// Crow web UI — Settings → Experimental (crow#1786).
//
// Every experimental flag in one place, each unchanged in behavior and config
// key from where it used to live: the Chat view toggle (was General → "Chat view
// (experimental)"), the Agent SDK runtime toggle with its per-kind selects and
// "Suggest your next message" (was General → Agent), and the Agent SDK host
// check (was About). Debug mode stays in About: it is a diagnostic switch, not
// an unfinished feature (operator decision on #1786). The CI queue controller's
// toggle and its per-repo queue view joined them in crow#1787.
(function () {
  const T = window.CrowSettingsTabs = window.CrowSettingsTabs || {};
  const S = new Proxy({}, {
    get(_, k) { return window.CrowSettings[k]; },
    set(_, k, v) { window.CrowSettings[k] = v; return true; },
  });

  function renderExperimental(body) {
    body.appendChild(el('div', 'st-help st-section-intro',
      'Unfinished features, all off by default. They may change or go away between '
      + 'releases. Each one can also be set from the CLI, named in its help. '
      + 'Two agents in General → Agent, Antigravity and Muse Code, are experimental too.'));

    body.appendChild(S.group('Chat view'));
    S.cfg.chatView = S.cfg.chatView || { enabled: false };
    const chat = S.toggleField('Show the Terminal | Chat toggle', S.cfg.chatView, 'enabled',
      'Adds a Chat view to session headers: the agent\'s transcript as messages, with a / menu and context meter. Agents still run in the terminal. CLI: crow ui set --chat-view true|false.');
    chat.querySelector('input').classList.add('st-chat-view-toggle');
    body.appendChild(chat);

    body.appendChild(S.group('Agent SDK runtime'));
    renderSdkRuntime(body);

    body.appendChild(S.group('Agent SDK host check'));
    renderHostCheck(body);

    body.appendChild(S.group('CI queue'));
    renderCIQueue(body);
  }

  // ---- SDK runtime flag (#1614) --------------------------------------------
  //
  // Two layers: the global opt-in (sdkRuntime.enabled), then the runtime new
  // coding sessions, new reviews, scheduled job runs and new Managers get while
  // it is on (sdkRuntime.byKind.work, .review (crow#1635), .job (crow#1633) and
  // .manager (crow#1634)). Separate from the Chat view, which only changes how a
  // terminal session's transcript is shown. Saved with the rest of the config
  // through set-config; `crow agents set --sdk-runtime / --work-runtime /
  // --review-runtime / --job-runtime / --manager-runtime` writes the same
  // fields. Below the selects, the suggested next message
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
    const toggle = S.toggleField('Run sessions on the Agent SDK', rt, 'enabled',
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

  // ---- Agent SDK host check (crow#1615) ------------------------------------
  //
  // The bundle crowd ships, and whether this host's Node and Claude Code can run
  // it. The same payload as `crow agents runtime-status`; Recheck is its
  // --refresh. Versions only — the RPC never returns a path. Lived in About
  // until #1786 put it beside the toggle it serves.
  function renderHostCheck(body) {
    const rt = el('div', 'st-runtime');
    const rtState = el('div', 'st-runtime-state', 'Checking…');
    const rtWarn = el('div', 'st-runtime-warn');
    rtWarn.hidden = true;
    const rtRows = el('dl', 'st-runtime-rows');
    rt.append(rtState, rtWarn, rtRows);
    body.appendChild(rt);

    function rtRow(label, value, ok) {
      rtRows.appendChild(el('dt', null, label));
      rtRows.appendChild(el('dd', ok === false ? 'st-runtime-bad' : null, value));
    }

    function renderRuntime(s) {
      const b = (s && s.bundle) || {};
      const n = (s && s.node) || {};
      const c = (s && s.claude) || {};
      const ready = !!(s && s.ready);
      const problems = [b.problem, n.problem, c.problem].filter(Boolean);
      rtState.textContent = ready ? 'Ready' : 'Not ready' + (problems.length ? ': ' + problems.join(' ') : '.');
      rtState.className = 'st-runtime-state ' + (ready ? 'st-runtime-ready' : 'st-runtime-notready');
      const warnings = [n.warning, c.warning].filter(Boolean);
      rtWarn.textContent = warnings.join(' ');
      rtWarn.hidden = warnings.length === 0;

      rtRows.textContent = '';
      rtRow('Bundle', b.present ? 'protocol ' + b.protocol : 'missing', !!b.present && !b.problem);
      if (b.present) {
        rtRow('Agent SDK', b.sdk_version || '?');
        rtRow('Built for', 'Claude Code ' + (b.claude_code_version || '?'));
      }
      rtRow('Node', (n.version || (n.found ? 'no version' : 'not found'))
        + (b.node_min ? ' (needs ' + b.node_min + ' or newer)' : ''), !!n.ok);
      rtRow('Claude Code', c.version || (c.found ? 'no version' : 'not found'), !!c.ok);
    }

    function loadRuntime(refresh) {
      return rpc('agent-runtime-status', refresh ? { refresh: true } : {})
        .then(renderRuntime)
        .catch((e) => {
          rtState.textContent = 'Runtime check unavailable: ' + ((e && e.message) || e);
          rtState.className = 'st-runtime-state st-runtime-unknown';
        });
    }
    loadRuntime(false);

    const recheckBtn = el('button', 'action-btn', 'Recheck');
    recheckBtn.type = 'button';
    recheckBtn.onclick = async () => {
      recheckBtn.disabled = true;
      rtState.textContent = 'Checking…';
      rtState.className = 'st-runtime-state';
      try { await loadRuntime(true); } finally { recheckBtn.disabled = false; }
    };
    body.appendChild(S.field(null, recheckBtn,
      'Whether this host can run the Agent SDK runtime, which "Run sessions on the Agent SDK" '
      + 'above turns on. It needs Node 18.14.0 or newer and Claude Code. '
      + 'Recheck runs node --version and claude --version again (up to 20 seconds). '
      + 'CLI: crow agents runtime-status.'));
  }

  // ---- CI queue controller (crow#1787) -------------------------------------
  //
  // The toggle (ciQueue.enabled, saved with the rest through set-config;
  // `crow ci-queue set --enabled` writes the same field), then each repo's
  // queue as `get-ci-queue` reports it: the holder, the order and why a PR
  // isn't ready, with Hold / Release / Move first / Let it run on each row and
  // Stop or Start per repo. Every button is a `ci-queue-control` call, the RPC
  // behind `crow ci-queue <action>`. Open decisions show with their buttons,
  // as their notifications do.
  function renderCIQueue(body) {
    S.cfg.ciQueue = (S.cfg.ciQueue && typeof S.cfg.ciQueue === 'object') ? S.cfg.ciQueue : { enabled: false };
    const toggle = S.toggleField('Serialize the ci:full suite across session PRs', S.cfg.ciQueue, 'enabled',
      'Off by default. In repos that follow the CI Gate convention, Crow keeps ci:full on one session PR '
      + 'with crow:merge at a time, strips it from the rest, and labels the next ready PR (updated from '
      + 'its base first) when the holder merges, with no agent in the loop. Decisions only you can make '
      + 'arrive as notifications with buttons. Turning it off stops every queue write and leaves each PR '
      + 'as it is. Needs the auto-merge watcher (Automation). /crow-ci-queue refuses to run while this is on. '
      + 'CLI: crow ci-queue set --enabled true|false; crow ci-queue status.');
    toggle.querySelector('input').classList.add('st-ci-queue-toggle');
    body.appendChild(toggle);

    const view = el('div', 'st-ciq');
    const state = el('div', 'st-help st-ciq-state', 'Loading the queue…');
    const list = el('div', 'st-ciq-repos');
    view.append(state, list);
    body.appendChild(view);

    const refresh = el('button', 'action-btn', 'Refresh');
    refresh.type = 'button';
    refresh.onclick = () => load();
    body.appendChild(S.field(null, refresh,
      'The queue as crowd last read it (every minute, sooner while a PR is being advanced). '
      + 'Your hold, order and stop choices live in .claude/ci-queues/{owner}-{name}.json.'));

    function control(repo, action, pr) {
      const params = { repo, action };
      if (pr != null) params.pr = pr;
      return rpc('ci-queue-control', params).then(load, (e) => {
        state.textContent = 'Failed: ' + ((e && e.message) || e);
      });
    }

    function btn(label, onclick, title) {
      const b = el('button', 'notif-action', label);
      b.type = 'button';
      if (title) b.title = title;
      b.onclick = (ev) => { ev.stopPropagation(); b.disabled = true; Promise.resolve(onclick()).finally(() => { b.disabled = false; }); };
      return b;
    }

    function runText(pr) {
      const r = pr.run;
      if (!r) return pr.full_label ? 'ci:full' : '';
      return { pending: 'labeled, suite not reported yet', running: 'suite running', success: 'suite passed',
        failure: 'suite failed' + (r.failed_checks && r.failed_checks.length ? ' (' + r.failed_checks.join(', ') + ')' : ''),
        skipped: "suite didn't run" }[r.state] || r.state;
    }

    function row(repo, pr, kind, isNext) {
      const r = el('div', 'st-ciq-row st-ciq-' + kind);
      const text = el('div', 'st-ciq-text');
      const link = el('a', 'st-ciq-pr', '#' + pr.number);
      link.href = pr.url; link.target = '_blank'; link.rel = 'noopener';
      text.appendChild(link);
      let status;
      if (kind === 'holder') status = runText(pr) + (pr.reason ? ' — ' + pr.reason : '');
      else if (kind === 'manual') status = 'no crow:merge: merged by hand' + (pr.full_label ? ' · ' + runText(pr) : '');
      else if (kind === 'letrun') status = 'let run outside the queue' + (pr.full_label ? ' · ' + runText(pr) : '');
      else status = pr.ready ? (isNext ? 'next' : 'ready') : 'not ready: ' + (pr.reasons || []).join(', ');
      text.appendChild(document.createTextNode(' ' + (pr.title || '') + ' · ' + status));
      r.appendChild(text);
      const acts = el('div', 'notif-actions');
      if (kind === 'queue') {
        if (pr.held) acts.appendChild(btn('Release', () => control(repo, 'release', pr.number)));
        else acts.appendChild(btn('Hold', () => control(repo, 'hold', pr.number)));
        if (pr.ready && !isNext) acts.appendChild(btn('Move first', () => control(repo, 'order', pr.number)));
        if (!pr.held) acts.appendChild(btn('Let it run', () => control(repo, 'let-run', pr.number),
          'Keep it outside the queue: never stripped, never labeled. For a PR you labeled by hand.'));
      } else if (kind === 'holder') {
        acts.appendChild(btn('Skip (hold it)', () => control(repo, 'hold', pr.number)));
      } else if (kind === 'letrun') {
        acts.appendChild(btn('Release', () => control(repo, 'release', pr.number)));
      } else if (kind === 'manual' && pr.session && pr.session.id) {
        acts.appendChild(btn('Queue it (add crow:merge)',
          () => rpc('add-merge-label', { session_id: pr.session.id }).then(load)));
        acts.appendChild(btn('Leave by hand', () => control(repo, 'leave', pr.number)));
      }
      if (acts.childNodes.length) r.appendChild(acts);
      return r;
    }

    function renderRepo(q) {
      const box = el('div', 'st-ciq-repo');
      const head = el('div', 'st-ciq-repo-head');
      head.appendChild(el('span', 'st-ciq-repo-name', q.repo + (q.stopped ? ' (stopped)' : '')));
      head.appendChild(q.stopped
        ? btn('Start', () => control(q.repo, 'start'))
        : btn('Stop for this repo', () => control(q.repo, 'stop')));
      box.appendChild(head);
      if (q.error) box.appendChild(el('div', 'st-runtime-warn', q.error));
      for (const d of q.decisions || []) {
        const card = el('div', 'st-ciq-decision');
        card.appendChild(el('div', 'st-ciq-decision-title', d.title));
        card.appendChild(el('div', 'st-help', d.body));
        const acts = el('div', 'notif-actions');
        for (const a of (typeof notifActions === 'function' ? notifActions(d.actions) : [])) {
          acts.appendChild(notifActionButton(a, () => load()));
        }
        card.appendChild(acts);
        box.appendChild(card);
      }
      if (q.holder) box.appendChild(row(q.repo, q.holder, 'holder'));
      else if (q.advancing) {
        box.appendChild(el('div', 'st-help', 'Advancing #' + q.advancing.pr + ': '
          + (q.advancing.phase === 'updating' ? 'updating it from its base' : "waiting for its head's own run to start")));
      } else box.appendChild(el('div', 'st-help', 'Nothing holds ci:full.'));
      for (const pr of q.queue || []) box.appendChild(row(q.repo, pr, 'queue', pr.number === q.next));
      for (const pr of q.let_run || []) box.appendChild(row(q.repo, pr, 'letrun'));
      for (const pr of q.manual_merge || []) box.appendChild(row(q.repo, pr, 'manual'));
      const foreign = (q.foreign_labeled || []).map((p) => '#' + p.number + (p.author ? ' (' + p.author + ')' : ''));
      if (foreign.length) box.appendChild(el('div', 'st-help', 'Also carry ci:full, outside the queue, not touched: ' + foreign.join(', ')));
      const ev = (q.events || [])[0];
      if (ev) box.appendChild(el('div', 'st-help', 'Last: ' + ev.text));
      return box;
    }

    function load() {
      return rpc('get-ci-queue', {}).then((s) => {
        list.textContent = '';
        const repos = (s && Array.isArray(s.repos)) ? s.repos : [];
        if (!s || !s.enabled) {
          state.textContent = 'The CI queue is off.';
        } else if (!repos.length) {
          state.textContent = 'On. No session PR with crow:merge is in a repo that follows the CI Gate convention.';
        } else {
          state.textContent = s.auto_merge_watcher_enabled ? ''
            : "The auto-merge watcher is off (Automation), so holders won't merge.";
        }
        for (const q of repos) list.appendChild(renderRepo(q));
      }, (e) => {
        state.textContent = 'Queue unavailable: ' + ((e && e.message) || e);
      });
    }
    load();
  }

  T.experimental = renderExperimental;
})();
