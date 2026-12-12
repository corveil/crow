'use strict';
// Crow web UI — the SDK session view's `/` menu (crow#1684). Typing `/` at the
// very start of the composer opens a filtered list of the session's skills,
// slash commands and built-ins: ↑/↓ move, Enter or Tab picks, Esc closes, and
// a click or a tap picks. Picking only puts `/name ` in the box. The message
// still goes through `send` like any other, and Claude Code expands the
// command in the runner. Checked live on Claude Code 2.1.341 with Agent SDK
// 0.3.332: a project skill and a project command ran with their arguments,
// and `/compact` compacted.
//
// The list is crowd's `list-chat-commands` for the session, the RPC the Chat
// view reads, so both views list the same skills and commands for the same
// folder, and a review lists only the operator's own. Of its built-ins, the
// menu keeps the ones the SDK runtime runs (AGENT_SLASH_SDK_BUILTINS).
//
// It is this view's own copy and calls none of chat.js's functions (ADR 0035).
// agent-composer.js mounts it and tells it when a session opens or closes and
// when the composer redraws.

const AGENT_SLASH_LIMIT = 50;
// A failed read waits this long before the next try, so typing can't turn
// into a request loop.
const AGENT_SLASH_RETRY_MS = 30000;
// The built-ins of crowd's catalog that the SDK runtime runs. Each is in the
// `slash_commands` the SDK's init reports, and each was sent through the
// runner (Claude Code 2.1.341): /compact compacts, /context replies with the
// usage table, /clear starts a new conversation. A built-in the catalog adds
// later stays out of this view until it is checked here.
const AGENT_SLASH_SDK_BUILTINS = new Set(['compact', 'context', 'clear']);

// The open session's list: { sessionId, commands, loading, failedAt,
// supported }. Null while the view is closed. Read once per opening, like
// the Chat view's.
let agentSlashState = null;
// What the open menu shows, and which row is active.
let agentSlashItems = [];
let agentSlashIndex = 0;

// ---------------------------------------------------------------------------
// The view's lifecycle (agent-composer.js calls these)
// ---------------------------------------------------------------------------

function agentSlashOpenSession(sessionId) {
  agentSlashClose();
  agentSlashState = { sessionId, commands: null, loading: false, failedAt: 0, supported: true };
}

function agentSlashCloseSession() {
  agentSlashClose();
  agentSlashState = null;
}

// The composer redrew (a send emptied the box, a request took it over, a
// subagent's thread opened): a menu that no longer fits closes.
function agentSlashSync() {
  if (!agentSlashMenuOpen()) return;
  const input = document.getElementById('agent-input');
  if (!input || !agentSlashAllowed() || agentSlashQuery(input) == null) agentSlashClose();
}

// ---------------------------------------------------------------------------
// When the menu applies
// ---------------------------------------------------------------------------

// The `/token` being typed, when the caret is still inside it; else null.
// Only the first token of the message: Claude Code expands one command per
// message, at its start.
function agentSlashQuery(input) {
  const v = input.value;
  if (typeof v !== 'string' || !v.startsWith('/')) return null;
  const caret = input.selectionStart == null ? v.length : input.selectionStart;
  const head = v.slice(0, caret);
  if (/\s/.test(head)) return null;
  return head.slice(1);
}

// The composer holds a message: not an approval's feedback or a question's
// answer (agent-requests.js), and not a subagent's read-only thread.
function agentSlashAllowed() {
  const view = typeof agentView !== 'undefined' ? agentView : null;
  const state = agentSlashState;
  if (!view || !state || view.sessionId !== state.sessionId || !state.supported) return false;
  if (typeof agentThreadShown === 'function' && agentThreadShown()) return false;
  const mode = typeof agentComposerState === 'function' ? agentComposerState(view).mode : 'message';
  return mode === 'message';
}

// ---------------------------------------------------------------------------
// The list
// ---------------------------------------------------------------------------

// Crowd's catalog, less the built-ins this runtime doesn't run.
function agentSlashCommandsForSdk(commands) {
  return (Array.isArray(commands) ? commands : []).filter((c) => c && typeof c.name === 'string' && c.name
    && (c.kind !== 'builtin' || AGENT_SLASH_SDK_BUILTINS.has(c.name)));
}

async function agentSlashLoad(state) {
  if (state.commands || state.loading || !state.supported) return;
  if (state.failedAt && Date.now() - state.failedAt < AGENT_SLASH_RETRY_MS) return;
  state.loading = true;
  try {
    const res = await rpc('list-chat-commands', { session_id: state.sessionId });
    if (res && res.supported && Array.isArray(res.commands)) {
      state.commands = agentSlashCommandsForSdk(res.commands);
    } else {
      // Not a Claude session (or a crowd that says so): no menu.
      state.supported = false;
      state.commands = [];
    }
    state.failedAt = 0;
  } catch (_) {
    // The menu stays closed; the next `/` after the wait tries again.
    state.commands = null;
    state.failedAt = Date.now();
  } finally {
    state.loading = false;
  }
  if (agentSlashState === state) agentSlashUpdate();
}

// Prefix matches first, then the rest of the names that hold it, then the
// descriptions that do.
function agentSlashFilter(commands, query) {
  const q = (query || '').toLowerCase();
  if (!q) return commands.slice(0, AGENT_SLASH_LIMIT);
  const prefix = [], inName = [], inDesc = [];
  for (const c of commands) {
    const n = c.name.toLowerCase();
    if (n.startsWith(q)) prefix.push(c);
    else if (n.includes(q)) inName.push(c);
    else if ((c.description || '').toLowerCase().includes(q)) inDesc.push(c);
  }
  return prefix.concat(inName, inDesc).slice(0, AGENT_SLASH_LIMIT);
}

// ---------------------------------------------------------------------------
// The menu
// ---------------------------------------------------------------------------

// Open, narrow or close the menu for what the composer holds now. It opens
// only once the list is read: while it loads, or when it couldn't be read,
// nothing shows.
function agentSlashUpdate() {
  const input = document.getElementById('agent-input');
  const state = agentSlashState;
  if (!input || !state || !agentSlashAllowed()) { agentSlashClose(); return; }
  const query = agentSlashQuery(input);
  if (query == null) { agentSlashClose(); return; }
  if (!state.commands) {
    agentSlashClose();
    agentSlashLoad(state);
    return;
  }
  if (!state.commands.length) { agentSlashClose(); return; }
  const items = agentSlashFilter(state.commands, query);
  const prevName = agentSlashItems[agentSlashIndex] && agentSlashItems[agentSlashIndex].name;
  agentSlashItems = items;
  const keep = items.findIndex((c) => c.name === prevName);
  agentSlashIndex = keep >= 0 ? keep : 0;
  agentSlashRender();
}

function agentSlashKindLabel(c) {
  if (c.kind === 'builtin') return 'built-in';
  return (c.scope ? c.scope + ' ' : '') + (c.kind || '');
}

function agentSlashRender() {
  const menu = document.getElementById('agent-slash-menu');
  const input = document.getElementById('agent-input');
  if (!menu) return;
  menu.textContent = '';
  if (!agentSlashItems.length) menu.appendChild(el('div', 'agent-slash-empty', 'No matching skills or commands'));
  agentSlashItems.forEach((c, i) => {
    const active = i === agentSlashIndex;
    const opt = el('div', 'agent-slash-item' + (active ? ' active' : ''));
    opt.id = 'agent-slash-opt-' + i;
    opt.dataset.name = c.name;
    opt.setAttribute('role', 'option');
    opt.setAttribute('aria-selected', active ? 'true' : 'false');
    const top = el('div', 'agent-slash-top');
    top.appendChild(el('span', 'agent-slash-name', '/' + c.name));
    top.appendChild(el('span', 'agent-slash-kind', agentSlashKindLabel(c)));
    opt.appendChild(top);
    if (c.description) opt.appendChild(el('div', 'agent-slash-desc', c.description));
    // Holding the press keeps the box focused, and a phone's keyboard up,
    // through the tap.
    opt.addEventListener('pointerdown', (e) => e.preventDefault());
    opt.addEventListener('mousedown', (e) => e.preventDefault());
    opt.addEventListener('click', (e) => {
      e.preventDefault();
      agentSlashIndex = i;
      agentSlashPick();
    });
    menu.appendChild(opt);
  });
  menu.hidden = false;
  if (input) {
    input.setAttribute('aria-expanded', 'true');
    if (agentSlashItems.length) input.setAttribute('aria-activedescendant', 'agent-slash-opt-' + agentSlashIndex);
    else input.removeAttribute('aria-activedescendant');
  }
  const activeNode = menu.querySelector('.agent-slash-item.active');
  if (activeNode && typeof activeNode.scrollIntoView === 'function') activeNode.scrollIntoView({ block: 'nearest' });
}

function agentSlashClose() {
  agentSlashItems = [];
  agentSlashIndex = 0;
  const menu = document.getElementById('agent-slash-menu');
  const input = document.getElementById('agent-input');
  if (menu && !menu.hidden) { menu.hidden = true; menu.textContent = ''; }
  if (input) { input.setAttribute('aria-expanded', 'false'); input.removeAttribute('aria-activedescendant'); }
}

function agentSlashMenuOpen() {
  const menu = document.getElementById('agent-slash-menu');
  return !!(menu && !menu.hidden);
}

// The menu's keys, while it is open. Returns true when the key was its own.
function agentSlashKeydown(e) {
  if (!agentSlashMenuOpen() || e.isComposing) return false;
  if (e.key === 'Escape') { agentSlashClose(); return true; }
  if (!agentSlashItems.length) return false;
  if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
    if (e.altKey || e.metaKey || e.ctrlKey || e.shiftKey) return false;
    const n = agentSlashItems.length;
    agentSlashIndex = (agentSlashIndex + (e.key === 'ArrowDown' ? 1 : n - 1)) % n;
    agentSlashRender();
    return true;
  }
  // ⌘/Ctrl+Enter still queues what is typed (agent-composer.js), and
  // Shift+Enter is still a newline.
  if ((e.key === 'Enter' && !e.shiftKey && !e.metaKey && !e.ctrlKey && !e.altKey) || e.key === 'Tab') {
    agentSlashPick();
    return true;
  }
  return false;
}

// Replace the leading `/token` with `/name `, keeping anything typed after it.
function agentSlashPick() {
  const input = document.getElementById('agent-input');
  const item = agentSlashItems[agentSlashIndex];
  if (!input || !item) return;
  const v = input.value;
  const m = v.match(/^\/\S*/);
  const rest = m ? v.slice(m[0].length).replace(/^\s+/, '') : v;
  const head = '/' + item.name + ' ';
  input.value = head + rest;
  try { input.setSelectionRange(head.length, head.length); } catch (_) { /* not focusable yet */ }
  agentSlashClose();
  // The box's own input handlers keep the draft, its height and Send's state.
  input.dispatchEvent(new Event('input', { bubbles: true }));
  try { input.focus({ preventScroll: true }); } catch (_) { input.focus(); }
}

// ---------------------------------------------------------------------------
// The DOM (agent-composer.js agentComposerMount calls this once)
// ---------------------------------------------------------------------------

function agentSlashMount(composer, input) {
  const menu = el('div', 'agent-slash-menu');
  menu.id = 'agent-slash-menu';
  menu.setAttribute('role', 'listbox');
  menu.setAttribute('aria-label', 'Skills and commands');
  menu.hidden = true;
  composer.insertBefore(menu, composer.firstChild);
  input.setAttribute('aria-controls', 'agent-slash-menu');
  input.setAttribute('aria-autocomplete', 'list');
  input.setAttribute('aria-expanded', 'false');

  // Caught on the composer, before the box's own handlers: with the menu open,
  // Enter picks instead of sending (agent-view.js) and Esc closes only it.
  composer.addEventListener('keydown', (e) => {
    if (e.target !== input) return;
    if (!agentSlashKeydown(e)) return;
    e.preventDefault();
    e.stopPropagation();
  }, true);
  input.addEventListener('input', () => agentSlashUpdate());
  // The caret moved into or out of the `/token`.
  input.addEventListener('click', () => agentSlashUpdate());
  input.addEventListener('keyup', (e) => {
    if (['ArrowLeft', 'ArrowRight', 'Home', 'End'].includes(e.key)) agentSlashUpdate();
  });
  input.addEventListener('blur', () => { setTimeout(() => { if (document.activeElement !== input) agentSlashClose(); }, 150); });
}
