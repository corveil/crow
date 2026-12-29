'use strict';
// Crow web UI — Settings → Experimental (crow#1786).
//
// Every experimental flag in one place, each unchanged in behavior and config
// key from where it used to live: the Chat view toggle (was General → "Chat view
// (experimental)"), the Agent SDK runtime toggle with its per-kind selects and
// "Suggest your next message" (was General → Agent), and the Agent SDK host
// check (was About). Debug mode stays in About: it is a diagnostic switch, not
// an unfinished feature (operator decision on #1786). The CI queue controller's
// toggle joined them in crow#1787 (its queue is on the Merge train page), and
// the trial flags (one-week trials with a keep-or-kill verdict) in crow#1810.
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

    body.appendChild(S.group('Trials'));
    renderTrials(body);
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
  // unless it is false. Then the operator's own choice to let OpenCode's jobs
  // or its Managers run without asking (crow#2039;
  // sdkRuntime.openCodeJobsWithoutAsking / .openCodeManagersWithoutAsking,
  // `--opencode-jobs-without-asking` / `--opencode-managers-without-asking`),
  // off unless it is true.

  // The rendered controls, so syncSdkRuntime can update them in place.
  let sdkToggle = null;
  let sdkWorkSelect = null;
  let sdkReviewSelect = null;
  let sdkJobSelect = null;
  let sdkManagerSelect = null;
  let sdkSuggestionsToggle = null;
  // Each OpenCode choice's config key, class and input.
  const OPENCODE_UNASKED = [
    { key: 'openCodeJobsWithoutAsking', cls: 'st-opencode-jobs-unasked', input: null },
    { key: 'openCodeManagersWithoutAsking', cls: 'st-opencode-managers-unasked', input: null },
  ];

  // A config block as Swift might send it, or as a hand edit left it, reduced to
  // the two values the controls show. Anything unexpected reads as off/terminal.
  function normalizeSdkRuntime(block) {
    const src = (block && typeof block === 'object') ? block : {};
    const byKind = (src.byKind && typeof src.byKind === 'object' && !Array.isArray(src.byKind))
      ? src.byKind : {};
    const out = { enabled: src.enabled === true, byKind };
    for (const c of OPENCODE_UNASKED) out[c.key] = src[c.key] === true;
    return out;
  }

  function renderSdkRuntime(body) {
    const fresh = normalizeSdkRuntime(S.cfg.sdkRuntime);
    const rt = S.cfg.sdkRuntime = Object.assign(S.cfg.sdkRuntime || {}, fresh);
    const toggle = S.toggleField('Run sessions on the Agent SDK', rt, 'enabled',
      'Off by default. While off, every session runs its agent in a terminal. Turn it on to pick a runtime per session kind below. Separate from the Chat view. CLI: crow agents set --sdk-runtime true|false.');
    const select = S.selectField('New coding sessions run in', rt.byKind, 'work', [
      ['terminal', 'Terminal'], ['sdk', 'Agent SDK'],
    ], { help: 'Applies to new coding sessions by Claude Code, and by Codex, OpenCode, Grok Build or Antigravity where the host check says it starts, while the toggle above is on; another agent runs in a terminal. CLI: crow agents set --work-runtime terminal|sdk.' });
    const reviewSelect = S.selectField('New reviews run in', rt.byKind, 'review', [
      ['terminal', 'Terminal'], ['sdk', 'Agent SDK'],
    ], { help: 'Applies to new PR reviews by Claude Code, and by Codex or OpenCode where the host check says it starts, while the toggle above is on. On the Agent SDK, the review loads none of the pull request\'s own config: no .claude/ settings, CLAUDE.md or .mcp.json, no .codex/, hooks or AGENTS.md, and no opencode.json or .opencode/. An OpenCode review asks you before each command. A Codex review\'s project skills (.agents/) are stripped, since Codex lists them even untrusted: they can come back only between the review\'s gh pr checkout and its re-strip. CLI: crow agents set --review-runtime terminal|sdk.' });
    // Scheduled jobs (crow#1633): the default for jobs that don't pick their
    // own runtime in Settings → Jobs.
    const jobSelect = S.selectField('Scheduled jobs run in', rt.byKind, 'job', [
      ['terminal', 'Terminal'], ['sdk', 'Agent SDK'],
    ], { help: 'Applies to scheduled job runs while the toggle above is on, unless the job picks its own runtime in Jobs. On the Agent SDK each prompt is one turn. Claude Code, and Codex and OpenCode where the host check says they start: a job with another agent runs in a terminal, and a Manager job wherever its Manager does. CLI: crow agents set --job-runtime terminal|sdk.' });
    // Managers (crow#1634).
    const managerSelect = S.selectField('New Managers run in', rt.byKind, 'manager', [
      ['terminal', 'Terminal'], ['sdk', 'Agent SDK'],
    ], { help: 'Applies to new Managers (New, Scratch, crow:auto) while the toggle above is on, with Claude Code, or Codex or OpenCode where the host check says it starts. Move an existing Claude Code or Codex Manager with its header pill; an OpenCode one doesn\'t switch. CLI: crow agents set --manager-runtime terminal|sdk.' });
    // The suggested next message (crow#1734). On unless stored as false, so
    // toggleField's own `!!value` is corrected below.
    const suggestions = S.toggleField('Suggest your next message', rt, 'promptSuggestions',
      'After each reply in an SDK session, Claude suggests what you might send next, grayed out in the message box. Tab or Option+click uses it. Each suggestion is a small extra model call. CLI: crow agents set --sdk-prompt-suggestions true|false.');
    // OpenCode without asking (crow#2039). Its own choice, so the help says
    // what it takes away and that the auto permission settings don't make it.
    const unasked = (who, key, flag) => S.toggleField('Let OpenCode\'s ' + who + ' run without asking', rt, key,
      'Off by default. OpenCode has no sandbox: with this on, its ' + who + ' on the Agent SDK run every command and '
      + 'edit on this machine without asking you. Off, they wait for you in the Inbox when they need an approval, even '
      + 'with auto permission mode on. Off again, one in Auto asks from its next turn. Reviews always ask. '
      + 'CLI: crow agents set --' + flag + ' true|false.');
    const unaskedFields = [
      unasked('scheduled jobs', 'openCodeJobsWithoutAsking', 'opencode-jobs-without-asking'),
      unasked('Managers', 'openCodeManagersWithoutAsking', 'opencode-managers-without-asking'),
    ];
    OPENCODE_UNASKED.forEach((c, i) => {
      c.input = unaskedFields[i].querySelector('input');
      c.input.classList.add(c.cls);
    });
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
    const sels = [sdkWorkSelect, sdkReviewSelect, sdkJobSelect, sdkManagerSelect, sdkSuggestionsToggle]
      .concat(OPENCODE_UNASKED.map((c) => c.input));
    for (const sel of sels) sel.disabled = !rt.enabled;
    const onToggle = sdkToggle.onchange;
    sdkToggle.onchange = () => { onToggle(); for (const sel of sels) sel.disabled = !rt.enabled; };
    body.appendChild(toggle);
    body.appendChild(select);
    body.appendChild(reviewSelect);
    body.appendChild(jobSelect);
    body.appendChild(managerSelect);
    body.appendChild(suggestions);
    for (const field of unaskedFields) body.appendChild(field);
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
    for (const c of OPENCODE_UNASKED) {
      rt[c.key] = fresh[c.key];
      if (c.input && c.input.isConnected) {
        c.input.checked = fresh[c.key];
        c.input.disabled = !fresh.enabled;
      }
    }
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

    // "Anthropic, OpenAI from OPENAI_API_KEY": the providers Crow's OpenCode is
    // connected to. Never a key.
    function opencodeProviderNames(acct) {
      return (Array.isArray(acct.providers) ? acct.providers : [])
        .filter((p) => p && typeof p.name === 'string' && p.name)
        .map((p) => p.name + (p.source === 'environment' && p.variable ? ' from ' + p.variable : '')).join(', ');
    }

    function rtRow(label, value, ok) {
      rtRows.appendChild(el('dt', null, label));
      rtRows.appendChild(el('dd', ok === false ? 'st-runtime-bad' : null, value));
    }

    function renderRuntime(s) {
      const b = (s && s.bundle) || {};
      const n = (s && s.node) || {};
      const c = (s && s.claude) || {};
      // Codex (crow#1872), OpenCode (crow#2037), Grok Build (crow#2042) and
      // Antigravity (crow#2044): a host needs one agent, not all.
      const x = (s && s.codex) || {};
      const o = (s && s.opencode) || {};
      const g = (s && s.grok) || {};
      const a = (s && s.antigravity) || {};
      const ready = !!(s && s.ready);
      // What the bundle's runner starts (crow#1872 review): its list, or
      // Claude only for a bundle that names none. A harness runs here when
      // its binary passes and the runner starts it, as crowd judges it.
      const runs = Array.isArray(b.harnesses) ? b.harnesses : ['claude'];
      const harnesses = [[c, 'claude'], [x, 'codex'], [o, 'opencode'], [g, 'grok'], [a, 'antigravity']];
      const usable = (h, name) => !!h.ok && runs.indexOf(name) >= 0;
      const problemOf = (h, name) => h.problem || (b.present && runs.indexOf(name) < 0
        ? "This Crow's SDK runtime runner can't start " + name
          + ' (it runs ' + (runs.length ? runs.join(', ') : 'none') + ').'
        : null);
      const anyHarness = harnesses.some(([h, name]) => usable(h, name));
      // As crowd's own problems/warnings: a harness's problem blocks only
      // when none runs, and any but Claude Code's only once found.
      const harnessProblems = anyHarness ? [] : [problemOf(c, 'claude'), x.found ? problemOf(x, 'codex') : null,
        o.found ? problemOf(o, 'opencode') : null, g.found ? problemOf(g, 'grok') : null,
        a.found ? problemOf(a, 'antigravity') : null];
      const problems = [b.problem, n.problem].concat(harnessProblems).filter(Boolean);
      rtState.textContent = ready ? 'Ready' : 'Not ready' + (problems.length ? ': ' + problems.join(' ') : '.');
      rtState.className = 'st-runtime-state ' + (ready ? 'st-runtime-ready' : 'st-runtime-notready');
      const unusable = anyHarness
        ? harnesses.filter(([h, name]) => h.found && !usable(h, name)).map(([h, name]) => problemOf(h, name))
        : [];
      // Codex's sign-in (crow#1875), asked only of a Codex that runs here.
      // Signed out is a warning, not a problem: Codex still starts, and says
      // to sign in on its first turn.
      const acct = s && s.codex_account;
      let signIn = null;
      if (acct && acct.state === 'signed_out') {
        signIn = "Codex isn't signed in: run `codex login` in a terminal. Crow doesn't sign Codex in or read its credentials.";
      } else if (acct && !acct.state) {
        signIn = "Crow couldn't ask Codex whether it's signed in: " + (acct.problem || "it didn't answer.");
      }
      // Crow's own OpenCode's sign-in (crow#2037), likewise only a warning:
      // it keeps its sign-ins apart from yours, and Crow never copies those.
      const ocAcct = s && s.opencode_account;
      let ocSignIn = null;
      if (ocAcct && ocAcct.state === 'signed_out') {
        ocSignIn = "Crow's OpenCode isn't signed in. It keeps its own sign-ins, apart from yours: "
          + (ocAcct.sign_in_command ? 'run `' + ocAcct.sign_in_command + '` in a terminal.' : 'sign in from a terminal.')
          + ' A workspace with a gateway, or a provider whose key is in your OpenCode config, needs none.';
      } else if (ocAcct && !ocAcct.state) {
        ocSignIn = "Crow couldn't ask its OpenCode whether it's signed in: " + (ocAcct.problem || "it didn't answer.");
      }
      // Grok Build's sign-in (crow#2042), a warning too.
      const grokAcct = s && s.grok_account;
      let grokSignIn = null;
      if (grokAcct && grokAcct.state === 'signed_out') {
        grokSignIn = "Grok Build isn't signed in: run `" + (grokAcct.sign_in_command || 'grok login') + '` in a terminal.'
          + ' A workspace with a gateway, or a model in your Grok config with its own key, needs no sign-in.';
      } else if (grokAcct && !grokAcct.state) {
        grokSignIn = "Crow couldn't ask Grok Build whether it's signed in: " + (grokAcct.problem || "it didn't answer.");
      }
      // Antigravity's sign-in (crow#2044), a warning too.
      const agyAcct = s && s.antigravity_account;
      let agySignIn = null;
      if (agyAcct && agyAcct.state === 'signed_out') {
        agySignIn = "Antigravity isn't signed in: run `" + (agyAcct.sign_in_command || 'agy login') + '` in a terminal.'
          + ' An API key of your own needs no sign-in.';
      } else if (agyAcct && !agyAcct.state) {
        agySignIn = "Crow couldn't ask Antigravity whether it's signed in: " + (agyAcct.problem || "it didn't answer.");
      }
      const warnings = [n.warning, c.warning, x.warning, o.warning, g.warning, a.warning]
        .concat(unusable, [signIn, ocSignIn, grokSignIn, agySignIn]).filter(Boolean);
      rtWarn.textContent = warnings.join(' ');
      rtWarn.hidden = warnings.length === 0;
      // Red only when it is found but can't run, or when no harness runs.
      const harnessOk = (h, name) => (usable(h, name) ? true : (h.found || !anyHarness ? false : null));

      rtRows.textContent = '';
      rtRow('Bundle', b.present ? 'protocol ' + b.protocol : 'missing', !!b.present && !b.problem);
      if (b.present) {
        rtRow('Agent SDK', b.sdk_version || '?');
        rtRow('Built for', 'Claude Code ' + (b.claude_code_version || '?'));
      }
      rtRow('Node', (n.version || (n.found ? 'no version' : 'not found'))
        + (b.node_min ? ' (needs ' + b.node_min + ' or newer)' : ''), !!n.ok);
      rtRow('Claude Code', c.version || (c.found ? 'no version' : 'not found'), harnessOk(c, 'claude'));
      rtRow('Codex', x.version || (x.found ? 'no version' : 'not found'), harnessOk(x, 'codex'));
      if (acct) {
        const label = { signed_in: 'signed in', signed_out: 'not signed in', not_required: 'no sign-in needed' };
        const method = { chatgpt: 'ChatGPT', apiKey: 'API key' }[acct.method] || acct.method;
        const detail = [method, acct.plan_type].filter((v) => typeof v === 'string' && v).join(', ');
        rtRow('Codex sign-in', (label[acct.state] || 'unknown') + (detail ? ' (' + detail + ')' : ''),
          acct.state === 'signed_in' || acct.state === 'not_required' ? null : false);
      }
      rtRow('OpenCode', o.version || (o.found ? 'no version' : 'not found'), harnessOk(o, 'opencode'));
      if (ocAcct) {
        const label = { signed_in: 'signed in', environment: 'a key from the environment', signed_out: 'not signed in' };
        const names = opencodeProviderNames(ocAcct);
        rtRow('OpenCode sign-in', (label[ocAcct.state] || 'unknown') + (names ? ' (' + names + ')' : ''),
          ocAcct.state === 'signed_in' || ocAcct.state === 'environment' ? null : false);
      }
      rtRow('Grok Build', g.version || (g.found ? 'no version' : 'not found'), harnessOk(g, 'grok'));
      if (grokAcct) {
        const label = { signed_in: 'signed in', environment: 'an API key', signed_out: 'not signed in' };
        rtRow('Grok Build sign-in', label[grokAcct.state] || 'unknown',
          grokAcct.state === 'signed_in' || grokAcct.state === 'environment' ? null : false);
      }
      rtRow('Antigravity', a.version || (a.found ? 'no version' : 'not found'), harnessOk(a, 'antigravity'));
      if (agyAcct) {
        const label = { signed_in: 'signed in', signed_out: 'not signed in' };
        rtRow('Antigravity sign-in', label[agyAcct.state] || 'unknown', agyAcct.state === 'signed_in' ? null : false);
      }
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
      + 'above turns on. It needs Node 18.14.0 or newer and Claude Code, Codex, OpenCode, Grok Build or Antigravity. '
      + 'Recheck runs node --version, claude --version, codex --version, opencode --version, grok --version and agy --version again (up to 20 seconds), '
      + "and asks a Codex, an OpenCode, a Grok Build and an Antigravity it can run whether they're signed in (up to 35 more). "
      + 'CLI: crow agents runtime-status.'));
  }

  // ---- CI queue controller (crow#1787) -------------------------------------
  //
  // The toggle (ciQueue.enabled, saved with the rest through set-config;
  // `crow ci-queue set --enabled` writes the same field). The queue itself is
  // on the Merge train page (merge-train.js, crow#1978).
  function renderCIQueue(body) {
    S.cfg.ciQueue = (S.cfg.ciQueue && typeof S.cfg.ciQueue === 'object') ? S.cfg.ciQueue : { enabled: false };
    const toggle = S.toggleField('Serialize the ci:full suite across session PRs', S.cfg.ciQueue, 'enabled',
      'Off by default. In repos that follow the CI Gate convention, Crow keeps ci:full on one session PR '
      + 'set to Ship at a time, strips it from the rest, and labels the next ready PR (updated from '
      + 'its base first) when the holder merges, with no agent in the loop. Decisions only you can make '
      + 'arrive as notifications, with their buttons on the Merge train page. Turning it off stops every queue write and leaves each PR '
      + 'as it is. Needs the auto-merge watcher (Automation). It leaves the repos where the merge train acts alone. '
      + 'CLI: crow ci-queue set --enabled true|false; crow ci-queue status.');
    toggle.querySelector('input').classList.add('st-ci-queue-toggle');
    body.appendChild(toggle);
    const open = el('a', 'st-ci-queue-open', 'Open the queue');
    open.href = '#/merge-train';
    body.appendChild(S.field(null, open,
      'The order, why each PR waits, and Hold, Move first and Stop are on the Merge train page.'));
  }

  // ---- Trial flags (crow#1810) ----------------------------------------------
  //
  // Every registered trial flag as `flag-list` reports it: its toggle, owner,
  // metric, start, days left and verdict, and a "Needs a verdict" badge once a
  // trial passes its expiry with no verdict (the flag stays on until someone
  // decides). The toggle and the Keep / Kill buttons call `flag-set` and
  // `flag-verdict` at once, the RPCs behind `crow flag on|off|verdict`: the
  // server stamps the dates, and a Settings save never writes `experiments`.
  const TRIAL_STATE = {
    off: 'Off', on: 'On', needs_verdict: 'Needs a verdict', kept: 'Kept', killed: 'Killed',
  };

  function trialDate(iso) {
    return typeof iso === 'string' && iso.length >= 10 ? iso.slice(0, 10) : '';
  }

  function renderTrials(body) {
    body.appendChild(el('div', 'st-help st-section-intro',
      'Each trial flag runs for a week (or the days given), then its owner records keep or kill. '
      + 'Past its expiry with no verdict a flag stays on and shows "Needs a verdict" here and on the control room. '
      + 'Turning one on starts a new trial; turning it off ends the trial. A verdict already given stays on record '
      + '(under Earlier verdicts) and is still recorded in Corveil. Either verdict means a follow-up that deletes the flag. '
      + 'CLI: crow flag list; crow flag on|off <key> [--days N] [--session <uuid>]; crow flag verdict <key> keep|kill --note "…".'));
    const state = el('div', 'st-help st-trials-state', 'Loading the trial flags…');
    const list = el('div', 'st-trials');
    body.append(state, list);

    // On a failure, `revert` puts the control back the way the server still
    // has it (a toggle the server didn't flip shows its old state again).
    function act(method, params, control, revert) {
      if (control) control.disabled = true;
      return rpc(method, params).then(load, (e) => {
        state.textContent = 'Failed: ' + ((e && e.message) || e);
        if (revert) revert();
        if (control) control.disabled = false;
      });
    }

    function renderFlag(f) {
      const box = el('div', 'st-trial st-trial-' + f.state);
      box.dataset.key = f.key;
      const head = el('label', 'st-switch-row st-trial-head');
      const input = el('input', 'st-switch st-trial-toggle');
      input.type = 'checkbox';
      input.checked = !!f.enabled;
      input.title = 'On starts a new trial, off ends it. A verdict already given stays on record.';
      input.onchange = () => act('flag-set', { key: f.key, enabled: input.checked }, input,
        () => { input.checked = !!f.enabled; });
      head.appendChild(input);
      head.appendChild(el('span', 'st-switch-label st-trial-key', f.key));
      if (f.state === 'needs_verdict') head.appendChild(el('span', 'st-trial-badge', 'Needs a verdict'));
      else if (f.expiring_soon) head.appendChild(el('span', 'st-trial-badge st-trial-badge-soon', 'Expires soon'));
      box.appendChild(head);
      box.appendChild(el('div', 'st-help st-trial-summary', f.summary || ''));

      const facts = [
        ['Owner', f.owner ? '@' + f.owner : ''],
        ['Metric', f.metric || ''],
        ['Scope', f.scope === 'perSession' ? 'per session' : 'global'],
        ['State', TRIAL_STATE[f.state] || f.state],
      ];
      if (f.started_at) facts.push(['Started', trialDate(f.started_at)]);
      if (f.state === 'on' || f.state === 'needs_verdict') {
        facts.push(['Days left', f.days_left == null ? '—' : String(f.days_left)
          + (f.expires_at ? ' (expires ' + trialDate(f.expires_at) + ')' : '')]);
      }
      if (f.verdict) {
        facts.push(['Verdict', (f.verdict === 'keep' ? 'Keep' : 'Kill')
          + (f.verdict_by ? ' by ' + f.verdict_by : '') + (f.verdict_at ? ' on ' + trialDate(f.verdict_at) : '')
          + (f.note ? ': ' + f.note : '')]);
      } else {
        facts.push(['Verdict', 'none yet']);
      }
      // Verdicts on trials a restart or `off` replaced, newest first. They
      // stay on record until the control room copies them into Corveil.
      const earlier = Array.isArray(f.earlier_verdicts) ? f.earlier_verdicts : [];
      if (earlier.length) {
        facts.push(['Earlier verdicts', earlier.slice().reverse().map((v) => (v.verdict === 'keep' ? 'Keep' : 'Kill')
          + ' (trial from ' + trialDate(v.started_at) + ')' + (v.verdict_by ? ' by ' + v.verdict_by : '')
          + (v.verdict_at ? ' on ' + trialDate(v.verdict_at) : '')).join('; ')]);
      }
      const overrides = Array.isArray(f.overrides) ? f.overrides : [];
      if (overrides.length) {
        facts.push(['Sessions', overrides.map((o) => (o.session_name || o.session_id) + ': ' + (o.on ? 'on' : 'off')).join(', ')]);
      }
      const dl = el('dl', 'st-trial-facts');
      for (const [k, v] of facts) { dl.appendChild(el('dt', null, k)); dl.appendChild(el('dd', null, v)); }
      box.appendChild(dl);

      // Keep / Kill on a running trial (and to change a verdict already given).
      if (f.state !== 'off') {
        const acts = el('div', 'notif-actions st-trial-actions');
        const note = el('input', 'st-input st-trial-note');
        note.type = 'text';
        note.placeholder = 'Why (optional note)';
        note.maxLength = 2000;
        acts.appendChild(note);
        for (const [label, verdict] of [['Keep', 'keep'], ['Kill', 'kill']]) {
          const b = el('button', 'notif-action st-trial-' + verdict, label);
          b.type = 'button';
          b.title = verdict === 'keep' ? 'Leave it on, and make it the default in a follow-up'
            : 'Turn it off, and remove its code in a follow-up';
          b.onclick = (ev) => {
            ev.stopPropagation();
            const params = { key: f.key, verdict };
            if (note.value.trim()) params.note = note.value.trim();
            act('flag-verdict', params, b);
          };
          acts.appendChild(b);
        }
        box.appendChild(acts);
      }
      return box;
    }

    function load() {
      return rpc('flag-list', {}).then((r) => {
        list.textContent = '';
        const flags = (r && Array.isArray(r.flags)) ? r.flags : [];
        if (!flags.length) {
          state.textContent = 'No trial flags are registered in this build. Each one arrives with its own ticket.';
          return;
        }
        const waiting = flags.filter((f) => f.state === 'needs_verdict').length;
        state.textContent = waiting ? waiting + (waiting === 1 ? ' trial needs' : ' trials need') + ' a verdict.' : '';
        for (const f of flags) list.appendChild(renderFlag(f));
      }, (e) => {
        state.textContent = 'Trial flags unavailable: ' + ((e && e.message) || e);
      });
    }
    load();
  }

  T.experimental = renderExperimental;
})();
