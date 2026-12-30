'use strict';
// Crow web UI — the SDK session view's model switcher: a button beside Send
// that names the model and effort ("Opus 5.6 Medium"), and the menu it opens.
//
//   - A rail: your starred models, then the agents this machine has, then
//     Settings. The session's own agent lists its models. Another agent has
//     no list: moving to it is a handoff to a terminal, which its tab says and
//     asks for with a button of its own.
//   - The models, with a search box. The first nine shown have ⌘/Ctrl+1…9
//     while the menu is open (a browser tab may keep those keys to itself;
//     the app doesn't). A star keeps a model in the first tab, per browser.
//   - Reasoning: the effort levels of the model the session runs on.
//   - Below: Ultracode, where Claude Code reports it, and the permission mode.
//
// A pick applies at once and the menu stays open, so model and effort can be
// changed together and crowd's note on a change is seen. On a phone it is a
// bottom sheet. agent-composer.js mounts it, holds the options and the open
// state, and makes the changes.

// Models listed before "Show more".
const AGENT_MODELS_SHOWN = 7;
const AGENT_MODEL_STARS_KEY = 'crow.agent.modelStars';
const AGENT_PICKER_NAMES = {
  'claude-code': 'Claude', codex: 'Codex', cursor: 'Cursor', opencode: 'OpenCode', antigravity: 'Antigravity',
  grok: 'Grok', muse: 'Muse',
};
const AGENT_PICKER_GLYPHS = {
  star: '<path fill="currentColor" d="M12 2.6l2.9 5.9 6.5.9-4.7 4.6 1.1 6.4-5.8-3-5.8 3 1.1-6.4L2.6 9.4l6.5-.9z"/>',
  starLine: '<path fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round" d="M12 3.6l2.6 5.3 5.8.8-4.2 4.1 1 5.8-5.2-2.7-5.2 2.7 1-5.8-4.2-4.1 5.8-.8z"/>',
  plus: '<path fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" d="M12 4.5v15M4.5 12h15"/>',
  check: '<path fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" d="M5 12.5l4.5 4.5L19 7.5"/>',
  search: '<g fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><circle cx="10.5" cy="10.5" r="6.5"/><path d="M15.5 15.5L20.5 20.5"/></g>',
  shield: '<path fill="none" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round" d="M12 3l7.5 2.8v5.4c0 4.6-3 8-7.5 9.8-4.5-1.8-7.5-5.2-7.5-9.8V5.8z"/>',
  flow: '<g fill="none" stroke="currentColor" stroke-width="1.6"><rect x="3.5" y="3.5" width="7" height="7" rx="1.5"/><rect x="13.5" y="13.5" width="7" height="7" rx="1.5"/><path d="M7 10.5V17h6.5"/></g>',
  'claude-code': '<g stroke="currentColor" stroke-width="1.9" stroke-linecap="round">'
    + Array.from({ length: 12 }, (_, i) => '<path d="M12 9.5V' + (i % 2 ? 3.6 : 2.2) + '" transform="rotate(' + (i * 30 + 8) + ' 12 12)"/>').join('') + '</g>',
  codex: '<g fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round" stroke-linecap="round">'
    + Array.from({ length: 6 }, (_, i) => '<path d="M8.7 10.1V6a3.7 3.7 0 0 1 6.7-2.2" transform="rotate(' + (i * 60) + ' 12 12)"/>').join('') + '</g>',
};

// The agents this machine has (`list-agents`), read when the menu opens.
let agentPickerAgents = [];

function agentPickerIcon(name, cls) {
  const span = el('span', 'agent-model-icon' + (cls ? ' ' + cls : ''));
  span.setAttribute('aria-hidden', 'true');
  if (AGENT_PICKER_GLYPHS[name]) {
    span.innerHTML = '<svg viewBox="0 0 24 24">' + AGENT_PICKER_GLYPHS[name] + '</svg>';
    if (name === 'claude-code') span.classList.add('is-claude');
  } else {
    span.classList.add('is-letter');
    span.textContent = (AGENT_PICKER_NAMES[name] || name || '?').charAt(0).toUpperCase();
  }
  return span;
}

function agentPickerName(kind) {
  const row = agentPickerAgents.find((a) => a.kind === kind);
  return AGENT_PICKER_NAMES[kind] || (row && row.name) || kind;
}

function agentPickerKind(sessionId) {
  return agentComposerRow(sessionId).agent_kind || 'claude-code';
}

// { <agent kind>: [model value] }, in this browser.
function agentModelStars() {
  try {
    const v = JSON.parse(localStorage.getItem(AGENT_MODEL_STARS_KEY) || 'null');
    if (v && typeof v === 'object' && !Array.isArray(v)) return v;
  } catch (_) { /* unreadable: none */ }
  return {};
}

function agentModelStarred(kind) {
  const own = agentModelStars()[kind];
  return Array.isArray(own) ? own : [];
}

function agentModelToggleStar(kind, value) {
  const all = agentModelStars();
  const own = agentModelStarred(kind);
  all[kind] = own.includes(value) ? own.filter((v) => v !== value) : own.concat([value]);
  try { localStorage.setItem(AGENT_MODEL_STARS_KEY, JSON.stringify(all)); } catch (_) { /* private mode */ }
}

// ---------------------------------------------------------------------------
// What it lists
// ---------------------------------------------------------------------------

// Every model as a row: { value, label, title, selected }. '' and `default`
// are both the agent's default, which the row names when crowd knows it.
function agentModelRows(o) {
  const models = Array.isArray(o.models) ? o.models : [];
  const isDefault = agentComposerModelIsDefault(o);
  const name = agentComposerModelName(o);
  const defaultLabel = isDefault && name ? 'Default (' + name + ')' : '';
  if (!models.length) {
    return [{ value: o.model || '', label: defaultLabel || o.model_display_name || o.model || 'Default model', selected: true }];
  }
  const ownDefault = models.some((m) => m.value === 'default');
  const current = agentComposerModelInfo(o, o.model);
  const chosen = isDefault ? (ownDefault ? 'default' : '') : (current ? current.value : (o.model || ''));
  const rows = [];
  if (!ownDefault) rows.push({ value: '', label: defaultLabel || 'Default model' });
  if (o.model && !isDefault && !current) rows.push({ value: o.model, label: o.model_display_name || o.model });
  const full = (m) => {
    const claude = agentComposerClaudeName(m.resolved_model || m.value);
    return claude ? 'Claude ' + claude : m.display_name || m.value;
  };
  const names = models.filter((m) => m.value !== 'default').map(full);
  for (const m of models) {
    const own = m.value === 'default';
    const label = own ? defaultLabel || m.display_name || m.value : full(m);
    // The default row describes Claude Code's own default, which the
    // operator's settings may replace with another model.
    const title = own && defaultLabel && m.resolved_model !== o.model ? '' : m.description || '';
    // Two rows that resolve to one model keep the names that tell them apart.
    const twin = !own && names.filter((n) => n === label).length > 1;
    rows.push({ value: m.value, label: twin ? m.display_name || m.value : label, title, search: m.display_name });
  }
  for (const r of rows) r.selected = r.value === chosen;
  return rows;
}

// The rows on screen: the tab's, the search's, and past the first few only
// once asked for. The model in use always shows.
function agentModelShownRows(state, o) {
  const ui = state.picker;
  let rows = agentModelRows(o);
  if (ui.tab === 'star') {
    const starred = agentModelStarred(agentPickerKind(state.sessionId));
    rows = rows.filter((r) => starred.includes(r.value));
  }
  const words = ui.query.toLowerCase().split(/\s+/).filter(Boolean);
  if (words.length) {
    rows = rows.filter((r) => {
      const text = [r.label, r.value, r.search].join(' ').toLowerCase();
      return words.every((w) => text.includes(w));
    });
    return { rows, more: 0 };
  }
  if (ui.expanded || rows.length <= AGENT_MODELS_SHOWN + 1) return { rows, more: 0 };
  const shown = rows.filter((r, i) => i < AGENT_MODELS_SHOWN || r.selected);
  return { rows: shown, more: rows.length - shown.length };
}

// "Opus 5.6 Medium": the model and the effort, as far as crowd can say.
function agentModelButtonLabel(o) {
  const row = agentModelRows(o).find((r) => r.selected);
  const model = agentComposerModelName(o) || (row && row.label) || 'Default model';
  return { model, effort: o.effort ? AGENT_EFFORT_LABELS[o.effort] || o.effort : '' };
}

// ---------------------------------------------------------------------------
// Opening and closing
// ---------------------------------------------------------------------------

function agentModelPickerOpened(state) {
  state.picker = { tab: agentPickerKind(state.sessionId), query: '', expanded: false };
  rpc('list-agents').then((r) => {
    agentPickerAgents = (r && r.agents) || [];
    if (agentComposerOpenState === state) agentComposerRender();
  }, () => { /* the rail keeps the session's own agent */ });
}

// The search box takes the keys, but a phone's keyboard would cover the sheet.
function agentModelPickerFocus() {
  if (agentCoarsePointer()) return;
  const search = document.getElementById('agent-model-search');
  if (search) search.focus({ preventScroll: true });
}

function agentModelPickerClose(refocus) {
  const state = agentComposerOpenState;
  if (!state || !state.sheetOpen) return;
  agentComposerToggleSheet(false);
  const back = refocus && document.getElementById('agent-options');
  if (back) back.focus({ preventScroll: true });
}

function agentModelPick(row) {
  if (row && !row.selected) agentComposerSetOption({ model: row.value || 'default' });
}

function agentModelPickerKey(e) {
  const state = agentComposerOpenState;
  if (!state || !state.sheetOpen || e.isComposing) return;
  const box = document.getElementById('agent-pickers');
  const take = () => { e.preventDefault(); e.stopPropagation(); };
  if (e.key === 'Escape') { take(); agentModelPickerClose(true); return; }
  const o = agentComposerFor(state.sessionId).options;
  const digit = /^Digit([1-9])$/.exec(e.code || '');
  if (digit && !e.altKey && !e.shiftKey && (agentComposerIsMac() ? e.metaKey && !e.ctrlKey : e.ctrlKey && !e.metaKey)) {
    const item = box.querySelectorAll('.agent-model-row')[digit[1] - 1];
    if (item) { take(); item.click(); }
    return;
  }
  const inSearch = e.target.id === 'agent-model-search';
  if (e.key === 'Enter' && inSearch) {
    // Never the message's Enter: this box sits in the composer's form.
    take();
    if (o && state.picker.query.trim()) agentModelPick(agentModelShownRows(state, o).rows[0]);
    return;
  }
  if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
  const column = inSearch ? box.querySelector('.agent-model-list') : e.target.closest('.agent-model-list, .agent-effort-list, .agent-model-rail');
  const items = column ? [...column.querySelectorAll('.agent-model-row, .agent-effort-row, .agent-model-tab')].filter((n) => !n.disabled) : [];
  if (!items.length) return;
  take();
  const at = items.indexOf(document.activeElement.closest('button'));
  const next = at + (e.key === 'ArrowDown' ? 1 : -1);
  if (next < 0 && column.classList.contains('agent-model-list')) document.getElementById('agent-model-search').focus();
  else items[Math.max(0, Math.min(items.length - 1, next))].focus();
}

// ---------------------------------------------------------------------------
// The DOM
// ---------------------------------------------------------------------------

function agentModelPickerMount(form, send) {
  const button = el('button', 'agent-composer-btn agent-options');
  button.type = 'button';
  button.id = 'agent-options';
  button.hidden = true;
  button.setAttribute('aria-haspopup', 'dialog');
  button.setAttribute('aria-expanded', 'false');
  button.setAttribute('aria-controls', 'agent-pickers');
  button.onclick = () => agentComposerToggleSheet();
  const box = el('div', 'agent-pickers');
  box.id = 'agent-pickers';
  box.hidden = true;
  box.setAttribute('role', 'dialog');
  box.setAttribute('aria-label', 'Model, effort and permission mode');
  box.addEventListener('keydown', agentModelPickerKey);
  form.insertBefore(button, send);
  form.appendChild(box);
  document.addEventListener('pointerdown', (e) => {
    if (!box.hidden && !box.contains(e.target) && !button.contains(e.target)) agentModelPickerClose(false);
  }, true);
}

function agentModelPickerRender(state) {
  const box = document.getElementById('agent-pickers');
  const button = document.getElementById('agent-options');
  if (!box || !button) return;
  const held = agentComposerFor(state.sessionId);
  const o = held.options;
  const kind = agentPickerKind(state.sessionId);
  const open = !!(state.sheetOpen && o);
  const sig = JSON.stringify([o, held.optionsNote, open, kind, open && [state.picker, agentPickerAgents, agentModelStarred(kind)]]);
  if (state.sigs.pickers === sig) return;
  state.sigs.pickers = sig;
  const root = document.getElementById('agent-view');
  if (root) root.classList.toggle('agent-sheet-open', open);

  button.hidden = !o;
  button.setAttribute('aria-expanded', open ? 'true' : 'false');
  if (o) {
    const { model, effort } = agentModelButtonLabel(o);
    button.textContent = '';
    button.appendChild(agentPickerIcon(kind));
    const text = el('span', 'agent-options-text', model);
    if (effort) text.appendChild(el('span', 'agent-options-effort', ' ' + effort));
    button.appendChild(text);
    const says = model + (effort ? ', ' + effort + ' effort' : '');
    button.title = says;
    button.setAttribute('aria-label', 'Model: ' + says);
  }

  // Rebuilt in place: what had the focus, and where the list was, stay.
  const active = box.contains(document.activeElement) ? document.activeElement : null;
  const focused = active && active.dataset.fk;
  const caret = active && active.id === 'agent-model-search' ? active.selectionStart : null;
  const list = box.querySelector('.agent-model-list');
  const scroll = list ? list.scrollTop : 0;
  box.textContent = '';
  box.hidden = !open;
  if (!open) return;

  const head = el('div', 'agent-sheet-head');
  head.appendChild(el('span', 'agent-sheet-title', 'Model'));
  const done = agentPickerButton('agent-sheet-done', 'done', () => agentComposerToggleSheet(false));
  done.textContent = 'Done';
  head.appendChild(done);
  box.appendChild(head);

  const main = el('div', 'agent-model-main');
  main.appendChild(agentModelRail(state, kind));
  if (state.picker.tab === 'star' || state.picker.tab === kind) {
    main.appendChild(agentModelColumn(state, o));
    main.appendChild(agentEffortColumn(o));
  } else {
    main.appendChild(agentHandoffPane(state, kind));
  }
  box.appendChild(main);
  if (held.optionsNote) {
    const note = el('div', 'agent-picker-note', held.optionsNote);
    note.setAttribute('role', 'status');
    box.appendChild(note);
  }
  box.appendChild(agentPickerFoot(o));

  const now = box.querySelector('.agent-model-list');
  if (now) now.scrollTop = scroll;
  if (focused) {
    const again = [...box.querySelectorAll('[data-fk]')].find((n) => n.dataset.fk === focused);
    const to = again || document.getElementById('agent-model-search');
    if (to) to.focus({ preventScroll: true });
    if (again && caret != null) again.setSelectionRange(caret, caret);
  }
}

// `fk` names the control across a rebuild, so it keeps the focus.
function agentPickerButton(cls, fk, onclick) {
  const b = el('button', cls);
  b.type = 'button';
  b.dataset.fk = fk;
  b.onclick = onclick;
  return b;
}

function agentModelRail(state, kind) {
  const rail = el('div', 'agent-model-rail');
  rail.setAttribute('role', 'group');
  rail.setAttribute('aria-label', 'Agents');
  const tab = (key, icon, label, off) => {
    const b = agentPickerButton('agent-model-tab', 'tab:' + key, () => {
      state.picker = { tab: key, query: '', expanded: false };
      agentComposerRender();
    });
    b.appendChild(agentPickerIcon(icon));
    b.dataset.tip = label;
    b.setAttribute('aria-label', label);
    b.setAttribute('aria-pressed', state.picker.tab === key ? 'true' : 'false');
    if (key === kind) b.classList.add('in-use');
    b.disabled = !!off;
    rail.appendChild(b);
  };
  tab('star', 'star', 'Starred models');
  tab(kind, kind, agentPickerName(kind));
  // The primary Manager's agent is picked in Settings, never handed off.
  const fixed = !!agentComposerRow(state.sessionId).is_primary_manager;
  for (const a of fixed ? [] : agentPickerAgents) {
    if (!a.kind || a.kind === kind) continue;
    const off = a.available === false;
    tab(a.kind, a.kind, agentPickerName(a.kind) + (off ? ' (not installed)' : ''), off);
  }
  const add = agentPickerButton('agent-model-tab agent-model-add', 'add', () => {
    agentModelPickerClose(false);
    if (window.openSettings) window.openSettings('integrations');
  });
  add.appendChild(agentPickerIcon('plus'));
  add.dataset.tip = 'Set up agents';
  add.setAttribute('aria-label', 'Set up agents in Settings');
  rail.appendChild(add);
  return rail;
}

function agentModelColumn(state, o) {
  const column = el('div', 'agent-model-column');
  const field = el('label', 'agent-model-search');
  field.appendChild(agentPickerIcon('search'));
  const search = document.createElement('input');
  search.id = 'agent-model-search';
  search.type = 'text';
  search.placeholder = 'Search models…';
  search.setAttribute('aria-label', 'Search models');
  search.autocomplete = 'off';
  search.spellcheck = false;
  search.value = state.picker.query;
  search.dataset.fk = 'search';
  field.appendChild(search);
  column.appendChild(field);
  const list = el('div', 'agent-model-list');
  list.setAttribute('role', 'group');
  list.setAttribute('aria-label', 'Models');
  column.appendChild(list);
  // Only the list follows the typing: the box keeps its caret and its input method.
  search.oninput = () => { state.picker.query = search.value; agentModelFillList(list, state, o); };
  agentModelFillList(list, state, o);
  return column;
}

function agentModelFillList(list, state, o) {
  const kind = agentPickerKind(state.sessionId);
  const starred = agentModelStarred(kind);
  const { rows, more } = agentModelShownRows(state, o);
  const fixed = !(Array.isArray(o.models) && o.models.length);
  const key = agentComposerIsMac() ? '⌘' : 'Ctrl ';
  list.textContent = '';
  rows.forEach((row, i) => {
    const line = el('div', 'agent-model-item');
    const pick = agentPickerButton('agent-model-row', 'model:' + row.value, () => agentModelPick(row));
    pick.dataset.value = row.value;
    pick.setAttribute('aria-pressed', row.selected ? 'true' : 'false');
    pick.disabled = fixed;
    if (row.title) pick.title = row.title;
    pick.appendChild(agentPickerIcon(kind));
    pick.appendChild(el('span', 'agent-model-name', row.label));
    if (row.selected) pick.appendChild(agentPickerIcon('check', 'agent-model-check'));
    if (i < 9 && !fixed) pick.appendChild(el('kbd', 'agent-model-key', key + (i + 1)));
    line.appendChild(pick);
    if (!fixed) {
      const on = starred.includes(row.value);
      const star = agentPickerButton('agent-model-star', 'star:' + row.value, () => {
        agentModelToggleStar(kind, row.value);
        agentComposerRender();
      });
      star.appendChild(agentPickerIcon(on ? 'star' : 'starLine'));
      star.setAttribute('aria-pressed', on ? 'true' : 'false');
      star.setAttribute('aria-label', 'Star ' + row.label);
      line.appendChild(star);
    }
    list.appendChild(line);
  });
  if (!rows.length) {
    list.appendChild(el('div', 'agent-model-empty', state.picker.query.trim() ? 'No models match.'
      : 'Star a model to keep it here.'));
  }
  if (more) {
    const show = agentPickerButton('agent-model-more', 'more', () => { state.picker.expanded = true; agentComposerRender(); });
    show.textContent = 'Show more';
    list.appendChild(show);
  }
}

function agentEffortColumn(o) {
  const column = el('div', 'agent-effort-column');
  const head = el('div', 'agent-effort-head');
  head.appendChild(el('span', null, 'Reasoning'));
  head.appendChild(el('span', 'agent-effort-model', agentComposerModelName(o)));
  column.appendChild(head);
  const levels = Array.isArray(o.effort_levels) ? o.effort_levels : [];
  if (!levels.length) {
    column.appendChild(el('div', 'agent-model-empty', 'This model has no levels to pick.'));
    return column;
  }
  const list = el('div', 'agent-effort-list');
  list.setAttribute('role', 'group');
  list.setAttribute('aria-label', 'Reasoning');
  const isDefault = agentComposerEffortIsDefault(o);
  const row = (value, label, selected) => {
    const b = agentPickerButton('agent-effort-row', 'effort:' + value, () => {
      if (!selected) agentComposerSetOption({ effort: value || 'default' });
    });
    b.dataset.value = value;
    b.setAttribute('aria-pressed', selected ? 'true' : 'false');
    b.appendChild(el('span', null, label));
    if (selected) b.appendChild(agentPickerIcon('check', 'agent-model-check'));
    list.appendChild(b);
  };
  // Default is the model's own level, named when crowd knows it.
  row('', isDefault && o.effort ? 'Default (' + (AGENT_EFFORT_LABELS[o.effort] || o.effort) + ')' : 'Default', isDefault);
  for (const level of levels) row(level, AGENT_EFFORT_LABELS[level] || level, !isDefault && level === o.effort);
  column.appendChild(list);
  return column;
}

function agentHandoffPane(state, kind) {
  const target = state.picker.tab;
  const name = agentPickerName(target);
  const pane = el('div', 'agent-handoff-pane');
  pane.appendChild(el('div', 'agent-handoff-title', 'Hand off to ' + name));
  pane.appendChild(el('p', null, name + ' takes over this session’s branch and files in a terminal, with a short brief. '
    + 'It doesn’t get this conversation, and it picks its own model. ' + agentPickerName(kind) + ' stops.'));
  const go = agentPickerButton('agent-handoff-go', 'handoff', async () => {
    go.disabled = true;
    go.textContent = 'Handing off…';
    await handoffAgent(state.sessionId, target);
    if (agentComposerOpenState === state) agentModelPickerClose(false);
  });
  go.textContent = 'Hand off to ' + name;
  pane.appendChild(go);
  return pane;
}

function agentPickerFoot(o) {
  const foot = el('div', 'agent-picker-foot');
  if (typeof o.ultracode === 'boolean') {
    const ultra = agentPickerButton('agent-ultracode', 'ultracode', () => agentComposerSetOption({ ultracode: !o.ultracode }));
    ultra.id = 'agent-ultracode';
    ultra.appendChild(agentPickerIcon('flow'));
    ultra.appendChild(el('span', null, 'Ultracode'));
    ultra.title = 'Claude Code runs work through many agents at once. Uses many more tokens. Off again when the agent’s process restarts.';
    ultra.setAttribute('aria-pressed', o.ultracode ? 'true' : 'false');
    foot.appendChild(ultra);
  }
  // The permission modes crowd offers, and the one in effect.
  const modes = Array.isArray(o.permission_modes) ? o.permission_modes : [];
  const field = el('label', 'agent-mode-field');
  field.appendChild(agentPickerIcon('shield'));
  const mode = document.createElement('select');
  mode.id = 'agent-mode';
  mode.dataset.fk = 'mode';
  mode.setAttribute('aria-label', 'Permission mode');
  const option = (value, label, title) => {
    const opt = document.createElement('option');
    opt.value = value;
    opt.textContent = label;
    if (title) opt.title = title;
    mode.appendChild(opt);
    return opt;
  };
  if (o.permission_mode && !modes.some((m) => m.value === o.permission_mode)) {
    option(o.permission_mode, o.permission_mode_label || o.permission_mode).disabled = true;
  }
  for (const m of modes) option(m.value, m.label || m.value, m.description);
  mode.value = o.permission_mode || '';
  const chosen = modes.find((m) => m.value === mode.value);
  if (chosen && chosen.description) mode.title = chosen.description;
  mode.onchange = () => agentComposerSetOption({ permission_mode: mode.value });
  field.appendChild(mode);
  foot.appendChild(field);
  if (chosen && chosen.description) foot.appendChild(el('div', 'agent-picker-desc', chosen.description));
  return foot;
}
