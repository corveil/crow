'use strict';
// Crow web UI — Settings → About (CROW-1160).
(function () {
  const T = window.CrowSettingsTabs = window.CrowSettingsTabs || {};
  const S = new Proxy({}, {
    get(_, k) { return window.CrowSettings[k]; },
    set(_, k, v) { window.CrowSettings[k] = v; return true; },
  });

  // What the last update or rollback came to, in one line (ADR 0058).
  function updateLine(last) {
    if (!last) return '';
    const back = last.kind === 'rollback';
    const to = last.to ? last.to.sha : 'the newest version';
    const from = last.from ? last.from.sha : '?';
    const why = last.reason ? ' ' + last.reason : '';
    switch (last.phase) {
      case 'building': return 'Building the newest version. Crow keeps working meanwhile.';
      case 'stopping': case 'snapshotting': case 'preparing': case 'trial': case 'restoring':
        return (back ? 'Going back to ' : 'Trying ') + to + '. Crow is away for a moment; sessions keep running.';
      case 'watching': return 'Updated to ' + to + '. If it crashes or hangs in the next minutes, Crow goes back by itself.';
      case 'done':
        if (!back) return 'Updated from ' + from + ' to ' + to + '.';
        return (last.automatic ? 'Crow went back from ' + from + ' to ' + to + ' by itself.' + why
          : 'Went back from ' + from + ' to ' + to + '.')
          + (last.notes && last.notes.length ? ' ' + last.notes.join(' ') : '');
      case 'rolled_back': return to + " didn't pass its trial, so Crow is back on " + from + '.' + why;
      case 'failed': return (back ? "Didn't go back." : 'Not updated.') + why;
      default: return '';
    }
  }

  const UPDATE_ENDED = ['watching', 'done', 'failed', 'rolled_back'];

  // Update and Roll back, for this machine and from it only.
  function updateSection() {
    const box = el('div', 'st-update-box');
    const line = el('div', 'st-help st-update-line');
    line.setAttribute('role', 'status');
    const log = el('div', 'st-help st-update-log');
    const buttons = el('div', 'st-update-buttons');
    const update = el('button', 'action-btn', 'Update Crow');
    const back = el('button', 'action-btn', 'Roll back');
    update.type = back.type = 'button';
    update.disabled = back.disabled = true;
    buttons.append(update, back);
    const why = el('div', 'st-help');
    box.append(buttons, line, log, why);
    let timer = null;

    function show(s) {
      const last = s && s.last;
      const going = !!last && !UPDATE_ENDED.includes(last.phase);
      line.textContent = updateLine(last);
      log.textContent = going && s.log_line ? s.log_line : '';
      update.disabled = !S.isLocal || !s || !s.can_update;
      back.disabled = !S.isLocal || !s || !s.can_roll_back;
      back.textContent = s && s.previous ? 'Roll back to ' + s.previous.sha : 'Roll back';
      back.title = (s && !s.can_roll_back && s.cannot_roll_back_reason) || '';
      why.textContent = !S.isLocal ? 'Crow can only be updated from the machine it runs on.'
        : (s && !going && !s.can_update && s.cannot_update_reason) || '';
      clearTimeout(timer);
      if (going) timer = setTimeout(load, 3000);
    }
    async function load() {
      if (!box.isConnected) return;
      try { show(await rpc('update-get')); } catch (_) {
        // crowd is away while the new build is tried.
        clearTimeout(timer);
        timer = setTimeout(load, 3000);
      }
    }
    async function run(method) {
      update.disabled = back.disabled = true;
      try { show(await rpc(method, {})); } catch (e) {
        alertModal((method === 'update-start' ? 'Not updated: ' : "Didn't go back: ") + (e.message || e));
        load();
      }
    }
    update.onclick = async () => {
      if (await confirmModal('Build the newest Crow and try it? Building takes minutes, and Crow keeps working. '
        + 'Then it is away for about a minute. Sessions keep running. If the new build fails, Crow goes back by itself.',
        { title: 'Update Crow', okLabel: 'Update' })) run('update-start');
    };
    back.onclick = async () => {
      if (await confirmModal(back.textContent + '? Crow is away for about a minute. Sessions keep running, and what '
        + 'happened since the update is kept.', { title: 'Roll back', okLabel: 'Roll back' })) run('update-rollback');
    };
    rpc('update-get').then(show).catch(() => { why.textContent = 'This Crow can\u2019t update itself.'; });
    return box;
  }

  function machineBuildText(m) {
    if (!m.sha) return m.reason || 'Unknown build';
    const parts = [(m.version || '?') + ' \u00b7 ' + m.sha];
    if (m.commit_date) parts.push('from ' + m.commit_date);
    if (m.state === 'up_to_date') parts.push('up to date');
    else if (m.state === 'behind') {
      const n = m.behind_by || 0;
      parts.push(n + ' commit' + (n === 1 ? '' : 's') + ' behind');
    } else if (m.reason) parts.push(m.reason);
    return parts.join(' \u00b7 ');
  }

  // Every machine's build, and how far behind it is.
  function machinesSection() {
    const box = el('div', 'st-machine-builds');
    const head = el('div', 'st-field');
    const again = el('button', 'action-btn', 'Ask again');
    again.type = 'button';
    head.append(el('div', 'st-label', 'Your machines'), again);
    const list = el('ul', 'st-machine-list');
    const more = el('div', 'st-help');
    box.append(head, list, more);

    function show(res) {
      list.textContent = '';
      (res.machines || []).forEach((m) => {
        const li = el('li', 'st-machine-build' + (m.stale ? ' st-machine-stale' : ''));
        li.appendChild(el('span', 'st-machine-name',
          m.label + (m.this_machine ? ' (this machine)' : m.online ? '' : ' (offline)')));
        li.appendChild(el('span', 'st-machine-state', machineBuildText(m)));
        list.appendChild(li);
      });
      const notes = [];
      const quiet = (res.unknown || []).filter((u) => u.reason === 'not_crow' || u.reason === 'no_answer');
      if (quiet.length) {
        notes.push('No build from ' + quiet.map((u) => u.node).join(', ')
          + ': no Crow there, or one too old or not set up to say. Look on the machine itself.');
      }
      (res.errors || []).forEach((e) => notes.push(e));
      if ((res.machines || []).length < 2) {
        notes.push('Other machines show here once they are on your tailnet or registered in Corveil '
          + '(crow machines peers, crow machines list).');
      }
      more.textContent = notes.join(' ');
    }
    async function load(refresh) {
      again.disabled = true;
      try { show(await rpc('machines-builds-get', refresh ? { refresh: true } : {})); } catch (e) {
        more.textContent = 'Your machines couldn\u2019t be listed: ' + (e.message || e);
      } finally { again.disabled = false; }
    }
    again.onclick = () => load(true);
    load(false);
    return box;
  }

  function renderAbout(body) {
    const head = el('div', 'st-about-head');
    const logo = el('img', 'st-about-logo');
    logo.src = window.crowBrand ? window.crowBrand.src() : '/brand.svg';
    logo.setAttribute('data-brand-static', '');
    logo.alt = 'Crow';
    const htext = el('div');
    htext.appendChild(el('div', 'st-about-name', 'Crow'));
    const ver = el('div', 'st-about-ver', 'Loading version…');
    const updateStatus = el('div', 'st-about-update', '');
    htext.appendChild(ver);
    htext.appendChild(updateStatus);
    head.append(logo, htext);
    body.appendChild(head);
    body.appendChild(el('div', 'st-help',
      'AI-powered development session manager. crowd is the sole authority; every UI is a client.'));

    S.cfg.versionUpdate = S.cfg.versionUpdate || { enabled: true, intervalHours: 1 };

    function renderUpdateStatus(status) {
      updateStatus.textContent = '';
      updateStatus.className = 'st-about-update';
      updateStatus.title = '';
      if (!status || !status.state) return;
      if (status.state === 'up_to_date') {
        updateStatus.textContent = 'Up to date with origin/main.';
        updateStatus.classList.add('st-update-ok');
      } else if (status.state === 'behind') {
        const n = status.behind_by || 0;
        updateStatus.textContent = n + ' commit' + (n === 1 ? '' : 's') + ' behind origin/main.';
        updateStatus.classList.add('st-update-behind');
        if (status.update_command) {
          updateStatus.title = 'Update: ' + status.update_command;
        }
      } else {
        updateStatus.textContent = status.reason || 'Could not check for updates.';
        updateStatus.classList.add('st-update-unknown');
      }
    }

    function loadUpdateStatus() {
      rpc('version-update-get').then((res) => {
        if (res && res.status) renderUpdateStatus(res.status);
      }).catch(() => {
        updateStatus.textContent = 'Update check unavailable.';
        updateStatus.classList.add('st-update-unknown');
      });
    }

    // CROW-1030: the SHA is a link to that commit on corveil/crow. Built as
    // nodes rather than one textContent so the SHA can carry an <a>; the link
    // href uses `gitShaFull` when stamped (the display stays short), and an
    // unlinkable stamp (`dev`, missing, non-hex) renders as plain text.
    function renderVersionLine(v) {
      ver.textContent = '';
      const parts = [];
      parts.push(document.createTextNode('Version ' + (v.version || '?')));
      if (v.gitSha) {
        const url = crowCommitURL(v.gitShaFull || v.gitSha);
        if (url) {
          const a = el('a', 'st-about-sha', v.gitSha);
          a.href = url;
          a.target = '_blank';
          a.rel = 'noopener';
          a.title = 'View this commit on GitHub';
          parts.push(a);
        } else {
          parts.push(document.createTextNode(v.gitSha));
        }
      }
      if (v.buildDate) parts.push(document.createTextNode(v.buildDate));
      parts.forEach((node, i) => {
        if (i > 0) ver.appendChild(document.createTextNode(' · '));
        ver.appendChild(node);
      });
    }

    fetch('/version.json').then((r) => (r.ok ? r.json() : null)).then((v) => {
      if (!v) { ver.textContent = 'Version unavailable'; return; }
      renderVersionLine(v);
    }).catch(() => { ver.textContent = 'Version unavailable'; });

    loadUpdateStatus();

    // The Agent SDK host check moved to Settings → Experimental, beside the
    // toggle it serves (crow#1786).

    body.appendChild(S.group('Updates'));
    body.appendChild(S.toggleField('Check for upstream updates', S.cfg.versionUpdate, 'enabled',
      'Compare this build against corveil/crow main on a schedule (at least every hour).'));
    body.appendChild(S.selectField('Check interval', S.cfg.versionUpdate, 'intervalHours', [
      [1, '1 hour'], [6, '6 hours'], [12, '12 hours'], [24, '1 day'], [168, '1 week'],
    ], { number: true, help: 'Minimum 1 hour; hourly checks stay within GitHub unauthenticated rate limits.' }));

    const checkRow = el('div', 'st-field');
    const checkBtn = el('button', 'action-btn', 'Check now');
    checkBtn.type = 'button';
    checkBtn.onclick = async () => {
      checkBtn.disabled = true;
      updateStatus.textContent = 'Checking…';
      try {
        const res = await rpc('version-update-check', { force: true });
        renderUpdateStatus(res && res.status);
        if (window.refreshVersionUpdateBanner) window.refreshVersionUpdateBanner(res && res.status);
      } catch (e) {
        updateStatus.textContent = 'Check failed: ' + (e.message || e);
        updateStatus.className = 'st-about-update st-update-unknown';
      } finally {
        checkBtn.disabled = false;
      }
    };
    checkRow.appendChild(el('div', 'st-label', 'Upstream status'));
    checkRow.appendChild(checkBtn);
    body.appendChild(checkRow);
    body.appendChild(updateSection());
    body.appendChild(machinesSection());

    // Debug mode: one switch for diagnostic features (DebugModeSettings). Each
    // feature it turns on is listed in the help so the toggle says what it does.
    body.appendChild(S.group('Debug mode'));
    S.cfg.debugMode = S.cfg.debugMode || { enabled: false };
    body.appendChild(S.toggleField('Enable debug mode', S.cfg.debugMode, 'enabled',
      'Turns on diagnostic features. Today: the sidebar recording indicator — a gateway '
      + 'glyph (did this session\u2019s traffic reach the Corveil gateway, under the right org?) '
      + 'and a transcript glyph (has log sync uploaded it?) on every session row; the sidebar '
      + 'context badge (e.g. \u201c704k \u00b7 cold\u201d: the session\u2019s context size, and whether its '
      + 'prompt cache has likely expired); and the PR rounds badge (e.g. \u201cR3 \u00b7 F2\u201d: '
      + 'three review rounds, two fix rounds). While on, crowd also reads the Corveil request log (within 30 seconds, then every 5 minutes) to verify gateway traffic. '
      + 'CLI: crow ui set --debug-mode true|false.'));

    // Maintenance actions — the desktop app's old Restart/Reload menu items,
    // now reachable from any browser (CROW-593).
    function actBtn(label, labelText, help, run) {
      const b = el('button', 'action-btn', label);
      b.type = 'button';
      b.onclick = run;
      body.appendChild(S.field(labelText, b, help));
    }

    body.appendChild(S.group('Maintenance'));
    actBtn('Restart Manager', 'Manager',
      'Relaunches the Manager’s Claude Code session.', async () => {
        if (await confirmModal('Restart the Manager? Its Claude Code session will relaunch.',
          { title: 'Restart Manager', okLabel: 'Restart' })) {
          try { await rpc('restart-manager', {}); }
          catch (e) { alertModal('Restart failed: ' + (e.message || e)); }
        }
      });
    actBtn('Reload tmux config', 'tmux config',
      'Re-applies the bundled tmux config without restarting the server.', async () => {
        try { await rpc('reload-tmux-config', {}); alertModal('tmux config reloaded.'); }
        catch (e) { alertModal('Reload failed: ' + (e.message || e)); }
      });
    actBtn('Reload tmux (restart server)', 'tmux server',
      'Kills and restarts the tmux server — terminals across every session are recreated.', async () => {
        if (await confirmModal('Restart the tmux server? Terminals across every session are recreated.',
          { title: 'Reload tmux', okLabel: 'Restart tmux', danger: true })) {
          try { await rpc('restart-tmux-server', {}); }
          catch (e) { alertModal('Restart failed: ' + (e.message || e)); }
        }
      });
  }

  T.about = renderAbout;
})();
