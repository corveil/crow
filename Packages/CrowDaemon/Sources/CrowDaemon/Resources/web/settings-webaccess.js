'use strict';
// Crow web UI — Settings → Web access (CROW-1160).
(function () {
  const T = window.CrowSettingsTabs = window.CrowSettingsTabs || {};
  const S = new Proxy({}, {
    get(_, k) { return window.CrowSettings[k]; },
    set(_, k, v) { window.CrowSettings[k] = v; return true; },
  });

  function renderWebAccess(body) {
    const isSet = !!S.cfg.webAuth;
    body.appendChild(S.group('Web access password'));
    body.appendChild(el('div', 'st-perm-status', isSet
      ? 'A web password is set — non-local (proxied) access requires logging in.'
      : 'No web password set — non-local access is disabled until one is set.'));

    if (!S.isLocal) {
      body.appendChild(S.readonlyNote(
        'The web password can only be set, changed, or removed from a local browser '
        + '(on the machine running crowd) — never from a remote session, so a remote '
        + 'client can’t change the password that gates its own access.'));
    } else {
      const msg = el('div', 'st-perm-status', '');
      const row = el('div', 'st-sound-row');
      const input = el('input', 'st-input');
      input.type = 'password';
      input.placeholder = isSet ? 'New password' : 'Password';
      input.autocomplete = 'new-password';
      const setBtn = el('button', 'action-btn', isSet ? 'Change password' : 'Set password');
      setBtn.type = 'button';
      setBtn.onclick = async () => {
        if (!input.value) { msg.textContent = 'Enter a password.'; return; }
        setBtn.disabled = true; msg.textContent = 'Saving…';
        try {
          await S.postConfig('/config/web-password', { password: input.value });
          S.cfg.webAuth = { hashB64: '', saltB64: '', iterations: 0 }; // reflect "set" locally
          input.value = '';
          S.render();
        } catch (e) { msg.textContent = 'Failed: ' + (e.message || e); setBtn.disabled = false; }
      };
      row.appendChild(input); row.appendChild(setBtn);
      body.appendChild(S.field('Password', row,
        'Required for non-local (proxied) access. Applies immediately — no Save needed.'));
      body.appendChild(msg);

      if (isSet) {
        const rmBtn = el('button', 'action-btn', 'Remove password');
        rmBtn.type = 'button';
        rmBtn.onclick = async () => {
          if (!await confirmModal('Remove the web password? Non-local access will be disabled.', { title: 'Remove password', okLabel: 'Remove', danger: true })) return;
          rmBtn.disabled = true;
          try { await S.postConfig('/config/web-password', { clear: true }); S.cfg.webAuth = null; S.render(); }
          catch (_) { rmBtn.disabled = false; }
        };
        body.appendChild(S.field('Remove', rmBtn, 'Deletes the web password; non-local access is then disabled.'));
      }
    }

    const outBtn = el('button', 'action-btn', 'Log out');
    outBtn.type = 'button';
    outBtn.onclick = async () => {
      try { await fetch('/logout', { method: 'POST' }); } catch (_) {}
      clearSidebarCache(); // as the status bar's Log out does (sidebar-chrome.js)
      location.reload();
    };
    body.appendChild(S.field('Session', outBtn, 'Ends this browser’s login session on this device.'));

    renderTailscale(body);
    renderMCPConnect(body);
    renderMCPTokens(body);
    renderMCPGrants(body);

    body.appendChild(S.group('Remote access'));
    body.appendChild(el('div', 'st-perm-status',
      'Non-local access must go through an HTTPS proxy (the Tailscale switch above, or your own) that forwards to crowd on '
      + 'localhost — bind crowd to loopback so the proxy is the only way in. Direct plain-http LAN access is denied.'));
  }

  // ---- Tailscale (ADR 0056) ----------------------------------------------
  //
  // One switch: crowd runs `tailscale serve`, checks the address and repairs
  // it. What to show is crowd's (`tailscale-serve-get`), the same as
  // `crow tailscale status`. Changing it is local-only, like the password.

  let tailscaleInfo = null;   // last answer, so a re-render doesn't flash empty

  function renderTailscale(body) {
    body.appendChild(S.group('Tailscale'));
    const wrap = el('div', 'st-tailscale');
    body.appendChild(wrap);
    drawTailscale(wrap, tailscaleInfo);
    loadTailscale(wrap, true);
  }

  async function loadTailscale(wrap, refresh) {
    let info;
    try { info = await rpc('tailscale-serve-get', refresh ? { refresh: true } : {}); }
    catch (e) { info = { failed: e.message || String(e) }; }
    showTailscale(wrap, info);
  }

  function showTailscale(wrap, info) {
    if (!info.failed) tailscaleInfo = info;
    // Settings re-renders the whole tab on most actions; draw and keep asking
    // only while this render is still on screen.
    if (!wrap.isConnected) return;
    drawTailscale(wrap, info);
    if (info.state === 'checking') setTimeout(() => { if (wrap.isConnected) loadTailscale(wrap, false); }, 5000);
  }

  function drawTailscale(wrap, info) {
    wrap.innerHTML = '';
    const on = !!(info && info.enabled);
    const row = el('label', 'st-switch-row');
    const input = el('input', 'st-switch');
    input.type = 'checkbox';
    input.checked = on;
    // Off always works. On needs the password, which crowd checks too.
    input.disabled = !S.isLocal || !info || !!info.failed || (!on && !S.cfg.webAuth);
    input.onchange = async () => {
      const enabled = input.checked;
      input.disabled = true;
      line.textContent = enabled ? 'Setting up the address…' : 'Taking the address away…';
      try { showTailscale(wrap, await rpc('tailscale-serve-set', { enabled })); }
      catch (e) {
        alertModal('Could not turn Tailscale ' + (enabled ? 'on' : 'off') + ': ' + (e.message || e));
        loadTailscale(wrap, false);
      }
    };
    row.appendChild(input);
    row.appendChild(el('span', 'st-switch-label', 'Open this Crow on my tailnet'));
    const field = el('div', 'st-field');
    field.appendChild(row);
    field.appendChild(el('div', 'st-help',
      'Crow gives itself an HTTPS address that only your tailnet reaches, checks that it works, and repairs it. '
      + 'Anyone your tailnet lets reach this machine gets the sign-in page. It is never opened to the internet. '
      + 'Applies immediately. Same as `crow tailscale on`.'));
    wrap.appendChild(field);

    const line = el('div', 'st-perm-status', '');
    wrap.appendChild(line);
    if (!info) { line.textContent = 'Checking…'; return; }
    if (info.failed) { line.textContent = 'Could not read the Tailscale state: ' + info.failed; return; }

    if (info.state === 'ok') {
      line.classList.add('st-mcp-status', 'ready');
      line.textContent = 'Working. Open this address on any device on your tailnet:';
    } else if (info.state !== 'off' || info.message !== 'Off') {
      line.textContent = info.message + '.';
    } else if (!S.cfg.webAuth) {
      line.textContent = 'Needs a web password: set one above first.';
    }
    if (info.url) wrap.appendChild(copyLine(info.url));
    if (info.shared_note) wrap.appendChild(el('div', 'st-perm-status st-tailscale-shared', info.shared_note + '.'));
    if (info.port_note && info.state !== 'removing') {
      wrap.appendChild(el('div', 'st-help st-tailscale-port', info.port_note + '.'));
    }
    if (info.fix) {
      const isPage = /^https:\/\//.test(info.fix);
      wrap.appendChild(S.field(isPage ? 'Open' : 'Run on this machine',
        isPage ? docsLink(info.fix, info.fix) : copyLine(info.fix)));
    }
    if (!S.isLocal) {
      wrap.appendChild(S.readonlyNote(
        'Tailscale access can only be turned on or off from a local browser (on the machine running crowd).'));
    }
    if (on) {
      const again = el('button', 'action-btn', 'Check now');
      again.type = 'button';
      again.onclick = () => { again.disabled = true; loadTailscale(wrap, true); };
      wrap.appendChild(again);
    }
  }

  // ---- Connect an MCP client (CROW-1705) ---------------------------------
  //
  // Where a client should connect, by case, with a copyable URL, snippet and
  // setup prompt. A local browser reads `mcp-connect-get`, the RPC behind
  // `crow mcp connect`, so the two show the same thing. That RPC is local-only,
  // so a remote browser builds the same shape with `fallbackConnectInfo` from
  // `get-config` and its own address — keep that function in step with
  // `MCPConnectInfo.swift`.

  const DOCS_URL = 'https://github.com/corveil/crow/blob/main/docs/mcp.md';
  const BASE_PLACEHOLDER = '<your-public-url>';
  const TOKEN_PLACEHOLDER = '<token>';
  const TOKEN_NOTE = 'Note: ' + TOKEN_PLACEHOLDER + ' is a placeholder. Ask me for the token '
    + '(I mint it with `crow mcp token mint`), and never print it or commit it.';
  const CONNECT_TABS = [
    ['local', 'Local', ['local_stdio', 'local_http']],
    ['remote', 'Remote with token', ['remote_token']],
    ['connector', 'Claude connector', ['claude_connector']],
  ];
  const MISSING_TEXT = {
    token: 'an MCP token (mint one under MCP access tokens below)',
    public_url: 'a public https URL (set it above)',
    web_password: 'a web password (set it at the top of this tab)',
  };
  let connectTab = 'local';
  let connectInfo = null;   // last payload, so a re-render doesn't flash empty

  // `MCPConnectInfo.fillToken`: drop the placeholder note, then substitute.
  function fillToken(text, token) {
    return String(text || '').split('\n').filter((l) => l !== TOKEN_NOTE).join('\n')
      .split(TOKEN_PLACEHOLDER).join(token);
  }

  function stdioCase() {
    const snippet = '{\n  "mcpServers": {\n    "crow": {\n      "command": "crow",\n'
      + '      "args": ["mcp", "serve"]\n    }\n  }\n}';
    const claudeAdd = 'claude mcp add crow -- crow mcp serve';
    return {
      id: 'local_stdio',
      title: 'Local client (stdio)',
      summary: 'An MCP client on this machine that can launch a command, such as Claude Code, '
        + 'Claude Desktop or Cursor. Needs no URL and no token.',
      ready: true, missing: [], command: 'crow mcp serve', claude_add: claudeAdd, snippet,
      prompt: 'Connect this coding agent to Crow\'s MCP server. Crow runs on this machine, so use '
        + 'the stdio transport: no URL and no token.\n\nIf you are Claude Code, run:\n  ' + claudeAdd
        + '\n\nOtherwise, add this server to your MCP client configuration:\n' + snippet
        + '\n\n`crow mcp serve` serves the read scopes by default. sessions:prompt and '
        + 'sessions:spawn, which reach running agents, and sessions:merge, which can lead to a merge, '
        + 'are served only when named with --scope.'
        + '\n\nReload your MCP servers if your client needs that, then call Crow\'s list_sessions '
        + 'tool and show me how many sessions it returned.\n\nDocs: ' + DOCS_URL + '#local-client-stdio',
      docs: DOCS_URL + '#local-client-stdio',
    };
  }

  function httpCase(id, title, summary, url, missing, anchor) {
    const header = 'Authorization: Bearer ' + TOKEN_PLACEHOLDER;
    const snippet = '{\n  "mcpServers": {\n    "crow": {\n      "type": "http",\n      "url": "'
      + url + '",\n      "headers": { "Authorization": "Bearer ' + TOKEN_PLACEHOLDER
      + '" }\n    }\n  }\n}';
    const claudeAdd = 'claude mcp add --transport http crow ' + url
      + ' --header "Authorization: Bearer ' + TOKEN_PLACEHOLDER + '"';
    return {
      id, title, summary, url, header, claude_add: claudeAdd, snippet,
      ready: missing.length === 0, missing,
      prompt: 'Connect this coding agent to Crow\'s MCP server over Streamable HTTP.\n\nURL: ' + url
        + '\nHeader: ' + header + '\n' + TOKEN_NOTE + '\n\nIf you are Claude Code, run:\n  ' + claudeAdd
        + '\n\nOtherwise, add this server to your MCP client configuration:\n' + snippet
        + '\n\nThen call Crow\'s list_sessions tool and show me how many sessions it returned. '
        + 'A 401 means the token is wrong, expired or revoked.\n\nDocs: ' + DOCS_URL + '#' + anchor,
      docs: DOCS_URL + '#' + anchor,
    };
  }

  function connectorCase(url, missing) {
    return {
      id: 'claude_connector',
      title: 'Claude connector',
      summary: 'Claude on the web, Desktop or mobile. It runs in Anthropic\'s cloud and signs in '
        + 'with OAuth, so it needs a public HTTPS URL and a web password, and no token.',
      ready: missing.length === 0, missing, url,
      steps: [
        'Set a web password (`crow web-password set`). Crow\'s consent page asks for it before it issues a token.',
        'Publish /mcp and the OAuth paths over public HTTPS, for example with Tailscale Funnel on its own port, '
          + 'so the web UI stays private. The URL here is the public URL; if the Funnel port differs, use that.',
        'In claude.ai open Settings → Connectors → Add custom connector, name it Crow and enter ' + url
          + '. Leave the OAuth client ID and secret empty.',
        'Click Connect and approve on Crow\'s consent page with the web password and the scopes you want.',
      ],
      docs: DOCS_URL + '#claude-connectors-desktop-mobile-web',
    };
  }

  // `MCPConnectInfo.payload`, from what a browser can see: the stored public URL,
  // else this page's own origin (a remote browser came through the proxy, so it
  // is the "seen" origin). The bound port is unknown off-box.
  function fallbackConnectInfo() {
    const publicURL = S.cfg.publicURL || null;
    const seen = !S.isLocal ? location.origin : null;
    const base = publicURL || seen || BASE_PLACEHOLDER;
    const baseSource = publicURL ? 'setting' : (seen ? 'seen' : 'placeholder');
    const now = new Date();
    const activeTokens = (S.cfg.mcpTokens || []).filter((t) =>
      !t.grantID && !(t.expiresAt && new Date(t.expiresAt) <= now)).length;
    const passwordSet = !!S.cfg.webAuth;
    const hasToken = activeTokens > 0;
    const known = baseSource !== 'placeholder';
    const port = S.isLocal && location.port ? location.port : '<port>';
    const remoteURL = base + '/mcp';
    const remoteMissing = [];
    if (!known) remoteMissing.push('public_url');
    if (!hasToken) remoteMissing.push('token');
    const connectorMissing = [];
    if (!passwordSet) connectorMissing.push('web_password');
    if (!known || !base.startsWith('https://')) connectorMissing.push('public_url');
    return {
      public_url: publicURL, seen_origin: seen, web_password_set: passwordSet,
      active_tokens: activeTokens, base, base_source: baseSource, docs_url: DOCS_URL,
      cases: [
        stdioCase(),
        httpCase('local_http', 'Local client over HTTP',
          'A client on this machine that speaks only HTTP. Every /mcp request needs a bearer token, even from localhost.',
          'http://127.0.0.1:' + port + '/mcp', hasToken ? [] : ['token'], 'remote-client-http'),
        httpCase('remote_token', 'Remote client with a token',
          'A client on another device, through the HTTPS proxy in front of crowd (Tailscale serve, ngrok, a port forward).',
          remoteURL, remoteMissing, 'remote-client-http'),
        connectorCase(remoteURL, connectorMissing),
      ],
    };
  }

  function copyButton(label, textFn) {
    const btn = el('button', 'action-btn', label);
    btn.type = 'button';
    btn.onclick = () => {
      copyToClipboard(typeof textFn === 'function' ? textFn() : textFn);
      btn.textContent = 'Copied';
      setTimeout(() => { btn.textContent = label; }, 1500);
    };
    return btn;
  }

  // A read-only value with a copy button beside it: a URL, a header, a command.
  function copyLine(value) {
    const row = el('div', 'st-mcp-copy-line');
    const code = el('code', 'st-mcp-code-inline', value);
    row.appendChild(code);
    row.appendChild(copyButton('Copy', value));
    return row;
  }

  function codeBlock(text) {
    const wrap = el('div', 'st-mcp-block');
    wrap.appendChild(el('pre', 'st-mcp-pre', text));
    wrap.appendChild(copyButton('Copy', text));
    return wrap;
  }

  function docsLink(href, text) {
    const a = el('a', 'st-claude-link', text || 'Setup guide (docs/mcp.md)');
    a.href = href;
    a.target = '_blank';
    a.rel = 'noopener noreferrer';
    return a;
  }

  function renderConnectCase(c) {
    const box = el('div', 'st-mcp-case');
    box.appendChild(el('div', 'st-row-title', c.title));
    box.appendChild(el('div', 'st-help', c.summary));
    const missing = c.missing || [];
    box.appendChild(el('div', 'st-mcp-status ' + (c.ready ? 'ready' : 'missing'), c.ready
      ? 'Ready.'
      : 'Still needed: ' + missing.map((m) => MISSING_TEXT[m] || m).join('; ') + '.'));
    if (c.url) box.appendChild(S.field('URL', copyLine(c.url)));
    if (c.header) box.appendChild(S.field('Header', copyLine(c.header)));
    if (c.claude_add) box.appendChild(S.field('Claude Code', copyLine(c.claude_add)));
    if (c.snippet) box.appendChild(S.field('MCP client config', codeBlock(c.snippet)));
    if (c.steps && c.steps.length) {
      const ol = el('ol', 'st-mcp-steps');
      for (const step of c.steps) ol.appendChild(el('li', null, step));
      box.appendChild(S.field('Steps', ol));
    }
    if (c.prompt) {
      const actions = el('div', 'st-mcp-actions');
      actions.appendChild(copyButton('Copy setup prompt', c.prompt));
      box.appendChild(S.field(null, actions,
        'A prompt for a coding agent with these values filled in. Paste it into the agent you are connecting.'));
    }
    if (c.docs) box.appendChild(docsLink(c.docs, 'How this works (docs)'));
    return box;
  }

  function renderConnectBody(wrap, info) {
    wrap.innerHTML = '';
    const byId = {};
    for (const c of info.cases || []) byId[c.id] = c;

    const tabs = el('div', 'st-mcp-tabs');
    tabs.setAttribute('role', 'tablist');
    for (const [key, label] of CONNECT_TABS) {
      const tab = el('button', 'st-mcp-tab' + (key === connectTab ? ' active' : ''), label);
      tab.type = 'button';
      tab.setAttribute('role', 'tab');
      tab.setAttribute('aria-selected', key === connectTab ? 'true' : 'false');
      tab.onclick = () => { connectTab = key; renderConnectBody(wrap, info); };
      tabs.appendChild(tab);
    }
    wrap.appendChild(tabs);

    const ids = (CONNECT_TABS.find(([key]) => key === connectTab) || CONNECT_TABS[0])[2];
    for (const id of ids) if (byId[id]) wrap.appendChild(renderConnectCase(byId[id]));

    if (connectTab !== 'local') {
      const source = {
        setting: 'from the Public URL setting',
        seen: 'the address this page was reached at, through your proxy',
        tailscale: 'the address of the Tailscale switch above, which only your tailnet reaches',
        placeholder: 'a placeholder: set a public URL above',
      }[info.base_source] || '';
      wrap.appendChild(el('div', 'st-help', 'Base URL ' + info.base + ' is ' + source + '.'));
    }
  }

  function renderPublicURLField(body) {
    const row = el('div', 'st-sound-row');
    const input = el('input', 'st-input');
    input.type = 'url';
    input.placeholder = 'https://crow.example.ts.net';
    input.autocomplete = 'off';
    // A remote browser reached Crow through the proxy, so its own origin is
    // the likeliest answer until one is saved.
    input.value = S.cfg.publicURL || (!S.isLocal ? location.origin : '');
    const msg = el('div', 'st-perm-status', '');
    const save = el('button', 'action-btn', 'Save');
    save.type = 'button';
    save.onclick = async () => {
      const url = input.value.trim();
      if (!url) { msg.textContent = 'Enter an https URL, or use Clear.'; return; }
      save.disabled = true; msg.textContent = 'Saving…';
      try {
        const res = await rpc('mcp-public-url-set', { url });
        S.cfg.publicURL = res.public_url || null;
        S.render();
      } catch (e) { msg.textContent = 'Failed: ' + (e.message || e); save.disabled = false; }
    };
    row.appendChild(input); row.appendChild(save);
    if (S.cfg.publicURL) {
      const clear = el('button', 'action-btn', 'Clear');
      clear.type = 'button';
      clear.onclick = async () => {
        clear.disabled = true;
        try {
          await rpc('mcp-public-url-set', { clear: true });
          S.cfg.publicURL = null;
          S.render();
        } catch (e) { msg.textContent = 'Failed: ' + (e.message || e); clear.disabled = false; }
      };
      row.appendChild(clear);
    }
    body.appendChild(S.field('Public URL', row,
      'The https address your proxy (Tailscale serve or Funnel, ngrok, a port forward) serves Crow at, '
      + 'with no path. Remote clients and Claude connectors use it. With the Tailscale switch on you can leave it empty, '
      + 'except for Claude connectors. Applies immediately — no Save needed. '
      + 'Same as `crow mcp public-url set`.'));
    body.appendChild(msg);
  }

  function renderMCPConnect(body) {
    body.appendChild(S.group('Connect an MCP client'));
    const intro = el('div', 'st-perm-status',
      'Which address to use depends on where the client runs. A client on this machine that can '
      + 'launch a command needs no URL at all. `crow mcp connect` prints the same thing. ');
    intro.appendChild(docsLink(DOCS_URL));
    body.appendChild(intro);
    renderPublicURLField(body);

    const wrap = el('div', 'st-mcp-connect');
    body.appendChild(wrap);
    renderConnectBody(wrap, connectInfo || fallbackConnectInfo());
    if (!S.isLocal) return;
    rpc('mcp-connect-get').then((info) => {
      connectInfo = info;
      // Settings re-renders the whole tab on most actions; draw into this
      // render's container only while it is still on screen.
      if (wrap.isConnected) renderConnectBody(wrap, info);
    }).catch(() => { /* keep the fallback */ });
  }

  // The minted-token dialog: the token, plus the remote and local HTTP setup
  // filled in with it, since this is the only time it can be read.
  function mintedTokenBody(token) {
    const info = connectInfo || fallbackConnectInfo();
    const byId = {};
    for (const c of info.cases || []) byId[c.id] = c;
    const box = el('div', 'st-mcp-minted');
    box.appendChild(el('div', null, 'Copy this token now. It is shown once and cannot be recovered.'));
    box.appendChild(copyLine(token));
    const remote = byId.remote_token;
    const local = byId.local_http;
    if (remote) {
      box.appendChild(el('div', 'st-label', 'Remote MCP client config'));
      box.appendChild(codeBlock(fillToken(remote.snippet, token)));
    }
    const actions = el('div', 'st-mcp-actions');
    if (remote && remote.prompt) actions.appendChild(copyButton('Copy remote setup prompt', fillToken(remote.prompt, token)));
    if (local && local.prompt) actions.appendChild(copyButton('Copy local HTTP setup prompt', fillToken(local.prompt, token)));
    box.appendChild(actions);
    if (remote && (remote.missing || []).includes('public_url')) {
      box.appendChild(el('div', 'st-help',
        'No public URL is set, so the remote config says ' + BASE_PLACEHOLDER + '. Set one under Connect an MCP client.'));
    }
    return box;
  }

  // MCP bearer tokens (CROW-1004). Sits under Web access because it is the same
  // question — who may reach this daemon from off-box — answered for a different
  // client. Minting is local-only for the same reason the web password is: a remote
  // session must not be able to issue itself the credential that gates remote access.
  function renderMCPTokens(body) {
    S.cfg.mcpTokens = S.cfg.mcpTokens || [];
    body.appendChild(S.group('MCP access tokens'));
    body.appendChild(el('div', 'st-perm-status',
      'MCP for off-box clients at POST /mcp. Every scope reads except todos:write, which '
      + 'only adds Scratch items, sessions:status, which moves work sessions between active, paused '
      + 'and in review and retries a stuck auto-merge, sessions:prompt, which types into running agents (and on SDK sessions '
      + 'approves their tool calls one at a time), sessions:spawn, '
      + 'which starts new ones, and sessions:merge, which sets a session’s PR to Ship, Ask me or Hold: '
      + 'mint those three with `crow mcp token mint`, and they must expire. '
      + 'transcripts:read reads what session agents said and did '
      + '(it can include file contents), so the "all" presets leave it out; pick it by name. '
      + 'Local clients need no token — '
      + 'point them at `crow mcp serve` instead.'));

    // OAuth access tokens (CROW-1465) are listed through their grant below, not
    // one by one: they rotate hourly and revoking one alone would not stop the
    // refresh token minting the next.
    const minted = S.cfg.mcpTokens.filter((t) => !t.grantID);
    if (!minted.length) body.appendChild(el('div', 'st-empty', 'No MCP tokens.'));
    for (const token of minted) {
      const scopes = (token.scopes || []).join(', ') || 'no scopes';
      const expired = token.expiresAt && new Date(token.expiresAt) <= new Date();
      const expiry = token.expiresAt
        ? (expired ? 'EXPIRED ' : 'expires ') + new Date(token.expiresAt).toLocaleDateString()
        : 'never expires';
      const sub = scopes + ' · ' + expiry
        + (token.prefix ? ' · crow_mcp_' + token.prefix + '…' : '');

      const row = el('div', 'st-row');
      const main = el('div', 'st-row-main');
      main.appendChild(el('div', 'st-row-title', token.name || '(unnamed)'));
      main.appendChild(el('div', 'st-row-sub', sub));
      row.appendChild(main);
      if (S.isLocal) {
        const actions = el('div', 'st-row-actions');
        const del = S.iconBtn('trash', 'Revoke', 'danger');
        del.onclick = async () => {
          if (!await confirmModal(
            'Revoke “' + (token.name || 'this token') + '”? Any client using it stops working immediately.',
            { title: 'Revoke token', okLabel: 'Revoke', danger: true })) return;
          del.disabled = true;
          try {
            await S.postConfig('/config/mcp-tokens', { action: 'revoke', id: token.id });
            S.cfg.mcpTokens = S.cfg.mcpTokens.filter((t) => t.id !== token.id);
            S.render();
          } catch (e) { del.disabled = false; alertModal('Revoke failed: ' + (e.message || e)); }
        };
        actions.appendChild(del);
        row.appendChild(actions);
      }
      body.appendChild(row);
    }

    if (!S.isLocal) {
      body.appendChild(S.readonlyNote(
        'MCP tokens can only be minted or revoked from a local browser (on the machine '
        + 'running crowd) — never from a remote session, so a remote client can’t issue '
        + 'itself the credential that gates its own access.'));
      return;
    }

    const msg = el('div', 'st-perm-status', '');
    const nameInput = el('input', 'st-input');
    nameInput.placeholder = 'Name, e.g. grok-bot';

    const scopeSel = el('select', 'st-select');
    for (const [value, label] of [
      ['sessions:read board:read todos:read', 'all read scopes but transcripts:read'],
      ['sessions:read', 'sessions:read only'],
      ['board:read', 'board:read only'],
      ['todos:read', 'todos:read only'],
      ['todos:read todos:write', 'todos:read + todos:write (add Scratch items)'],
      ['sessions:read transcripts:read', 'sessions:read + transcripts:read (what agents are doing)'],
      ['sessions:read sessions:status', 'sessions:read + sessions:status (park, send to review, retry auto-merge)'],
      ['sessions:read board:read todos:read todos:write', 'all but transcripts:read, including todos:write'],
    ]) {
      const opt = el('option', null, label);
      opt.value = value;
      scopeSel.appendChild(opt);
    }

    // Seconds, not a duration string: the HTTP route takes `expiresInSeconds`, and
    // keeping the parsing on the CLI side means one grammar with one owner.
    const EXPIRIES = [
      ['Expires in 90 days', 7776000],
      ['Expires in 30 days', 2592000],
      ['Expires in 1 year', 31536000],
      ['Never expires', 0],
    ];
    const expirySel = el('select', 'st-select');
    for (const [label, value] of EXPIRIES) {
      const opt = el('option', null, label);
      opt.value = String(value);
      expirySel.appendChild(opt);
    }

    const mintBtn = el('button', 'action-btn', 'Mint token');
    mintBtn.type = 'button';
    mintBtn.onclick = async () => {
      const name = nameInput.value.trim();
      if (!name) { msg.textContent = 'Enter a name.'; return; }
      mintBtn.disabled = true; msg.textContent = 'Minting…';
      const scopes = scopeSel.value.split(' ');
      const seconds = Number(expirySel.value);
      const payload = { action: 'mint', name, scopes };
      if (seconds > 0) payload.expiresInSeconds = seconds;
      else payload.noExpiry = true;
      try {
        const result = await S.postConfig('/config/mcp-tokens', payload);
        // Shown once and never again — only a hash is stored, so there is no
        // "reveal" to come back to. Make that unmissable.
        // The only time the token is visible, so the dialog also offers it
        // filled into the setup prompts and snippet (CROW-1705).
        await alertModal(mintedTokenBody(result.token), { title: 'MCP token minted' });
        // Append locally rather than refetching: the shape here must match what
        // `get-config` sends (camelCase), which is what the list above renders.
        S.cfg.mcpTokens = S.cfg.mcpTokens.concat([{
          id: result.id,
          name: result.name,
          prefix: result.prefix,
          scopes,
          createdAt: new Date().toISOString(),
          expiresAt: seconds > 0
            ? new Date(Date.now() + seconds * 1000).toISOString()
            : null,
        }]);
        nameInput.value = '';
        msg.textContent = '';
        S.render();
      } catch (e) {
        msg.textContent = 'Failed: ' + (e.message || e);
        mintBtn.disabled = false;
      }
    };

    const row = el('div', 'st-sound-row');
    row.appendChild(nameInput);
    row.appendChild(scopeSel);
    row.appendChild(expirySel);
    row.appendChild(mintBtn);
    body.appendChild(S.field('New token', row, 'Shown once. Applies immediately — no Save needed.'));
    body.appendChild(msg);
  }

  // OAuth grants (CROW-1465): apps such as Claude's connectors (web, Desktop,
  // mobile) that the operator approved on the consent page with the web password.
  // Revoking one removes its refresh token and every access token issued under it.
  function renderMCPGrants(body) {
    const grants = S.cfg.mcpOAuthGrants || [];
    body.appendChild(S.group('Connected apps (OAuth)'));
    body.appendChild(el('div', 'st-perm-status',
      'Apps like Claude (web, Desktop, mobile) connect to /mcp with OAuth. Each one '
      + 'is approved on a consent page that asks for the web password, so a web '
      + 'password must be set first.'));
    if (!grants.length) body.appendChild(el('div', 'st-empty', 'No connected apps.'));
    for (const grant of grants) {
      const scopes = (grant.scopes || []).join(', ') || 'no scopes';
      let host = '';
      try { host = new URL((grant.redirectURIs || [])[0]).host; } catch (_) {}
      const connected = grant.createdAt ? 'connected ' + new Date(grant.createdAt).toLocaleDateString() : '';
      const sub = [scopes, host, connected].filter(Boolean).join(' · ');

      const row = el('div', 'st-row');
      const main = el('div', 'st-row-main');
      main.appendChild(el('div', 'st-row-title', grant.clientName || '(unnamed app)'));
      main.appendChild(el('div', 'st-row-sub', sub));
      row.appendChild(main);
      if (S.isLocal) {
        const actions = el('div', 'st-row-actions');
        const del = S.iconBtn('trash', 'Revoke', 'danger');
        del.onclick = async () => {
          if (!await confirmModal(
            'Disconnect “' + (grant.clientName || 'this app') + '”? It loses access immediately '
            + 'and has to be approved again to reconnect.',
            { title: 'Disconnect app', okLabel: 'Disconnect', danger: true })) return;
          del.disabled = true;
          try {
            await S.postConfig('/config/mcp-tokens', { action: 'revoke', id: grant.id });
            S.cfg.mcpOAuthGrants = grants.filter((g) => g.id !== grant.id);
            S.cfg.mcpTokens = (S.cfg.mcpTokens || []).filter((t) => t.grantID !== grant.id);
            S.render();
          } catch (e) { del.disabled = false; alertModal('Disconnect failed: ' + (e.message || e)); }
        };
        actions.appendChild(del);
        row.appendChild(actions);
      }
      body.appendChild(row);
    }
  }

  T.webaccess = renderWebAccess;
})();
