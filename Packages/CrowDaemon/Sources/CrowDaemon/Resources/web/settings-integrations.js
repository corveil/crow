'use strict';
// Crow web UI — Settings → Integrations (CROW-1160).
// Corveil Connect / org provisioning / org-picker gateway control.
(function () {
  const T = window.CrowSettingsTabs = window.CrowSettingsTabs || {};
  const S = new Proxy({}, {
    get(_, k) { return window.CrowSettings[k]; },
    set(_, k, v) { window.CrowSettings[k] = v; return true; },
  });

  // ---- Integrations (CROW-1122) ------------------------------------------
  //
  // The Corveil integration card. The connection is authored ONLY through the
  // local-only OAuth Connect flow (POST /integrations/corveil/connect) and cleared
  // through the local-only POST /config/corveil-connection {clear:true} — never
  // set-config, because the block holds OAuth tokens (SettingsSecrets). So the
  // browser reads connection state from the stripped get-config (cfg.corveilConnection:
  // OAuth token strings blanked, identity / base URL / org metadata kept) and mutates
  // it through those two dedicated endpoints, exactly like the AI gateways and the
  // web password. A proxied/remote session sees it read-only.

  // Connect-flow UI state, module-level so a re-render (Refresh, tab switch,
  // close/reopen) reconstructs the SAME disconnected card instead of dropping a
  // fresh, enabled Connect over a poll that is still in flight (round-2 review).
  // renderCorveilDisconnected derives the button's disabled state and the status
  // copy from these, and the poller drives every change through render() — the
  // card is a pure function of state, so nothing can desync from a stale closure.
  let corveilPolling = false;      // a connect poll is in flight
  let corveilConnectNote = '';     // status line under Connect (opened / timed-out / error)
  let corveilAuthorizeURL = '';    // fallback sign-in link, when Connect returned one
  let corveilSignupURL = '';       // fallback free-trial sign-up link (CROW-1783)
  let corveilTrialBaseURL = '';    // base URL the trial signed up at, prefilled for Connect
  // Reset the connect-flow state — called when Settings (re)opens so a new modal
  // never inherits a prior attempt's polling flag or copy. `gatewayOrgs` is
  // get-config's `gateway_orgs` (CROW-1478): which org each stored gateway came
  // from, so the pickers open on it instead of a blank placeholder.
  function resetCorveilConnectState(gatewayOrgs) {
    corveilPolling = false;
    corveilConnectNote = '';
    corveilAuthorizeURL = '';
    corveilSignupURL = '';
    corveilTrialBaseURL = '';
    resetCorveilOrgState();
    seedGatewayOrgs(gatewayOrgs);
  }

  // Org-dropdown state for the gateway editors (corveil/crow#1123), shared by the
  // Manager (Automation tab) and per-workspace (Workspaces tab) pickers — both bind
  // the same connection's memberships. Lazily loaded once through the local-only
  // `corveil-list-orgs` RPC (which caches server-side), then reused across paints.
  // `corveilOrgs === null` means "not fetched yet"; an array (possibly empty) means
  // "fetched". Reset when Settings (re)opens, exactly like the connect-flow state.
  let corveilOrgs = null;          // [{org_id, org_name, provisioned, is_active, role}] | null
  let corveilOrgsLoading = false;  // a list fetch is in flight
  let corveilOrgsError = '';       // last fetch error, shown inline
  // The org each gateway was derived from, keyed by targetKey(picker target)
  // ('manager' | workspace id) → {org_id, org_name}. The browser can't work this
  // out (the key is stripped in transport and every org shares the base URL), so
  // it is seeded on every Settings open from get-config's `gateway_orgs`, which
  // the daemon matches against the connection's org keys (CROW-1478), and then
  // updated by a pick in this modal (corveil/crow#1212). Dropped when the
  // gateway is turned off or written by hand.
  let gatewayOrgByTarget = Object.create(null);
  // The <select> value for "no gateway": a sentinel, never sent as an org id.
  const GATEWAY_OFF = '__off__';
  // Workspace ids arrive uppercase from Swift and lowercase from a browser-made
  // workspace, so keys are case-folded.
  function targetKey(target) { return String(target || '').toUpperCase(); }
  function resetCorveilOrgState() {
    corveilOrgs = null;
    corveilOrgsLoading = false;
    corveilOrgsError = '';
    gatewayOrgByTarget = Object.create(null);
  }
  function seedGatewayOrgs(gatewayOrgs) {
    if (!gatewayOrgs) return;
    const put = (target, org) => {
      if (org && org.org_id) {
        gatewayOrgByTarget[targetKey(target)] = { org_id: org.org_id, org_name: org.org_name || '' };
      }
    };
    put('manager', gatewayOrgs.manager);
    const ws = gatewayOrgs.workspaces || {};
    for (const id of Object.keys(ws)) put(id, ws[id]);
  }

  // Fetch the user's Corveil orgs through the local-only provisioning RPC and
  // repaint live pickers when done. Guarded so overlapping paints can't stack
  // fetches. Must NOT call S.render() — that tears down both Settings layers
  // via innerHTML and is the flicker in corveil/crow#1212 (lazy load after
  // Connect, and every subsequent pick). `force` re-fetches past the server-side
  // cache (the explicit Refresh) and shows the loading state in place.
  async function loadCorveilOrgs(force) {
    if (corveilOrgsLoading) return;
    corveilOrgsLoading = true;
    corveilOrgsError = '';
    if (force) refreshOrgGatewayPickers();
    try {
      const res = await rpc('corveil-list-orgs', force ? { refresh: true } : {});
      corveilOrgs = (res && res.orgs) || [];
    } catch (e) {
      corveilOrgs = corveilOrgs || [];
      corveilOrgsError = (e && (e.message || String(e))) || 'could not load organizations';
    } finally {
      corveilOrgsLoading = false;
      refreshOrgGatewayPickers();
    }
  }

  // Patch every mounted org-picker in place (select options, loading/disabled,
  // status line). The wrap stays in the tree, so the surrounding workspace /
  // Automation form keeps focus and scroll.
  function refreshOrgGatewayPickers() {
    document.querySelectorAll('.st-org-gateway').forEach(paintOrgGatewayPicker);
  }

  function paintOrgGatewayPicker(wrap) {
    const ui = wrap._orgGw;
    if (!ui) return;
    const opts = ui.opts;
    const key = targetKey(opts.target);
    const conn = S.cfg.corveilConnection || null;
    const current = opts.current;
    const isOn = !!(current && (current.baseURL || '').trim());
    const derived = !!(isOn && conn
      && (current.baseURL || '') === (conn.baseURL || '')
      && current.customHeaders
      && Object.keys(current.customHeaders).some((k) => k.toLowerCase() === 'x-citadel-api-key'));
    // A known org means something only while this gateway is set. Advanced
    // manual set/clear forgets it explicitly (forgetPickedOrg); an unset gateway
    // drops it here, so Off can never sit next to a stale org name.
    if (!isOn) delete gatewayOrgByTarget[key];
    const known = isOn ? (gatewayOrgByTarget[key] || null) : null;
    const listed = known ? (corveilOrgs || []).find((o) => o.org_id === known.org_id) : null;
    const knownName = known ? ((listed && listed.org_name) || known.org_name || known.org_id) : '';

    if (!isOn) {
      ui.status.textContent = opts.offText || 'Off: not routing through any AI gateway.';
    } else if (known) {
      ui.status.textContent = 'Routing through Corveil org "' + knownName + '" (' + current.baseURL + ').';
    } else if (derived) {
      ui.status.textContent = 'Gateway set from your Corveil connection (' + current.baseURL + ').';
    } else {
      ui.status.textContent = 'A manually-entered gateway is set (' + current.baseURL + ').';
    }
    ui.status.hidden = false;

    // What the <select> shows: Off for no gateway, the known org for an
    // org-derived one, and the placeholder for a manual gateway (or a derived one
    // whose org the daemon couldn't name) — never an org it doesn't know.
    const selected = !isOn ? GATEWAY_OFF : (known ? known.org_id : '');
    ui.selected = selected;
    const sel = ui.sel;
    sel.innerHTML = '';
    if (corveilOrgsLoading || selected === '') {
      const placeholder = el('option', null,
        corveilOrgsLoading ? 'Loading organizations…' : 'Choose an organization…');
      placeholder.value = '';
      sel.appendChild(placeholder);
    }
    const off = el('option', null, 'Off (no AI gateway)');
    off.value = GATEWAY_OFF;
    sel.appendChild(off);
    // The stored org stays choosable even when it is missing from the list
    // (still loading, a failed fetch, or a membership that has since gone).
    if (known && !listed) {
      const o = el('option', null, knownName);
      o.value = known.org_id;
      sel.appendChild(o);
    }
    for (const org of (corveilOrgs || [])) {
      const bits = [];
      if (org.provisioned) bits.push('key ready');
      if (org.is_active === false) bits.push('inactive');
      const o = el('option', null,
        (org.org_name || org.org_id || '(unnamed org)') + (bits.length ? ' · ' + bits.join(' · ') : ''));
      o.value = org.org_id;
      sel.appendChild(o);
    }
    // Keep the select/refresh disabled for the whole in-flight pick, not just
    // the corveil-list-orgs load — an overlapping Refresh completion used to
    // re-enable the <select> mid-provision (optional harden, #1213 review).
    const busy = corveilOrgsLoading || !!ui.picking;
    sel.disabled = busy;
    sel.value = selected;

    if (corveilOrgsError) {
      ui.note.textContent = 'Could not load organizations: ' + corveilOrgsError;
      ui.note.className = 'st-perm-status';
      ui.note.hidden = false;
    } else if (corveilOrgs && !corveilOrgs.length && !corveilOrgsLoading) {
      ui.note.textContent = 'No Corveil organizations found for your account.';
      ui.note.className = 'st-help';
      ui.note.hidden = false;
    } else {
      ui.note.textContent = '';
      ui.note.hidden = true;
    }
    ui.refresh.disabled = busy;
  }

  // Forget which org one gateway target came from. Called from the Advanced
  // manual editor's apply/clear path so a following S.render() cannot resurrect
  // the last org on a hand-written (or freshly cleared) gateway.
  function forgetPickedOrg(target) {
    delete gatewayOrgByTarget[targetKey(target)];
  }

  // The org-picker gateway control (corveil/crow#1123). Replaces the raw
  // base-URL+headers editor when a Corveil connection exists: pick an org and Crow
  // provisions its one gateway key (corveil-select-org) and writes the DERIVED
  // gateway — base URL + x-citadel-api-key — through the same local-only POST the
  // manual editor uses, but with { orgId } so the daemon fills in the key secret it
  // never hands the browser. The manual editor stays reachable under "Advanced".
  //
  // The first choice is Off (CROW-1478): no gateway at all, the same state the
  // manual editor's Clear leaves, made a decision you can see and pick.
  //
  //   opts.target       — 'manager' | workspace id; keys gatewayOrgByTarget.
  //   opts.current      — the stored gateway ({baseURL, customHeaders}) or null.
  //   opts.postOrg(id)  — POST the derived gateway ({ orgId: id }); returns a Promise.
  //   opts.clear()      — turn the gateway off through the manual editor's clear
  //                       path (POST { clear: true }); returns a Promise.
  //   opts.offText      — optional status line for Off, naming what it covers.
  //   opts.setGateway(g)— set the local gateway (cfg.managerGateway / draft.gateway).
  //   opts.onApplied(g) — optional; parent patches sibling controls (session-log
  //                       checkbox) without a full-modal S.render().
  //   opts.manual       — the manual gatewayEditor node (the Advanced fallback).
  function orgGatewayEditor(opts) {
    const wrap = el('div', 'st-org-gateway');
    const conn = S.cfg.corveilConnection || null;

    const status = el('div', 'st-perm-status');
    status.hidden = true;
    wrap.appendChild(status);

    // Kick the lazy load on first paint; finally-refreshOrgGatewayPickers
    // swaps options on THIS wrap instead of rebuilding the modal.
    if (corveilOrgs === null && !corveilOrgsLoading) loadCorveilOrgs(false);

    const msg = el('div', 'st-perm-status', '');
    const sel = el('select', 'st-select');
    const note = el('div', 'st-perm-status');
    note.hidden = true;
    const refresh = el('button', 'action-btn', 'Refresh organizations');
    refresh.type = 'button';
    refresh.onclick = () => loadCorveilOrgs(true);

    wrap._orgGw = { opts, status, sel, note, msg, refresh, picking: false, selected: '' };
    const busy = (on) => {
      wrap._orgGw.picking = on;
      sel.disabled = on || corveilOrgsLoading;
      refresh.disabled = on || corveilOrgsLoading;
    };
    sel.onchange = async () => {
      const orgId = sel.value;
      if (!orgId || orgId === wrap._orgGw.selected) return;
      if (orgId === GATEWAY_OFF) {
        if (typeof opts.clear !== 'function') { paintOrgGatewayPicker(wrap); return; }
        // The manual editor's clear: it POSTs { clear: true }, forgets the org
        // and re-renders, so the Advanced editor is rebuilt empty too.
        busy(true);
        msg.textContent = 'Turning the AI gateway off…';
        try {
          await opts.clear();
        } catch (e) {
          // Nothing was cleared: repaint back onto the stored choice, so picking
          // Off again fires `change` again.
          busy(false);
          paintOrgGatewayPicker(wrap);
          msg.textContent = 'Failed: ' + (e && (e.message || e));
          return;
        }
        busy(false);
        msg.textContent = '';
        return;
      }
      const org = (corveilOrgs || []).find((x) => x.org_id === orgId) || null;
      const stored = gatewayOrgByTarget[targetKey(opts.target)];
      const label = (org && org.org_name)
        || (stored && stored.org_id === orgId && stored.org_name) || orgId;
      busy(true);
      msg.textContent = 'Provisioning gateway for ' + label + '…';
      try {
        // Mint or reuse the org's one gateway key, then write the derived gateway.
        await rpc('corveil-select-org', { org_id: orgId });
        await opts.postOrg(orgId);
      } catch (e) {
        // The pick itself failed — nothing was stored. Repaint back onto the stored
        // choice (Off, the previous org, or the placeholder) so re-picking the SAME
        // org fires `change` again: HTML `change` does not re-fire for an unchanged
        // value, which would otherwise strand this ticket's primary control on the
        // org that just failed.
        busy(false);
        paintOrgGatewayPicker(wrap);
        msg.textContent = 'Failed: ' + (e && (e.message || e));
        return;
      }
      // The gateway is written. Everything past this point is success bookkeeping, so
      // a throw here must NOT report the pick as failed. Mark the org provisioned in
      // place so its "key ready" badge is right on the next paint without a refetch,
      // then show the derived gateway locally — the header value is a secret we don't
      // hold, so blank it, exactly how a stored gateway reads back after stripping.
      if (org) org.provisioned = true;
      const g = { baseURL: (conn && conn.baseURL) || '',
        customHeaders: { 'x-citadel-api-key': '' } };
      opts.setGateway(g);
      // Keep the just-picked org selected for the life of the modal, and point
      // opts.current at the derived gateway so the in-place status line updates
      // (S.render() used to rebuild the whole modal from cfg/draft).
      opts.current = g;
      gatewayOrgByTarget[targetKey(opts.target)] = { org_id: orgId, org_name: label };
      // Best-effort: refresh the connection so the Integrations tab's per-org key
      // metadata reflects the new key. A failure here leaves the gateway stored and
      // the picker correct, so it must not surface as a failed pick.
      try { await refreshCorveilConnection(); } catch (_) { /* best-effort */ }
      wrap._orgGw.picking = false;
      msg.textContent = '';
      paintOrgGatewayPicker(wrap);
      if (typeof opts.onApplied === 'function') opts.onApplied(g);
    };
    wrap.appendChild(S.field('Organization', sel,
      'Pick a Corveil organization — Crow provisions its gateway key and points this gateway at it. '
      + 'Off routes through no gateway.'));
    wrap.appendChild(note);
    wrap.appendChild(msg);
    wrap.appendChild(S.field(null, refresh));

    // Manual entry stays available as an advanced fallback. Native <details> keeps
    // it collapsed by default and needs no extra render state. paintOrgGatewayPicker
    // never rebuilds this node, so an expanded Advanced panel survives org load/pick.
    const adv = el('details', 'st-advanced-gateway');
    const sum = el('summary', 'st-advanced-summary', 'Enter a gateway manually');
    adv.appendChild(sum);
    adv.appendChild(opts.manual);
    wrap.appendChild(adv);
    paintOrgGatewayPicker(wrap);
    return wrap;
  }

  function renderIntegrations(body) {
    renderClaudeCard(body);
    renderCodexCard(body);
    renderOpencodeCard(body);
    renderGrokCard(body);
    renderAntigravityCard(body);
    renderAwsCard(body);
    renderReleaseUrlsCard(body);
    body.appendChild(S.group('Corveil'));
    body.appendChild(el('div', 'st-help',
      'Connect Crow to your Corveil account to provision AI-gateway keys and ship '
      + 'session transcripts to the organizational knowledge graph.'));
    renderCorveilCard(body);
    renderMachineCard(body);
    renderMachineWeights(body);
  }

  // ---- AWS (crow#2014) ------------------------------------------------------
  //
  // The AWS profiles Crow may ask about, each with the account number it should
  // reach. Until one is added Crow runs no AWS command for it. Read from
  // `get-aws-sign-in`; adding and removing go through `aws-profile-set` and
  // `aws-profile-remove`, which only this web UI in a local browser may call
  // (an agent's `crow` can't). Not part of the Save flow: they live in
  // aws-sign-in.json, not config.json.
  let awsState = null;   // the last answer, so a re-render paints at once
  let awsNote = '';      // the line under the form (added / failed)
  let awsDraft = { name: '', account: '' };

  function awsErrText(e) { return (e && e.message) || String(e || 'error'); }

  function renderAwsCard(body) {
    awsNote = '';
    body.appendChild(S.group('AWS'));
    body.appendChild(el('div', 'st-help',
      'A session whose steps need AWS can wait for a sign-in: it shows in the Inbox, and Crow tells the session '
      + 'once you have signed in. Add each profile once, with the account number it should reach. Crow then asks '
      + 'the AWS CLI whether it is signed in, only while a session waits or asks. It reads no file in ~/.aws and '
      + 'keeps no credential.'));
    const card = el('div', 'st-aws');
    body.appendChild(card);
    if (awsState) paintAwsCard(card);
    else card.appendChild(el('div', 'st-perm-status', 'Loading…'));
    loadAws(card);
  }

  async function loadAws(card) {
    let res;
    try {
      res = await rpc('get-aws-sign-in');
    } catch (e) {
      if (card.isConnected && !awsState) {
        card.replaceChildren(el('div', 'st-perm-status', 'Could not read the AWS profiles: ' + awsErrText(e)));
      }
      return;
    }
    const before = JSON.stringify(awsState && awsState.profiles);
    awsState = { profiles: (res && res.profiles) || [] };
    if (!card.isConnected) return;
    // The same profiles: leave the form alone, someone may be typing in it.
    if (JSON.stringify(awsState.profiles) === before) return;
    paintAwsCard(card);
  }

  function paintAwsCard(card) {
    card.replaceChildren();
    const profiles = awsState.profiles;
    if (!profiles.length) card.appendChild(el('div', 'st-empty', 'No AWS profiles yet: Crow runs no AWS command.'));
    for (const p of profiles) {
      const row = el('div', 'st-row st-aws-profile');
      const main = el('div', 'st-row-main');
      main.appendChild(el('div', 'st-row-title', p.name));
      main.appendChild(el('div', 'st-row-sub', 'Account ' + p.account));
      row.appendChild(main);
      if (S.isLocal) {
        const remove = el('button', 'action-btn action-danger', 'Remove');
        remove.type = 'button';
        remove.setAttribute('aria-label', 'Remove AWS profile ' + p.name);
        remove.onclick = () => removeAwsProfile(card, p);
        row.appendChild(remove);
      }
      card.appendChild(row);
    }
    if (!S.isLocal) {
      card.appendChild(S.readonlyNote(
        'Add or remove AWS profiles from a local browser (on the machine running crowd).'));
      return;
    }
    const field = (key, placeholder, mode) => {
      const input = el('input', 'st-input st-aws-' + key);
      input.type = 'text';
      input.placeholder = placeholder;
      input.autocomplete = 'off';
      input.spellcheck = false;
      if (mode) input.inputMode = mode;
      input.value = awsDraft[key];
      input.oninput = () => { awsDraft[key] = input.value; };
      input.onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); addAwsProfile(card); } };
      return input;
    };
    card.appendChild(S.field('Profile name', field('name', 'my-profile'),
      'As in your AWS config. Using a name from the list changes its account number.'));
    card.appendChild(S.field('Account number', field('account', '123456789012', 'numeric'),
      'The 12-digit account a sign-in to this profile should reach. If it reaches another one, no session is told to go on.'));
    const add = el('button', 'action-btn action-primary st-aws-add', 'Add profile');
    add.type = 'button';
    add.onclick = () => addAwsProfile(card);
    card.appendChild(S.field(null, add));
    const note = el('div', 'st-perm-status st-aws-note', awsNote);
    note.setAttribute('role', 'status');
    card.appendChild(note);
  }

  async function awsWrite(card, method, params, done) {
    const buttons = card.querySelectorAll('button');
    buttons.forEach((b) => { b.disabled = true; });
    try {
      const res = await rpc(method, params);
      awsState = { profiles: (res && res.profiles) || [] };
      awsNote = done();
    } catch (e) {
      awsNote = 'Failed: ' + awsErrText(e);
    }
    if (card.isConnected) paintAwsCard(card);
  }

  function addAwsProfile(card) {
    const name = awsDraft.name.trim();
    const account = awsDraft.account.trim();
    if (!name || !account) {
      awsNote = 'Enter the profile name and its account number.';
      paintAwsCard(card);
      return;
    }
    return awsWrite(card, 'aws-profile-set', { name, account }, () => {
      awsDraft = { name: '', account: '' };
      return 'Saved ' + name + '.';
    });
  }

  async function removeAwsProfile(card, p) {
    if (!await confirmModal(
      'Remove the AWS profile ' + p.name + '? Crow stops asking about it, and a session that waits on it isn’t told '
      + 'about a sign-in. Your AWS config stays as it is.',
      { title: 'Remove AWS profile', okLabel: 'Remove', danger: true })) return;
    await awsWrite(card, 'aws-profile-remove', { name: p.name }, () => 'Removed ' + p.name + '.');
  }

  // ---- Releases (crow#2016) -------------------------------------------------
  //
  // The version URLs in the repos' release recipes. After a deploy Crow reads
  // one to see which version is live, but only after a yes here. An agent
  // writes the recipe, so `release-version-url-allow` answers this web UI alone.
  let releaseUrls = null;   // the last answer, so a re-render paints at once
  let releaseUrlsNote = '';

  function renderReleaseUrlsCard(body) {
    releaseUrlsNote = '';
    body.appendChild(S.group('Releases'));
    body.appendChild(el('div', 'st-help',
      'A repo’s release recipe can name an address that answers with the version that is live. Crow reads it after a '
      + 'deploy, once you allow it here: a plain request, with no credentials. If the recipe changes to another '
      + 'address, that one needs its own yes.'));
    const card = el('div', 'st-release-urls');
    body.appendChild(card);
    if (releaseUrls) paintReleaseUrls(card);
    else card.appendChild(el('div', 'st-perm-status', 'Loading…'));
    loadReleaseUrls(card);
  }

  async function loadReleaseUrls(card) {
    try {
      releaseUrls = await rpc('release-urls');
    } catch (e) {
      if (card.isConnected && !releaseUrls) {
        card.replaceChildren(el('div', 'st-perm-status',
          'Could not read the version URLs: ' + ((e && e.message) || String(e || 'error'))));
      }
      return;
    }
    if (card.isConnected) paintReleaseUrls(card);
  }

  function paintReleaseUrls(card) {
    card.replaceChildren();
    const rows = releaseUrls.urls || [];
    if (!rows.length) card.appendChild(el('div', 'st-empty', 'No recipe names a version URL.'));
    for (const u of rows) {
      const row = el('div', 'st-row st-release-url');
      const main = el('div', 'st-row-main');
      main.appendChild(el('div', 'st-row-title', u.repo));
      main.appendChild(el('div', 'st-row-sub', u.url));
      main.appendChild(el('div', 'st-row-sub', (u.allowed ? 'Crow may read it' : 'Not allowed: Crow doesn’t read it')
        + (u.in_recipe ? '' : ' · no longer in the recipe')));
      row.appendChild(main);
      const button = el('button', 'action-btn ' + (u.allowed ? 'action-danger' : 'action-primary'),
        u.allowed ? 'Stop reading' : 'Allow');
      button.type = 'button';
      button.setAttribute('aria-label', (u.allowed ? 'Stop reading ' : 'Allow ') + u.url + ' for ' + u.repo);
      button.onclick = () => setReleaseUrl(card, u);
      row.appendChild(button);
      card.appendChild(row);
    }
    for (const bad of releaseUrls.unreadable || []) {
      card.appendChild(el('div', 'st-perm-status', bad.name + ': ' + bad.reason));
    }
    const note = el('div', 'st-perm-status st-release-urls-note', releaseUrlsNote);
    note.setAttribute('role', 'status');
    card.appendChild(note);
  }

  async function setReleaseUrl(card, u) {
    card.querySelectorAll('button').forEach((b) => { b.disabled = true; });
    try {
      releaseUrls = await rpc('release-version-url-allow', { repo: u.repo, url: u.url, allowed: !u.allowed });
      releaseUrlsNote = (u.allowed ? 'Crow no longer reads ' : 'Crow may read ') + u.url + '.';
    } catch (e) {
      releaseUrlsNote = 'Failed: ' + ((e && e.message) || String(e || 'error'));
    }
    if (card.isConnected) paintReleaseUrls(card);
  }

  // ---- This machine (crow#1821) -------------------------------------------
  //
  // The machine id crowd minted for this install, the label Corveil shows for it,
  // and how each heartbeat destination is doing. Read from `machine-get`, which is
  // un-gated (no key: destinations are named by base URL and workspaces), so a
  // remote browser sees it too. Renaming goes through `machine-set-label`, which
  // is local-only like the Corveil connection verbs, so a remote browser gets a
  // read-only note instead of an input. Neither is part of the Save flow: the
  // identity lives in machine.json, not config.json.
  //
  // The last payload is kept module-level so a re-render (tab switch, Refresh)
  // paints at once instead of flashing "Loading…"; every render still re-reads it.
  let machineState = null;
  let machineNote = '';  // the line under the label editor (saved / failed)

  function renderMachineCard(body) {
    // A note from a save belongs to the paint after it, not to every later render.
    machineNote = '';
    body.appendChild(S.group('This machine'));
    body.appendChild(el('div', 'st-help',
      'Crow names this machine with an id it mints once per install. While the '
      + 'machines.identity trial is on, crowd registers the machine with each Corveil '
      + 'destination your workspaces upload session logs to, and tags each upload with it.'));
    const card = el('div', 'st-machine');
    body.appendChild(card);
    if (machineState) paintMachineCard(card, machineState);
    else card.appendChild(el('div', 'st-perm-status', 'Loading…'));
    loadMachine(card);
  }

  // Fetch machine-get without holding up the rest of the tab. A card a later
  // render replaced is detached by the time the answer arrives: leave it alone.
  async function loadMachine(card) {
    let res;
    try {
      res = await rpc('machine-get');
    } catch (e) {
      if (!card.isConnected) return;
      if (machineState) return;  // keep the last good paint over a transient error
      card.replaceChildren(el('div', 'st-perm-status',
        'Could not read this machine’s identity: ' + ((e && e.message) || e)));
      return;
    }
    if (!res || !res.machine_id) {
      if (card.isConnected && !machineState) {
        card.replaceChildren(el('div', 'st-perm-status', 'This crowd doesn’t report a machine identity.'));
      }
      return;
    }
    machineState = res;
    if (card.isConnected) paintMachineCard(card, res);
  }

  function paintMachineCard(card, m) {
    card.replaceChildren();
    card.appendChild(S.textField('Machine ID', { v: m.machine_id || '' }, 'v', {
      readonly: true,
      help: 'Kept in machine.json in Application Support and checked against this '
        + 'machine’s hardware on every start: a copy on another machine gets a new id.',
    }));
    renderMachineLabel(card, m);

    const on = !!(m.flag && m.flag.on);
    const flagLine = el('div', 'st-perm-status');
    if (on) {
      flagLine.textContent = 'Heartbeat on: every ' + (m.interval_seconds || 30)
        + ' s to each Corveil destination below.';
    } else {
      flagLine.appendChild(document.createTextNode(
        'Heartbeat off: turn on the machines.identity trial (Settings → Experimental → Trials or '));
      flagLine.appendChild(el('code', null, 'crow flag on machines.identity'));
      flagLine.appendChild(document.createTextNode(').'));
    }
    card.appendChild(flagLine);
    if (!on) return;

    const dests = m.destinations || [];
    if (!dests.length) {
      card.appendChild(el('div', 'st-empty',
        'No destinations: no workspace uploads session logs through a Corveil gateway.'));
      return;
    }
    for (const d of dests) {
      const row = el('div', 'st-row st-machine-dest');
      const ok = !d.paused && !d.last_error && !!d.last_ok_at;
      row.appendChild(el('span', 'st-corveil-dot' + (ok ? ' on' : '')));
      const main = el('div', 'st-row-main');
      main.appendChild(el('div', 'st-row-title', d.base_url || '(no base URL)'));
      main.appendChild(el('div', 'st-row-sub', machineDestSub(d)));
      row.appendChild(main);
      card.appendChild(row);
    }
  }

  // "Corveil, RadiusMethod · last OK 12/20/2026, 3:42 PM · paused: feature_disabled".
  // A paused destination's last_error restates the pause, so it shows only the pause.
  function machineDestSub(d) {
    const parts = [];
    const ws = (d.workspaces || []).join(', ');
    if (ws) parts.push(ws);
    const okAt = d.last_ok_at ? new Date(d.last_ok_at) : null;
    parts.push(okAt && !isNaN(okAt.getTime()) ? 'last OK ' + okAt.toLocaleString() : 'never reached');
    if (d.paused) {
      parts.push('paused: ' + d.paused);
    } else if (d.last_error) {
      const n = d.consecutive_failures || 0;
      parts.push(d.last_error + (n > 1 ? ' (' + n + ' in a row)' : ''));
    }
    return parts.join(' · ');
  }

  function renderMachineLabel(card, m) {
    const custom = m.label_source === 'custom';
    const help = 'What Corveil shows for this machine. It follows the short host name until you name it.';
    if (!S.isLocal) {
      card.appendChild(S.textField('Label', { v: m.label || '' }, 'v', { readonly: true, help }));
      card.appendChild(S.readonlyNote(
        'Renaming this machine is available only from a local browser (on the machine running crowd).'));
      return;
    }
    const wrap = el('div', 'st-machine-label-row');
    const input = el('input', 'st-input');
    input.type = 'text';
    input.value = custom ? (m.label || '') : '';
    // Blank means the host name, so show it where the label would go.
    input.placeholder = custom ? 'Short host name' : (m.label || 'Short host name');
    const save = el('button', 'action-btn action-primary', 'Save');
    save.type = 'button';
    const reset = el('button', 'action-btn', 'Use host name');
    reset.type = 'button';
    reset.disabled = !custom;
    wrap.appendChild(input);
    wrap.appendChild(save);
    wrap.appendChild(reset);
    card.appendChild(S.field('Label', wrap, help));
    const msg = el('div', 'st-perm-status', machineNote);
    card.appendChild(msg);

    async function send(label) {
      save.disabled = true; reset.disabled = true;
      msg.textContent = 'Saving…';
      try {
        const res = await rpc('machine-set-label', { label });
        machineState = res;
        machineNote = label == null ? 'Back to the host name.' : 'Saved.';
        if (card.isConnected) paintMachineCard(card, res);
      } catch (e) {
        msg.textContent = 'Failed: ' + ((e && e.message) || e);
        save.disabled = false; reset.disabled = !custom;
      }
    }
    // Applies at once (the next heartbeat carries it); a blank label is the host name.
    save.onclick = () => send(input.value.trim() || null);
    reset.onclick = () => send(null);
    input.onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); save.onclick(); } };
  }

  // ---- Machines (crow#1832) -----------------------------------------------
  //
  // How this machine's picker weighs each of your machines when New's
  // Host is Automatic, while the machines.picker trial is on:
  // each machine `machines-list` returns once, with its load and score, and a
  // weight select that saves through `machines-weight-set` at once. Weights
  // are this crowd's own (machine.json), not part of the Save flow.
  const MACHINE_WEIGHTS = [['prefer', 'Prefer'], ['normal', 'Normal'], ['less', 'Less often'], ['manual', 'Manual only']];

  function renderMachineWeights(body) {
    if (typeof machinesPickerOn === 'undefined' || !machinesPickerOn) return;
    body.appendChild(S.group('Machines'));
    body.appendChild(el('div', 'st-help',
      'How much this machine’s picker likes sending a new Manager to each of your machines when '
      + 'New’s Host is Automatic. A machine’s score is weight × cores × '
      + '(1 − CPU) × free memory, and one that stays up beats one that doesn’t. Manual only keeps '
      + 'a machine out of Automatic’s picks; you can still pick it by hand.'));
    const card = el('div', 'st-machine-weights');
    body.appendChild(card);
    card.appendChild(el('div', 'st-perm-status', 'Loading…'));
    loadMachineWeights(card);
  }

  async function loadMachineWeights(card) {
    let res;
    try {
      res = await rpc('machines-list');
    } catch (e) {
      if (card.isConnected) {
        card.replaceChildren(el('div', 'st-perm-status', 'Could not list your machines: ' + ((e && e.message) || e)));
      }
      return;
    }
    if (card.isConnected) paintMachineWeights(card, res || {});
  }

  // "12 cores · CPU 62% · 21% memory free · stays up · score 23.9", or why
  // Automatic passes it over.
  function machineLoadSub(m) {
    const parts = [];
    if (m.this_machine) parts.push('this machine');
    if (m.cores) parts.push(m.cores + ' cores');
    if (typeof m.cpu === 'number') parts.push('CPU ' + Math.round(m.cpu * 100) + '%');
    if (typeof m.free_memory === 'number') parts.push(Math.round(m.free_memory * 100) + '% memory free');
    if (m.always_on) parts.push('stays up');
    if (m.online === false) parts.push('offline');
    if (m.skip_text && m.skip !== 'offline') parts.push(m.skip_text);
    else if (typeof m.score === 'number') parts.push('score ' + (Math.round(m.score * 10) / 10));
    return parts.join(' · ');
  }

  function paintMachineWeights(card, res) {
    card.replaceChildren();
    const seen = new Set();
    const rows = (res.machines || []).filter((m) => {
      const key = String(m.machine_uid || '').toLowerCase();
      if (!key || seen.has(key)) return false;
      seen.add(key);
      return true;
    });
    rows.sort((a, b) => (b.this_machine ? 1 : 0) - (a.this_machine ? 1 : 0));
    for (const m of rows) {
      const row = el('div', 'st-row st-machine-weight');
      row.appendChild(el('span', 'st-corveil-dot' + (m.online !== false ? ' on' : '')));
      const main = el('div', 'st-row-main');
      main.appendChild(el('div', 'st-row-title', m.label || m.machine_uid));
      main.appendChild(el('div', 'st-row-sub', machineLoadSub(m)));
      row.appendChild(main);
      const sel = el('select', 'st-input st-machine-weight-select');
      sel.setAttribute('aria-label', 'Weight for ' + (m.label || m.machine_uid));
      for (const [value, label] of MACHINE_WEIGHTS) {
        const opt = el('option', null, label);
        opt.value = value;
        sel.appendChild(opt);
      }
      sel.value = m.weight || 'normal';
      const status = el('div', 'st-perm-status st-machine-weight-status');
      sel.onchange = async () => {
        const weight = sel.value;
        sel.disabled = true;
        status.textContent = 'Saving…';
        try {
          await rpc('machines-weight-set', { machine: m.this_machine ? 'this' : m.machine_uid, weight });
          m.weight = weight;
          status.textContent = 'Saved.';
        } catch (e) {
          sel.value = m.weight || 'normal';
          status.textContent = 'Failed: ' + ((e && e.message) || e);
        } finally {
          sel.disabled = false;
        }
      };
      row.appendChild(sel);
      card.appendChild(row);
      card.appendChild(status);
    }
    if (!rows.length) card.appendChild(el('div', 'st-empty', 'No machines are registered yet.'));
    if (res.warning) card.appendChild(el('div', 'st-empty', res.warning));
    for (const e of res.errors || []) {
      card.appendChild(el('div', 'st-empty', (e.base_url || 'A gateway') + ': ' + (e.error || 'didn’t answer')));
    }
  }

  // Connected = the block is present with a non-empty client id. The block reaches
  // the browser only when a connection is stored, and the client id survives
  // transport (only the OAuth token strings are stripped) — so it is the one
  // always-present, required field that separates "connected" from "not".
  function corveilConnected(conn) {
    return !!(conn && (conn.clientID || '').trim());
  }

  // Re-read ONLY cfg.corveilConnection from a fresh get-config, leaving any unsaved
  // edits on other tabs untouched and never marking the form dirty. The connection
  // lives outside the Save flow (authored via local-only POSTs, restored verbatim on
  // set-config), so this is how the tab reflects a connect/disconnect that completed
  // out of band — the OAuth consent happens in a separate browser window.
  async function refreshCorveilConnection() {
    const res = await rpc('get-config');
    let parsed = {};
    try { parsed = JSON.parse((res && res.config) || '{}'); } catch (_) { parsed = {}; }
    S.cfg.corveilConnection = parsed.corveilConnection || null;
    return S.cfg.corveilConnection;
  }

  function renderCorveilCard(body) {
    const conn = S.cfg.corveilConnection || null;
    const connected = corveilConnected(conn);

    const statusRow = el('div', 'st-corveil-status');
    statusRow.appendChild(el('span', 'st-corveil-dot' + (connected ? ' on' : '')));
    statusRow.appendChild(el('span', 'st-corveil-status-text',
      connected ? corveilIdentityLine(conn) : 'Not connected.'));
    body.appendChild(statusRow);

    if (connected) renderCorveilConnected(body, conn);
    else renderCorveilDisconnected(body, conn);
  }

  function corveilUserText(user) {
    const name = ((user && user.name) || '').trim();
    const email = ((user && user.email) || '').trim();
    if (name && email) return name + ' (' + email + ')';
    return name || email || '';
  }
  function corveilIdentityLine(conn) {
    const t = corveilUserText(conn.connectedUser || {});
    return t ? 'Connected as ' + t : 'Connected to Corveil.';
  }

  // Config dates arrive from get-config encoded by a default Swift JSONEncoder,
  // whose .deferredToDate strategy emits a NUMBER of seconds since the 2001-01-01
  // reference epoch — not unix milliseconds, and not ISO. Handing that straight to
  // `new Date(n)` (which reads a bare number as unix ms) renders every date in
  // January 1970 (CROW-1122 review). Convert the number from the Swift epoch here;
  // also accept an ISO-8601 string defensively (the shape `crow corveil status`
  // emits). Returns a Date, or null when the value is absent or unparseable.
  const SWIFT_REFERENCE_EPOCH_MS = Date.UTC(2001, 0, 1); // 978307200000
  function corveilParseDate(v) {
    if (v == null || v === '') return null;
    const d = typeof v === 'number'
      ? new Date(SWIFT_REFERENCE_EPOCH_MS + v * 1000)
      : new Date(v);
    return isNaN(d.getTime()) ? null : d;
  }

  function corveilOrgSub(org) {
    const parts = [];
    if (org.orgID && org.orgID !== org.orgName) parts.push(org.orgID);
    if ((org.keyPrefix || '').trim()) parts.push('key ' + org.keyPrefix + '…');
    const created = corveilParseDate(org.createdAt);
    if (created) parts.push('provisioned ' + created.toLocaleDateString());
    return parts.join(' · ') || '—';
  }

  function renderCorveilConnected(body, conn) {
    // Identity + base URL, read-only — non-secret fields kept in the stripped
    // config, shown the same way as the read-only dev-root path and gateway views.
    const user = conn.connectedUser || {};
    if (corveilUserText(user)) {
      body.appendChild(S.textField('Signed in as', { v: corveilUserText(user) }, 'v', { readonly: true }));
    }
    body.appendChild(S.textField('Base URL', { v: conn.baseURL || '' }, 'v',
      { readonly: true, help: 'The Corveil API endpoint this connection resolves against.' }));

    // Client id + access-token expiry: useful, non-secret connection detail. The
    // token VALUE never reaches the browser (stripped); only its expiry does.
    const detail = [];
    if ((conn.clientID || '').trim()) detail.push('Client ID ' + conn.clientID);
    const exp = corveilParseDate(conn.oauth && conn.oauth.accessTokenExpiresAt);
    if (exp) detail.push('access token expires ' + exp.toLocaleString());
    if (detail.length) body.appendChild(el('div', 'st-perm-status', detail.join(' · ')));

    // Organizations — the per-org gateway-key metadata (never key material; the
    // sk-citadel-… value lives in the generated workspace gateway header, not here).
    body.appendChild(S.group('Organizations'));
    const orgs = conn.orgKeys || [];
    if (!orgs.length) {
      body.appendChild(el('div', 'st-empty', 'No organizations provisioned yet.'));
    } else {
      for (const org of orgs) {
        const row = el('div', 'st-row');
        const main = el('div', 'st-row-main');
        main.appendChild(el('div', 'st-row-title', org.orgName || org.orgID || '(unnamed org)'));
        main.appendChild(el('div', 'st-row-sub', corveilOrgSub(org)));
        row.appendChild(main);
        body.appendChild(row);
      }
    }

    // Disconnect — local-only, like clearing a gateway.
    body.appendChild(S.group('Connection'));
    if (!S.isLocal) {
      body.appendChild(S.readonlyNote(
        'Disconnecting is available only from a local browser (on the machine running crowd).'));
      return;
    }
    const msg = el('div', 'st-perm-status', '');
    const btn = el('button', 'action-btn action-danger', 'Disconnect');
    btn.type = 'button';
    btn.onclick = async () => {
      if (!await confirmModal(
        'Disconnect from Corveil? Crow stops using this connection. The per-org gateway '
        + 'keys are revoked separately on the Corveil side.',
        { title: 'Disconnect from Corveil', okLabel: 'Disconnect', danger: true })) return;
      btn.disabled = true; msg.textContent = 'Disconnecting…';
      try {
        await S.postConfig('/config/corveil-connection', { clear: true });
        S.cfg.corveilConnection = null;
        // Drop the cached memberships too — they belong to the connection just
        // cleared, and a later Connect in this same modal must refetch its own
        // account's orgs rather than paint the previous one's (CROW-1123 review).
        resetCorveilOrgState();
        S.render();
      } catch (e) {
        msg.textContent = 'Failed: ' + (e.message || e);
        btn.disabled = false;
      }
    };
    body.appendChild(S.field('Disconnect', btn,
      'Clears the stored connection on this machine. Applies immediately — no Save needed.'));
    body.appendChild(msg);
  }

  function renderCorveilDisconnected(body, conn) {
    // Connect authors OAuth tokens on the daemon host, so — like the web password
    // and AI gateways — it is refused from a proxied/remote session (the POST's own
    // gate). Show a read-only note rather than a dead button.
    if (!S.isLocal) {
      body.appendChild(S.readonlyNote(
        'Connect to Corveil from a local browser (on the machine running crowd). '
        + 'The sign-in stores OAuth tokens on that machine, so a remote session can’t start it.'));
      return;
    }

    const msg = el('div', 'st-perm-status', corveilConnectNote);
    const urlInput = el('input', 'st-input');
    urlInput.type = 'text';
    urlInput.placeholder = 'https://app.corveil.example';
    urlInput.value = (conn && conn.baseURL) || corveilTrialBaseURL;
    body.appendChild(S.field('Corveil base URL', urlInput,
      'Your Corveil instance’s URL. Crow self-registers an OAuth client and opens your browser to sign in.'));

    const btn = el('button', 'action-btn action-primary', 'Connect to Corveil');
    btn.type = 'button';
    // Disabled while a poll is in flight, so a re-render (Refresh / tab return /
    // reopen) can never present a second, enabled Connect over a pending sign-in.
    btn.disabled = corveilPolling;
    btn.onclick = async () => {
      const baseURL = urlInput.value.trim();
      if (!baseURL) { corveilConnectNote = 'Enter your Corveil base URL.'; msg.textContent = corveilConnectNote; return; }
      btn.disabled = true;
      corveilConnectNote = 'Opening sign-in…';
      corveilAuthorizeURL = '';
      corveilSignupURL = '';
      msg.textContent = corveilConnectNote;
      try {
        const res = await S.postConfig('/integrations/corveil/connect', { baseURL });
        corveilConnectNote = 'A browser window opened to sign in to Corveil. '
          + 'Complete it there — this updates automatically when you’re done.';
        corveilAuthorizeURL = (res && res.authorizeURL) || '';
        startCorveilConnectPoll();
        // Re-render so the whole card reflects the in-flight poll uniformly
        // (Connect disabled, waiting copy, fallback link) from module state.
        S.render();
      } catch (e) {
        corveilConnectNote = 'Failed: ' + (e.message || e);
        corveilAuthorizeURL = '';
        msg.textContent = corveilConnectNote;
        btn.disabled = false;
      }
    };
    body.appendChild(S.field('Connect', btn, 'Applies immediately — no Save needed.'));
    body.appendChild(msg);

    // Auto-open is best-effort on the daemon host; offer the URL as a fallback.
    // Rendered from module state so it survives a re-render while polling.
    if (corveilAuthorizeURL) {
      const fallback = el('div', 'st-perm-status');
      fallback.appendChild(document.createTextNode('Didn’t see a window? '));
      const a = el('a', null, 'Open the sign-in page');
      a.href = corveilAuthorizeURL;
      a.target = '_blank';
      a.rel = 'noopener';
      fallback.appendChild(a);
      body.appendChild(fallback);
    }

    // Free trial (CROW-1783), for someone without a Corveil account. It opens
    // Corveil's sign-up with Crow's campaign rather than the OAuth consent: the
    // sign-up finishes through an emailed link, which Connect's pending request
    // can't wait for. Once the user has signed up, Connect (above) runs as usual
    // and goes straight to consent on the session the sign-up left in the browser.
    // No poll: nothing on this machine changes until that Connect.
    const trial = el('button', 'action-btn', 'Start a free trial');
    trial.type = 'button';
    trial.disabled = corveilPolling;
    trial.onclick = async () => {
      trial.disabled = true;
      corveilConnectNote = 'Opening sign-up…';
      corveilAuthorizeURL = '';
      corveilSignupURL = '';
      msg.textContent = corveilConnectNote;
      try {
        const res = await S.postConfig('/integrations/corveil/connect',
          { baseURL: urlInput.value.trim(), trial: true });
        corveilSignupURL = (res && res.signupURL) || '';
        corveilTrialBaseURL = (res && res.baseURL) || '';
        corveilConnectNote = 'Corveil’s free-trial sign-up opened in your browser. Enter your email, '
          + 'open the link Corveil emails you in that same browser, then come back and click '
          + 'Connect to Corveil to link this Crow.';
        S.render();
      } catch (e) {
        corveilConnectNote = 'Failed: ' + (e.message || e);
        msg.textContent = corveilConnectNote;
        trial.disabled = false;
      }
    };
    body.appendChild(S.field('New to Corveil?', trial,
      'Opens Corveil’s free-trial sign-up at the base URL above, or corveil.io when it’s empty.'));

    if (corveilSignupURL) {
      const fallback = el('div', 'st-perm-status');
      fallback.appendChild(document.createTextNode('Didn’t see a window? '));
      const a = el('a', null, 'Open the sign-up page');
      a.href = corveilSignupURL;
      a.target = '_blank';
      a.rel = 'noopener';
      fallback.appendChild(a);
      body.appendChild(fallback);
    }

    // Manual fallback if the auto-poll window elapses (a slow sign-in). Safe to
    // click during a poll — render() keeps Connect disabled until the poll ends.
    const refresh = el('button', 'action-btn', 'Refresh status');
    refresh.type = 'button';
    refresh.onclick = async () => {
      refresh.disabled = true;
      try { await refreshCorveilConnection(); S.render(); }
      catch (e) { corveilConnectNote = 'Could not refresh: ' + (e.message || e); msg.textContent = corveilConnectNote; refresh.disabled = false; }
    };
    body.appendChild(S.field(null, refresh));
  }

  // After Connect, the OAuth consent completes in a separate browser window and the
  // daemon stores the tokens; this tab still holds the pre-connect config. Poll a
  // fresh get-config until the connection appears (or the user leaves), then
  // re-render — into the connected view on success, or back to an enabled Connect
  // (with "still not connected" copy) on timeout. State lives entirely in the module
  // vars above and the card is a pure function of them, so a mid-poll Refresh / tab
  // switch can't leave a stale, stuck button behind.
  function startCorveilConnectPoll() {
    if (corveilPolling) return;
    corveilPolling = true;
    // Bind this poll to the modal instance that started it: a close+reopen replaces
    // `backdrop` with a new element, and this poll must go inert rather than drive
    // (or double up on) the fresh modal — which reset its own state on open.
    const myBackdrop = S.backdrop;
    let attempts = 0;
    const tick = async () => {
      // Stop if this modal closed/reopened, or the user left the Integrations tab.
      // Clear the transient copy so a later return shows a clean, enabled card.
      if (S.backdrop !== myBackdrop || S.activeTab !== 'integrations') {
        if (S.backdrop === myBackdrop) { corveilPolling = false; corveilConnectNote = ''; corveilAuthorizeURL = ''; }
        return;
      }
      attempts++;
      try {
        if (corveilConnected(await refreshCorveilConnection())) {
          corveilPolling = false;
          corveilConnectNote = '';
          corveilAuthorizeURL = '';
          // Fresh connection → drop any org list cached from a prior one, so the
          // gateway pickers lazily refetch this account's memberships (CROW-1123
          // review). The daemon cache is already connection-keyed; this is the
          // browser-side twin.
          resetCorveilOrgState();
          S.render();
          return;
        }
      } catch (_) { /* transient — keep polling */ }
      if (attempts >= 24) {
        // Consent + 2FA can outlast the poll window. Drop the flag and re-render:
        // Connect comes back enabled and the copy points at Refresh.
        corveilPolling = false;
        corveilConnectNote = 'Still not connected. Finish the Corveil sign-in, then '
          + 'click Refresh status — or Connect again.';
        corveilAuthorizeURL = '';
        S.render();
        return;
      }
      setTimeout(tick, 2500);
    };
    setTimeout(tick, 2500);
  }

  // ---- Claude Code sign-in (crow#1616) ------------------------------------
  //
  // Which Claude account Agent SDK sessions run as: the default one, plus one
  // per set of workspaces that give Claude Code its own config directory. crowd
  // runs Claude Code's own `claude auth login` / `claude auth logout` and reports
  // through the `claude-auth-*` RPCs. The browser only shows the sign-in link
  // and, when Claude Code asks for one, forwards the one-time code the sign-in
  // page shows. Crow never reads or stores the credentials. Unlike the Corveil
  // card this is not local-only: a phone signs in through the same flow.

  // The sign-in methods `claude auth login` offers, in picker order.
  const CLAUDE_METHODS = [
    ['claudeai', 'Claude subscription', 'Use a Claude Pro, Max, Team, or Enterprise plan.'],
    ['console', 'Anthropic Console', 'Use API usage billing from an Anthropic Console account.'],
    ['sso', 'Single sign-on', "Use your organization's SSO."],
  ];
  // A refresh re-runs Claude Code's status check (up to about a minute); a start
  // waits for Claude Code to print its sign-in link.
  const CLAUDE_STATUS_TIMEOUT_MS = 90000;
  const CLAUDE_WRITE_TIMEOUT_MS = 60000;
  // Push states that end a sign-in flow.
  const CLAUDE_FLOW_ENDS = new Set(['signed_in', 'failed', 'cancelled', 'expired']);
  const CLAUDE_REJECTED_LINK = "Claude Code returned a sign-in link Crow won't open.";

  // The one rule for a sign-in link, the same one crowd applies before handing
  // it over: an https link to claude.ai, claude.com or anthropic.com (or a
  // subdomain), no credentials, no whitespace, at most 16,384 characters.
  // Returns the trimmed link, or null when it fails any part.
  const CLAUDE_SIGNIN_HOST = /(?:^|\.)(?:claude\.ai|claude\.com|anthropic\.com)$/i;
  function claudeSignInURL(value) {
    if (typeof value !== 'string') return null;
    const s = value.trim();
    if (!s || s.length > 16384 || /\s/.test(s)) return null;
    let u;
    try { u = new URL(s); } catch (_) { return null; }
    if (u.protocol !== 'https:') return null;
    if (u.username !== '' || u.password !== '') return null;
    if (!CLAUDE_SIGNIN_HOST.test(u.hostname)) return null;
    return s;
  }

  // Module-level so a re-render (tab switch, a Corveil repaint) keeps a sign-in
  // where it was. All of it belongs to one Settings modal: renderClaudeCard
  // resets it when the modal it was built for is gone (a close and reopen).
  let claudeStatus = null;                     // last claude-auth-status answer
  let claudeStatusError = '';                  // last status read failure
  let claudeRechecking = false;                // a Recheck (refresh: true) is in flight
  let claudeFlows = Object.create(null);       // account → sign-in flow (see claudeStartSignIn)
  let claudeNotes = Object.create(null);       // account → inline message
  let claudeSigningOut = Object.create(null);  // account → true while a logout runs
  let claudeCard = null;                       // the mounted card, replaced on every repaint
  let claudeBackdrop = null;                   // the Settings modal the state above belongs to
  // Flows this tab cancelled. A push about one of them is old news: it must not
  // end the flow that replaced it ("Use a code instead") or show its error.
  // Kept across resets; ids are unique.
  const claudeRetired = new Set();

  function resetClaudeSignInState() {
    claudeStatus = null;
    claudeStatusError = '';
    claudeRechecking = false;
    claudeFlows = Object.create(null);
    claudeNotes = Object.create(null);
    claudeSigningOut = Object.create(null);
  }

  // Shown only while new sessions may run on the Agent SDK at all.
  function claudeCardVisible() {
    return typeof uiConfig !== 'undefined' && !!uiConfig && uiConfig.sdkRuntimeEnabled === true;
  }

  function claudeErrText(e) {
    if (e && e.rpcTimeout) return 'crowd did not answer in time. Try again.';
    return String((e && (e.message || e)) || 'Something went wrong.');
  }

  function renderClaudeCard(body) {
    if (!claudeCardVisible()) { claudeCard = null; return; }
    if (S.backdrop !== claudeBackdrop) {
      resetClaudeSignInState();
      claudeBackdrop = S.backdrop;
    }
    claudeCard = buildClaudeCard();
    body.appendChild(claudeCard);
    loadClaudeStatus(false);
  }

  // Repaint the card in place by swapping its node: no S.render(), which would
  // rebuild the whole modal and drop focus. A focused control and a half-typed
  // code carry over to their twins in the new node.
  function paintClaudeCard(focusKey) {
    const old = claudeCard;
    if (!old || !old.isConnected) return;
    const active = document.activeElement;
    const key = focusKey || (active && old.contains(active) && active.dataset
      ? active.dataset.claudeFocus || '' : '');
    const drafts = Object.create(null);
    old.querySelectorAll('input.st-claude-code').forEach((i) => { drafts[i.dataset.account] = i.value; });
    const next = buildClaudeCard();
    next.querySelectorAll('input.st-claude-code').forEach((i) => {
      if (drafts[i.dataset.account]) i.value = drafts[i.dataset.account];
    });
    old.replaceWith(next);
    claudeCard = next;
    if (key) {
      const target = Array.from(next.querySelectorAll('[data-claude-focus]'))
        .find((n) => n.dataset.claudeFocus === key);
      if (target && !target.disabled) target.focus();
    }
  }

  // Apply a status answer unless it is older than the one shown (an overlapping
  // read that finished late).
  function claudeIsNewer(res) {
    if (!claudeStatus) return true;
    const a = Date.parse(res && res.checked_at);
    const b = Date.parse(claudeStatus.checked_at);
    return isNaN(a) || isNaN(b) || a >= b;
  }

  async function loadClaudeStatus(refresh) {
    if (refresh) {
      claudeRechecking = true;
      paintClaudeCard();
    }
    const before = JSON.stringify(claudeStatus) + claudeStatusError;
    try {
      const res = await rpc('claude-auth-status', refresh ? { refresh: true } : {},
        { timeoutMs: CLAUDE_STATUS_TIMEOUT_MS });
      if (res && claudeIsNewer(res)) claudeStatus = res;
      claudeStatusError = '';
    } catch (e) {
      claudeStatusError = claudeErrText(e);
    }
    if (refresh) claudeRechecking = false;
    if (refresh || JSON.stringify(claudeStatus) + claudeStatusError !== before) paintClaudeCard();
  }

  function claudeButton(text, cls, focusKey) {
    const b = el('button', 'action-btn' + (cls ? ' ' + cls : ''), text);
    b.type = 'button';
    if (focusKey) b.dataset.claudeFocus = focusKey;
    return b;
  }

  function buildClaudeCard() {
    const card = el('div', 'st-claude');
    card.appendChild(S.group('Claude Code'));
    card.appendChild(el('div', 'st-help',
      "The Claude account Agent SDK sessions run as. Crow runs Claude Code's own sign-in; "
      + 'it never reads or stores your credentials.'));

    const st = claudeStatus;
    if (!st) {
      card.appendChild(el('div', 'st-perm-status st-claude-status', claudeStatusError
        ? 'Could not read the Claude Code sign-in status: ' + claudeStatusError
        : 'Checking…'));
    } else {
      if (claudeRechecking) {
        card.appendChild(el('div', 'st-perm-status st-claude-status', 'Checking…'));
      } else if (claudeStatusError) {
        card.appendChild(el('div', 'st-perm-status st-claude-status',
          'Could not refresh the sign-in status: ' + claudeStatusError));
      }
      const accounts = Array.isArray(st.accounts) ? st.accounts : [];
      if (!accounts.length) {
        card.appendChild(el('div', 'st-empty', st.claude_found === false
          ? 'Claude Code (`claude`) was not found on the machine running crowd.'
          : 'No Claude accounts to show.'));
      }
      for (const acct of accounts) {
        if (acct && acct.account != null) card.appendChild(claudeAccountRow(acct));
      }
    }

    const recheck = claudeButton(claudeRechecking ? 'Checking…' : 'Recheck', null, 'recheck');
    recheck.disabled = claudeRechecking;
    recheck.onclick = () => loadClaudeStatus(true);
    const checked = st && st.checked_at ? new Date(st.checked_at) : null;
    card.appendChild(S.field(null, recheck,
      'Asks Claude Code again; it can take up to a minute.'
      + (checked && !isNaN(checked.getTime()) ? ' Last checked ' + checked.toLocaleTimeString() + '.' : '')));
    return card;
  }

  // ---- Codex (crow#1875) ---------------------------------------------------
  //
  // Which Codex account SDK sessions run as, and its plan's 5-hour and weekly
  // windows. Both come from `agent-runtime-status`'s `codex_account`: crowd's
  // host check asks Codex itself (`account/read`, then
  // `account/rateLimits/read`), and Codex SDK sessions' rate-limit updates
  // keep the windows current. Crow never reads Codex's credential files and
  // never signs Codex in, so the card has no Sign in button: signed out, it
  // says to run `codex login`. Shown beside Claude Code's, while the SDK
  // runtime is on.
  let codexStatus = null;        // last agent-runtime-status answer
  let codexStatusError = '';     // last read failure
  let codexRechecking = false;   // a Recheck (refresh: true) is in flight
  let codexCard = null;          // the mounted card, replaced on every repaint
  let opencodeCard = null;       // OpenCode's, drawn from the same answer (crow#2037)
  let grokCard = null;           // Grok Build's, likewise (crow#2042)
  let antigravityCard = null;    // Antigravity's, likewise (crow#2044)

  function renderCodexCard(body) {
    if (!claudeCardVisible()) { codexCard = null; return; }
    codexCard = buildCodexCard();
    body.appendChild(codexCard);
    loadCodexStatus(false);
  }

  // Mounted after Codex's card, whose read fills all four.
  function renderOpencodeCard(body) {
    if (!claudeCardVisible()) { opencodeCard = null; return; }
    opencodeCard = buildOpencodeCard();
    body.appendChild(opencodeCard);
  }

  function renderGrokCard(body) {
    if (!claudeCardVisible()) { grokCard = null; return; }
    grokCard = buildGrokCard();
    body.appendChild(grokCard);
  }

  function renderAntigravityCard(body) {
    if (!claudeCardVisible()) { antigravityCard = null; return; }
    antigravityCard = buildAntigravityCard();
    body.appendChild(antigravityCard);
  }

  // The cards show one `agent-runtime-status` answer, so all repaint.
  function paintCodexCard() {
    if (codexCard && codexCard.isConnected) {
      const next = buildCodexCard();
      codexCard.replaceWith(next);
      codexCard = next;
    }
    if (opencodeCard && opencodeCard.isConnected) {
      const next = buildOpencodeCard();
      opencodeCard.replaceWith(next);
      opencodeCard = next;
    }
    if (grokCard && grokCard.isConnected) {
      const next = buildGrokCard();
      grokCard.replaceWith(next);
      grokCard = next;
    }
    if (antigravityCard && antigravityCard.isConnected) {
      const next = buildAntigravityCard();
      antigravityCard.replaceWith(next);
      antigravityCard = next;
    }
  }

  async function loadCodexStatus(refresh) {
    if (refresh) { codexRechecking = true; paintCodexCard(); }
    try {
      codexStatus = await rpc('agent-runtime-status', refresh ? { refresh: true } : {},
        { timeoutMs: CLAUDE_STATUS_TIMEOUT_MS });
      codexStatusError = '';
    } catch (e) {
      codexStatusError = claudeErrText(e);
    }
    if (refresh) codexRechecking = false;
    paintCodexCard();
  }

  // Codex's window names (codexRateLimits in the runtime): its 300-minute
  // window is `five_hour` and its 10080-minute one `seven_day`.
  const CODEX_WINDOWS = [['five_hour', '5-hour'], ['seven_day', 'Weekly']];
  function isoTime(value) {
    const d = value ? new Date(value) : null;
    return d && !isNaN(d.getTime()) ? d : null;
  }
  // A window that has reset since its reading is left out: Codex counts it
  // afresh, so its number and a "limit reached" are stale (crow#1875). crowd
  // leaves it out of runtime-status too; this covers a page left open across
  // the reset. The line ends with when the oldest reading shown was taken,
  // which isn't the check's time: a running session's update can be newer.
  function codexUsageText(usage, now) {
    const at = typeof now === 'number' ? now : Date.now();
    const windows = Array.isArray(usage) ? usage : [];
    const parts = [];
    let oldest = null;
    let reset = false;
    for (const [key, label] of CODEX_WINDOWS) {
      const w = windows.find((x) => x && x.window === key);
      const u = w && typeof w.used_percent === 'number' && isFinite(w.used_percent) ? w.used_percent : null;
      if (u == null) continue;
      const resets = isoTime(w.resets_at);
      if (resets && resets.getTime() <= at) { reset = true; continue; }
      let part = label + ': ' + Math.round(u) + '% used';
      if (w.status === 'rejected' && resets) {
        part += ' (limit reached until ' + resets.toLocaleString() + ')';
      }
      parts.push(part);
      const seen = isoTime(w.observed_at);
      if (seen && (!oldest || seen < oldest)) oldest = seen;
    }
    if (!parts.length) {
      return reset ? 'Usage has reset since the last reading. Recheck to read it again.' : 'Usage unavailable';
    }
    return parts.join(' · ') + (oldest ? ' · as of ' + oldest.toLocaleTimeString() : '');
  }

  const CODEX_METHODS = { chatgpt: 'ChatGPT', apiKey: 'API key' };

  function buildCodexCard() {
    const card = el('div', 'st-claude st-codex');
    card.appendChild(S.group('Codex'));
    card.appendChild(el('div', 'st-help',
      "The Codex account Agent SDK sessions run as. Crow asks Codex itself; it never reads Codex's "
      + 'credential files and never signs Codex in.'));

    fillHostAccountCard(card, 'Codex', codexAccountRow, codexStatus && codexStatus.codex_account);
    return card;
  }

  // The card's row, or why there is none yet, and its Recheck.
  function fillHostAccountCard(card, name, rowOf, acct) {
    const st = codexStatus;
    if (!st) {
      card.appendChild(el('div', 'st-perm-status st-claude-status', codexStatusError
        ? 'Could not read the ' + name + ' sign-in status: ' + codexStatusError
        : 'Checking…'));
    } else {
      if (codexRechecking) {
        card.appendChild(el('div', 'st-perm-status st-claude-status', 'Checking…'));
      } else if (codexStatusError) {
        card.appendChild(el('div', 'st-perm-status st-claude-status',
          'Could not refresh the sign-in status: ' + codexStatusError));
      }
      card.appendChild(rowOf(st));
    }

    const recheck = claudeButton(codexRechecking ? 'Checking…' : 'Recheck', null, null);
    recheck.disabled = codexRechecking;
    recheck.onclick = () => loadCodexStatus(true);
    const checked = acct && acct.checked_at ? new Date(acct.checked_at) : null;
    card.appendChild(S.field(null, recheck,
      'Checks this host and asks ' + name + ' again (up to 55 seconds).'
      + (checked && !isNaN(checked.getTime()) ? ' Last checked ' + checked.toLocaleTimeString() + '.' : '')));
  }

  // ---- OpenCode (crow#2037) ------------------------------------------------
  //
  // The OpenCode Crow runs keeps its own database, so its sign-ins are its
  // own: crowd's host check asks it which providers it is connected to. Crow
  // never reads or copies the user's sign-ins and never signs OpenCode in, so
  // the card has no Sign in button; it gives the command to run.
  function buildOpencodeCard() {
    const card = el('div', 'st-claude st-opencode');
    card.appendChild(S.group('OpenCode'));
    card.appendChild(el('div', 'st-help',
      "The sign-ins Agent SDK sessions use. Crow's OpenCode keeps its own, apart from yours: Crow never reads or "
      + 'copies those, and never signs OpenCode in.'));
    fillHostAccountCard(card, 'OpenCode', opencodeAccountRow, codexStatus && codexStatus.opencode_account);
    return card;
  }

  function opencodeAccountRow(st) {
    const row = el('div', 'st-claude-account');
    const acct = st.opencode_account;
    const head = el('div', 'st-claude-head');
    const connected = !!acct && (acct.state === 'signed_in' || acct.state === 'environment');
    head.appendChild(el('span', 'st-claude-dot' + (connected ? ' on' : '')));
    head.appendChild(el('span', 'st-claude-name', 'OpenCode'));
    const states = { signed_in: 'Signed in', environment: 'Key from the environment', signed_out: 'Not signed in' };
    head.appendChild(el('span', 'st-claude-state', acct ? states[acct.state] || 'Unknown' : 'Not checked'));
    row.appendChild(head);

    if (!acct) {
      // Asked only of an OpenCode the SDK runtime can start here.
      const o = st.opencode || {};
      const why = o.problem || (o.found ? "The SDK runtime can't start this OpenCode here." : null);
      row.appendChild(el('div', 'st-claude-note', why
        ? why + ' Crow asks for the sign-in once it can.'
        : 'OpenCode (`opencode`) was not found on the machine running crowd.'));
      return row;
    }
    const providers = (Array.isArray(acct.providers) ? acct.providers : [])
      .filter((p) => p && typeof p.name === 'string' && p.name)
      .map((p) => p.name + (p.source === 'environment' && p.variable ? ' (from ' + p.variable + ')' : ''));
    if (providers.length) row.appendChild(el('div', 'st-claude-sub', providers.join(' · ')));
    if (acct.sign_in_command) {
      row.appendChild(el('div', 'st-claude-note', (acct.state === 'signed_in'
        ? 'To sign in to another provider, run this in a terminal on the machine running crowd, then Recheck:'
        : 'To sign in, run this in a terminal on the machine running crowd, then Recheck:')));
      row.appendChild(el('code', 'st-opencode-command', String(acct.sign_in_command)));
    }
    if (acct.state === 'signed_out') {
      row.appendChild(el('div', 'st-claude-note',
        'A workspace with a gateway, or a provider whose key is in your OpenCode config, needs no sign-in.'));
    }
    if (acct.problem) row.appendChild(el('div', 'st-claude-problem', String(acct.problem)));
    return row;
  }

  // ---- Grok Build (crow#2042) ----------------------------------------------
  //
  // Sessions run as the user's own Grok sign-in. crowd's host check asks Grok
  // which ways to sign in it has; Crow never reads its token and never signs
  // it in.
  function buildGrokCard() {
    const card = el('div', 'st-claude st-grok');
    card.appendChild(S.group('Grok Build'));
    card.appendChild(el('div', 'st-help',
      "The sign-in Agent SDK sessions use: your own Grok Build's. Crow asks Grok Build itself; it never asks for or "
      + 'reads its token, and never signs it in.'));
    fillHostAccountCard(card, 'Grok Build', grokAccountRow, codexStatus && codexStatus.grok_account);
    return card;
  }

  function grokAccountRow(st) {
    const row = el('div', 'st-claude-account');
    const acct = st.grok_account;
    const head = el('div', 'st-claude-head');
    const connected = !!acct && (acct.state === 'signed_in' || acct.state === 'environment');
    head.appendChild(el('span', 'st-claude-dot' + (connected ? ' on' : '')));
    head.appendChild(el('span', 'st-claude-name', 'Grok Build'));
    const states = { signed_in: 'Signed in', environment: 'API key', signed_out: 'Not signed in' };
    head.appendChild(el('span', 'st-claude-state', acct ? states[acct.state] || 'Unknown' : 'Not checked'));
    row.appendChild(head);

    const g = st.grok || {};
    if (!acct) {
      // Asked only of a Grok Build the SDK runtime can start here.
      const why = g.problem || (g.found ? "The SDK runtime can't start this Grok Build here." : null);
      row.appendChild(el('div', 'st-claude-note', why
        ? why + ' Crow asks for the sign-in once it can.'
        : 'Grok Build (`grok`) was not found on the machine running crowd.'));
      return row;
    }
    if (g.version) row.appendChild(el('div', 'st-claude-sub', 'Version ' + g.version));
    if (acct.state === 'signed_out') {
      row.appendChild(el('div', 'st-claude-note',
        'To sign in, run this in a terminal on the machine running crowd, then Recheck:'));
      row.appendChild(el('code', 'st-opencode-command', String(acct.sign_in_command || 'grok login')));
      row.appendChild(el('div', 'st-claude-note',
        'A workspace with a gateway, or a model in your Grok config with its own key, needs no sign-in.'));
    }
    if (acct.problem) row.appendChild(el('div', 'st-claude-problem', String(acct.problem)));
    return row;
  }

  // ---- Antigravity (crow#2044) ---------------------------------------------
  //
  // Sessions run as the user's own Antigravity sign-in. crowd's host check asks
  // `agy login --status`; Crow never reads its token and never signs it in.
  function buildAntigravityCard() {
    const card = el('div', 'st-claude st-antigravity');
    card.appendChild(S.group('Antigravity'));
    card.appendChild(el('div', 'st-help',
      "The sign-in Agent SDK sessions use: your own Antigravity's. Crow asks Antigravity itself; it never asks for or "
      + "reads its token, and never signs it in. A workspace with a gateway can't run Antigravity on the Agent SDK yet."));
    fillHostAccountCard(card, 'Antigravity', antigravityAccountRow, codexStatus && codexStatus.antigravity_account);
    return card;
  }

  function antigravityAccountRow(st) {
    const row = el('div', 'st-claude-account');
    const acct = st.antigravity_account;
    const head = el('div', 'st-claude-head');
    head.appendChild(el('span', 'st-claude-dot' + (acct && acct.state === 'signed_in' ? ' on' : '')));
    head.appendChild(el('span', 'st-claude-name', 'Antigravity'));
    const states = { signed_in: 'Signed in', signed_out: 'Not signed in' };
    head.appendChild(el('span', 'st-claude-state', acct ? states[acct.state] || 'Unknown' : 'Not checked'));
    row.appendChild(head);

    const a = st.antigravity || {};
    if (!acct) {
      // Asked only of an Antigravity the SDK runtime can start here.
      const why = a.problem || (a.found ? "The SDK runtime can't start this Antigravity here." : null);
      row.appendChild(el('div', 'st-claude-note', why
        ? why + ' Crow asks for the sign-in once it can.'
        : 'Antigravity (`agy`) was not found on the machine running crowd.'));
      return row;
    }
    if (a.version) row.appendChild(el('div', 'st-claude-sub', 'Version ' + a.version));
    if (acct.state === 'signed_out') {
      row.appendChild(el('div', 'st-claude-note',
        'To sign in, run this in a terminal on the machine running crowd, then Recheck:'));
      row.appendChild(el('code', 'st-opencode-command', String(acct.sign_in_command || 'agy login')));
      row.appendChild(el('div', 'st-claude-note', 'An API key of your own needs no sign-in.'));
    }
    if (acct.problem) row.appendChild(el('div', 'st-claude-problem', String(acct.problem)));
    return row;
  }

  function codexAccountRow(st) {
    const row = el('div', 'st-claude-account');
    const acct = st.codex_account;
    const head = el('div', 'st-claude-head');
    const signedIn = !!acct && acct.state === 'signed_in';
    head.appendChild(el('span', 'st-claude-dot' + (signedIn ? ' on' : '')));
    head.appendChild(el('span', 'st-claude-name', 'Codex'));
    let state = 'Not checked';
    if (acct && acct.state === 'signed_in') state = 'Signed in';
    else if (acct && acct.state === 'signed_out') state = 'Not signed in';
    else if (acct && acct.state === 'not_required') state = 'No sign-in needed';
    else if (acct) state = 'Unknown';
    head.appendChild(el('span', 'st-claude-state', state));
    row.appendChild(head);

    if (!acct) {
      // Asked only of a Codex the SDK runtime can start here.
      const x = st.codex || {};
      const why = x.problem || (x.found ? "The SDK runtime can't start this Codex here." : null);
      row.appendChild(el('div', 'st-claude-note', why
        ? why + ' Crow asks for the sign-in once it can.'
        : 'Codex (`codex`) was not found on the machine running crowd.'));
      return row;
    }
    const who = [CODEX_METHODS[acct.method] || acct.method, acct.plan_type]
      .filter((v) => typeof v === 'string' && v.trim()).join(' · ');
    if (who) row.appendChild(el('div', 'st-claude-sub', who));
    if (signedIn && acct.method === 'chatgpt') row.appendChild(el('div', 'st-claude-usage', codexUsageText(acct.usage)));
    if (acct.state === 'signed_out') {
      row.appendChild(el('div', 'st-claude-note',
        'Run `codex login` in a terminal on the machine running crowd, then Recheck.'));
    } else if (acct.state === 'not_required') {
      row.appendChild(el('div', 'st-claude-note', "Codex's configured provider needs no OpenAI sign-in."));
    }
    if (acct.problem) row.appendChild(el('div', 'st-claude-problem', String(acct.problem)));
    return row;
  }

  // "5-hour: 42% used · 7-day: 10% used" from the rate-limit windows that have a
  // number (a percentage); null windows are skipped. Known windows come first in
  // a fixed order, so the line reads the same whatever order the keys arrive in.
  const CLAUDE_WINDOWS = [
    ['five_hour', '5-hour'], ['seven_day', '7-day'],
    ['seven_day_opus', '7-day Opus'], ['seven_day_sonnet', '7-day Sonnet'],
  ];
  function claudeWindowLabel(key) {
    const known = CLAUDE_WINDOWS.find(([k]) => k === key);
    if (known) return known[1];
    const s = String(key).replace(/^five_hour/, '5-hour').replace(/^seven_day/, '7-day').replace(/_/g, ' ');
    return s.charAt(0).toUpperCase() + s.slice(1);
  }
  function claudeUsageText(usage) {
    const limits = usage && usage.rate_limits_available && usage.rate_limits;
    if (!limits || typeof limits !== 'object') return 'Usage unavailable';
    const order = CLAUDE_WINDOWS.map(([k]) => k);
    const keys = Object.keys(limits).sort((a, b) => {
      const ia = order.indexOf(a), ib = order.indexOf(b);
      if (ia !== ib) return (ia < 0 ? order.length : ia) - (ib < 0 ? order.length : ib);
      return a < b ? -1 : a > b ? 1 : 0;
    });
    const parts = [];
    for (const key of keys) {
      const w = limits[key];
      const u = w && typeof w.utilization === 'number' && isFinite(w.utilization) ? w.utilization : null;
      if (u == null) continue;
      parts.push(claudeWindowLabel(key) + ': ' + Math.round(u) + '% used');
    }
    return parts.length ? parts.join(' · ') : 'Usage unavailable';
  }

  function claudeAccountRow(acct) {
    const id = String(acct.account);
    const row = el('div', 'st-claude-account');
    row.dataset.account = id;

    const head = el('div', 'st-claude-head');
    head.appendChild(el('span', 'st-claude-dot' + (acct.signed_in ? ' on' : '')));
    head.appendChild(el('span', 'st-claude-name', acct.name || id));
    head.appendChild(el('span', 'st-claude-state', acct.signed_in ? 'Signed in' : 'Not signed in'));
    row.appendChild(head);

    const who = [acct.label, acct.email, acct.organization]
      .filter((v) => typeof v === 'string' && v.trim()).join(' · ');
    if (who) row.appendChild(el('div', 'st-claude-sub', who));
    if (acct.signed_in) row.appendChild(el('div', 'st-claude-usage', claudeUsageText(acct.usage)));
    if (acct.problem) row.appendChild(el('div', 'st-claude-problem', String(acct.problem)));

    const flow = claudeFlows[id];
    if (!flow && acct.signing_in) {
      row.appendChild(el('div', 'st-claude-note',
        'A sign-in is already running for this account, from another window or tab.'));
    }
    if (claudeNotes[id]) row.appendChild(el('div', 'st-claude-note st-claude-error', claudeNotes[id]));
    row.appendChild(flow ? claudeFlowPanel(acct, flow) : claudeActions(acct));
    return row;
  }

  function claudeActions(acct) {
    const id = String(acct.account);
    const busy = !!claudeSigningOut[id];
    const bar = el('div', 'st-claude-actions');
    // Always offered: signing in again is how you switch accounts.
    const signIn = claudeButton('Sign in', acct.signed_in ? null : 'action-primary', 'signin:' + id);
    signIn.disabled = busy;
    signIn.onclick = () => {
      delete claudeNotes[id];
      claudeFlows[id] = { phase: 'picking', method: 'claudeai' };
      paintClaudeCard('method:' + id + ':claudeai');
    };
    bar.appendChild(signIn);
    if (acct.signed_in) {
      const out = claudeButton(busy ? 'Signing out…' : 'Sign out', 'action-danger', 'signout:' + id);
      out.disabled = busy;
      out.onclick = () => claudeSignOut(acct);
      bar.appendChild(out);
    }
    return bar;
  }

  // A flow is { phase, method, flowId, url, acceptsCode, note, cancelled }:
  //   picking    — choosing a method; nothing is running on crowd yet
  //   starting   — claude-auth-login-start is waiting for Claude Code's link
  //   waiting    — the link is shown (and the code field, when Claude Code takes one)
  //   submitting — the code is on its way
  //   finishing  — the code was accepted; the claude-auth-changed push ends it
  function claudeFlowPanel(acct, flow) {
    const id = String(acct.account);
    const panel = el('div', 'st-claude-flow');
    const bar = el('div', 'st-claude-actions');
    const cancel = claudeButton('Cancel', null, 'cancel:' + id);

    if (flow.phase === 'picking') {
      const list = el('div', 'st-claude-methods');
      list.setAttribute('role', 'radiogroup');
      list.setAttribute('aria-label', 'Sign-in method');
      for (const [value, name, desc] of CLAUDE_METHODS) {
        const opt = el('label', 'st-claude-method');
        const radio = el('input');
        radio.type = 'radio';
        radio.name = 'claude-method-' + id;
        radio.value = value;
        radio.checked = flow.method === value;
        radio.dataset.claudeFocus = 'method:' + id + ':' + value;
        radio.onchange = () => { if (radio.checked) flow.method = value; };
        const text = el('span', 'st-claude-method-text');
        text.appendChild(el('span', 'st-claude-method-name', name));
        text.appendChild(el('span', 'st-claude-method-desc', desc));
        opt.append(radio, text);
        list.appendChild(opt);
      }
      panel.appendChild(list);
      const go = claudeButton('Continue', 'action-primary', 'continue:' + id);
      go.onclick = () => claudeStartSignIn(id, flow.method, null, null);
      cancel.onclick = () => {
        if (claudeFlows[id] === flow) delete claudeFlows[id];
        paintClaudeCard('signin:' + id);
      };
      bar.append(go, cancel);
      panel.appendChild(bar);
      return panel;
    }

    cancel.onclick = () => claudeCancel(id, flow);
    if (flow.phase === 'starting') {
      panel.appendChild(el('div', 'st-perm-status', 'Starting sign-in…'));
      bar.appendChild(cancel);
      panel.appendChild(bar);
      return panel;
    }

    // waiting / submitting / finishing: the link has passed claudeSignInURL.
    const linkLine = el('div', 'st-claude-link-line');
    const a = el('a', 'st-claude-link', 'Open the Claude sign-in page');
    a.href = flow.url;
    a.target = '_blank';
    a.rel = 'noopener noreferrer';
    a.referrerPolicy = 'no-referrer';
    linkLine.appendChild(a);
    panel.appendChild(linkLine);

    if (flow.acceptsCode) {
      if (flow.phase === 'finishing') {
        panel.appendChild(el('div', 'st-perm-status', 'Finishing sign-in…'));
      } else {
        panel.appendChild(el('div', 'st-help st-claude-code-help',
          'After signing in, claude.ai shows a code. Paste it here.'));
        const codeRow = el('div', 'st-claude-code-row');
        const input = el('input', 'st-input st-claude-code');
        input.type = 'text';
        input.dataset.account = id;
        input.dataset.claudeFocus = 'code:' + id;
        input.autocomplete = 'off';
        input.setAttribute('autocomplete', 'off');
        input.setAttribute('autocapitalize', 'off');
        input.setAttribute('autocorrect', 'off');
        input.spellcheck = false;
        input.setAttribute('spellcheck', 'false');
        input.setAttribute('aria-label', 'Sign-in code');
        input.placeholder = 'Paste the code';
        const submitting = flow.phase === 'submitting';
        const submit = claudeButton(submitting ? 'Submitting…' : 'Submit', 'action-primary', 'submit:' + id);
        submit.disabled = submitting;
        submit.onclick = () => claudeSubmitCode(id, flow, input);
        input.onkeydown = (ev) => {
          if (ev.key === 'Enter' && !submit.disabled) { ev.preventDefault(); claudeSubmitCode(id, flow, input); }
        };
        codeRow.append(input, submit);
        panel.appendChild(codeRow);
      }
    } else {
      panel.appendChild(el('div', 'st-perm-status',
        "Finish signing in in the browser tab that opens. This updates when you're done."));
      // A browser tunnelled in over SSH looks local to crowd but can't reach
      // Claude Code's callback on crowd's localhost: restart with a code.
      const useCode = claudeButton('Use a code instead', 'st-claude-secondary', 'usecode:' + id);
      useCode.onclick = () => claudeUseCode(id, flow);
      bar.appendChild(useCode);
    }
    if (flow.note) panel.appendChild(el('div', 'st-claude-note st-claude-error', flow.note));
    bar.appendChild(cancel);
    panel.appendChild(bar);
    return panel;
  }

  // Start a sign-in for `account`. `callback` is forced to 'client' by "Use a
  // code instead"; otherwise it is read from uiConfig.isLocal now, not at render.
  // `before` runs first (cancelling the flow being replaced).
  async function claudeStartSignIn(id, method, callback, before) {
    const flow = { phase: 'starting', method, flowId: null, url: null, acceptsCode: false,
      note: '', cancelled: false };
    claudeFlows[id] = flow;
    delete claudeNotes[id];
    paintClaudeCard('cancel:' + id);
    if (before) await before();
    if (claudeFlows[id] !== flow) return;
    const cb = callback || (typeof uiConfig !== 'undefined' && uiConfig && uiConfig.isLocal === true
      ? 'server' : 'client');
    let res;
    try {
      res = await rpc('claude-auth-login-start', { account: id, method, callback: cb },
        { timeoutMs: CLAUDE_WRITE_TIMEOUT_MS });
    } catch (e) {
      if (claudeFlows[id] === flow) {
        delete claudeFlows[id];
        claudeNotes[id] = claudeErrText(e);
        paintClaudeCard();
      }
      return;
    }
    const flowId = res && res.flow_id != null ? String(res.flow_id) : '';
    if (claudeFlows[id] !== flow) {
      // Cancelled while Claude Code was starting: don't leave its flow running.
      if (flow.cancelled && flowId) claudeCancelFlow(flowId).catch(() => {});
      return;
    }
    const url = claudeSignInURL(res && res.url);
    if (!flowId || !url) {
      delete claudeFlows[id];
      claudeNotes[id] = flowId ? CLAUDE_REJECTED_LINK : 'crowd did not return a sign-in flow.';
      if (flowId) claudeCancelFlow(flowId).catch(() => {});
      paintClaudeCard();
      return;
    }
    flow.flowId = flowId;
    flow.url = url;
    flow.acceptsCode = res.accepts_code === true;
    flow.phase = 'waiting';
    paintClaudeCard();
  }

  function claudeCancelFlow(flowId) {
    claudeRetired.add(flowId);
    return rpc('claude-auth-login-cancel', { flow_id: flowId });
  }

  async function claudeCancel(id, flow) {
    flow.cancelled = true;
    if (claudeFlows[id] === flow) delete claudeFlows[id];
    paintClaudeCard('signin:' + id);
    if (!flow.flowId) return; // still starting: claudeStartSignIn cancels it on arrival
    try {
      await claudeCancelFlow(flow.flowId);
    } catch (e) {
      claudeNotes[id] = 'Could not cancel the sign-in: ' + claudeErrText(e);
      paintClaudeCard();
    }
  }

  function claudeUseCode(id, flow) {
    flow.cancelled = true;
    const old = flow.flowId;
    claudeStartSignIn(id, flow.method, 'client',
      old ? () => claudeCancelFlow(old).catch(() => {}) : null);
  }

  // The code is sent once and dropped: never logged, never kept, and the field
  // is cleared as it goes.
  async function claudeSubmitCode(id, flow, input) {
    if (claudeFlows[id] !== flow || flow.phase !== 'waiting') return;
    const code = String(input.value || '').trim();
    input.value = '';
    if (!code) {
      flow.note = 'Paste the code from the sign-in page first.';
      paintClaudeCard('code:' + id);
      return;
    }
    flow.phase = 'submitting';
    flow.note = '';
    paintClaudeCard();
    try {
      const res = await rpc('claude-auth-login-code', { flow_id: flow.flowId, code },
        { timeoutMs: CLAUDE_WRITE_TIMEOUT_MS });
      if (claudeFlows[id] !== flow) return;
      if (!res || res.accepted !== true) throw new Error('Claude Code did not accept the code.');
      flow.phase = 'finishing';
      paintClaudeCard('cancel:' + id);
    } catch (e) {
      if (claudeFlows[id] !== flow) return;
      flow.phase = 'waiting';
      flow.note = claudeErrText(e);
      paintClaudeCard('code:' + id);
    }
  }

  async function claudeSignOut(acct) {
    const id = String(acct.account);
    const name = acct.name || id;
    if (!await confirmModal(
      'Sign out of Claude Code for ' + name + (acct.email ? ' (' + acct.email + ')' : '') + '? '
      + 'Agent SDK sessions that run as this account stop working until you sign in again.',
      { title: 'Sign out of Claude Code', okLabel: 'Sign out', danger: true })) return;
    delete claudeNotes[id];
    claudeSigningOut[id] = true;
    paintClaudeCard();
    try {
      await rpc('claude-auth-logout', { account: id }, { timeoutMs: CLAUDE_WRITE_TIMEOUT_MS });
    } catch (e) {
      claudeNotes[id] = 'Could not sign out: ' + claudeErrText(e);
    }
    delete claudeSigningOut[id];
    paintClaudeCard();
    // The claude-auth-changed push re-reads too; this covers a missed one.
    loadClaudeStatus(false);
  }

  // `claude-auth-changed` push (rpc.js): a flow ended, or an account signed out
  // or changed. Ends the local flow it is about, shows its error, and re-reads
  // the status (crowd has already dropped its cached copy).
  function onClaudeAuthChanged(p) {
    if (!p || typeof p !== 'object') return;
    const id = p.account == null ? '' : String(p.account);
    const flowId = p.flow_id ? String(p.flow_id) : '';
    const stale = !!flowId && claudeRetired.has(flowId);
    const flow = id ? claudeFlows[id] : null;
    let ended = false;
    if (flow && !stale) {
      ended = (flowId && flow.flowId) ? flow.flowId === flowId : CLAUDE_FLOW_ENDS.has(p.state);
      if (ended) delete claudeFlows[id];
    }
    if (id && !stale) {
      if (p.error) claudeNotes[id] = String(p.error);
      else if (ended && p.state === 'expired') claudeNotes[id] = 'The sign-in expired. Sign in again to start over.';
      else if (ended && p.state === 'cancelled') claudeNotes[id] = 'The sign-in was cancelled.';
      else if (ended && p.state === 'failed') claudeNotes[id] = 'The sign-in failed.';
      else if (p.state === 'signed_in' || p.state === 'signed_out') delete claudeNotes[id];
    }
    if (claudeCard && claudeCard.isConnected) {
      paintClaudeCard();
      loadClaudeStatus(false);
    }
  }
  window.onClaudeAuthChanged = onClaudeAuthChanged;

  T.integrations = renderIntegrations;
  T.claudeSignInURL = claudeSignInURL;
  T.resetClaudeSignInState = resetClaudeSignInState;
  T.orgGatewayEditor = orgGatewayEditor;
  T.forgetPickedOrg = forgetPickedOrg;
  T.corveilConnected = corveilConnected;
  T.resetCorveilConnectState = resetCorveilConnectState;
})();
