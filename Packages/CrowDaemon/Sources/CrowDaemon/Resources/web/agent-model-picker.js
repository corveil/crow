'use strict';
// Crow web UI — the model switcher: a button that names the model and effort
// ("Opus 5.6 Medium"), and the menu it opens. The SDK session view has it
// beside Send, and New (new-box.js) under its box.
//
//   - A rail: your starred models, then the agents this machine has, then
//     Settings. The agent in use lists its models. In a session another agent
//     has no list: moving to it is a handoff to a terminal, which its tab says
//     and asks for with a button of its own. In New its tab picks it.
//   - The models, with a search box. The first nine shown have ⌘/Ctrl+1…9
//     while the menu is open (a browser tab may keep those keys to itself;
//     the app doesn't). A star keeps a model in the first tab, per browser.
//   - Reasoning: the effort levels of the model in use.
//   - Below: Ultracode, where Claude Code reports it, and the permission mode.
//
// A pick applies at once and the menu stays open, so model and effort can be
// changed together and what a change came to is seen. On a phone it is a
// bottom sheet.
//
// Each place gives the menu a picker `p`, which holds what the menu doesn't
// know: agentSessionPicker at the end of this file, and newBoxPicker.
//
//   ids              the ids of the button, the menu, its search and its mode
//   button, box      set by agentModelPickerMount
//   sigs()           where the last drawing's signature is kept
//   ui()             { tab, query, expanded }: the open tab, the search, Show more
//   setTab(key)      a tab in the rail was pressed
//   isOpen(), toggle(open), redraw()
//   options()        what get-agent-options answers, or null for no button. New
//                    adds `always_pickable` (a model can change with no list)
//                    and `default_mode_label` (its mode can be left at Default)
//   change(change)   { model | effort | permission_mode | ultracode }
//   kind()           the agent whose models are listed
//   agents()         the rail's tabs: { key, kind, label, off, title, inUse }
//   pane()           what stands in for the lists on this tab, or null
//   note()           a line over the footer, or null
//   label(o)         the button's { icon, model, effort, extra, says }
//   title()          the phone sheet's title
//   placed()         optional: the menu was drawn, or the page moved under it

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
  sliders: '<g fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><path d="M4 7h7M17 7h3M4 17h3M13 17h7"/><circle cx="14" cy="7" r="2.6"/><circle cx="10" cy="17" r="2.6"/></g>',
  flow: '<g fill="none" stroke="currentColor" stroke-width="1.6"><rect x="3.5" y="3.5" width="7" height="7" rx="1.5"/><rect x="13.5" y="13.5" width="7" height="7" rx="1.5"/><path d="M7 10.5V17h6.5"/></g>',
  'claude-code': '<g stroke="currentColor" stroke-width="1.9" stroke-linecap="round">'
    + Array.from({ length: 12 }, (_, i) => '<path d="M12 9.5V' + (i % 2 ? 3.6 : 2.2) + '" transform="rotate(' + (i * 30 + 8) + ' 12 12)"/>').join('') + '</g>',
  codex: '<g fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round" stroke-linecap="round">'
    + Array.from({ length: 6 }, (_, i) => '<path d="M8.7 10.1V6a3.7 3.7 0 0 1 6.7-2.2" transform="rotate(' + (i * 60) + ' 12 12)"/>').join('') + '</g>',
  // A cube with one face lit.
  cursor: '<g stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"><path fill="none" d="M12 2.6l8.2 4.7v9.4L12 21.4l-8.2-4.7V7.3z"/>'
    + '<path fill="currentColor" d="M5.6 8.3h12.8L12 19.4v-7.4z"/></g>',
  // A block O with a square core.
  opencode: '<path fill="none" stroke="currentColor" stroke-width="2.4" d="M5.2 3.2h13.6v17.6H5.2z"/><path fill="currentColor" d="M9 11h6v6H9z"/>',
  // An arch, lifting off.
  antigravity: '<path fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" d="M3.6 19.6C8.6 17 7.6 4.4 12 4.4s3.4 12.6 8.4 15.2"/>',
  // A ring cut by a slash.
  grok: '<g fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M16.2 6.3A7.2 7.2 0 0 0 6 16.2M8.6 18.4A7.2 7.2 0 0 0 18.4 8.6"/><path d="M4 20.6L20.6 3.4"/></g>',
  // A loop.
  muse: '<path fill="none" stroke="currentColor" stroke-width="2.2" stroke-linejoin="round" d="M12 12C9.8 8.6 8.4 7.4 6.6 7.4a4.6 4.6 0 0 0 0 9.2c1.8 0 3.2-1.2 5.4-4.6s3.6-4.6 5.4-4.6a4.6 4.6 0 0 1 0 9.2c-1.8 0-3.2-1.2-5.4-4.6z"/>',
};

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

function agentPickerName(kind, agents) {
  const row = (agents || []).find((a) => a.kind === kind);
  return AGENT_PICKER_NAMES[kind] || (row && row.name) || kind;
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

// No list to pick from, so the model in use is only named.
function agentModelsFixed(o) {
  return !o.always_pickable && !(Array.isArray(o.models) && o.models.length);
}

// Every model as a row: { value, label, title, selected }. '' and `default`
// are both the agent's default, which the row names when crowd knows it.
function agentModelRows(o) {
  const models = Array.isArray(o.models) ? o.models : [];
  const isDefault = agentComposerModelIsDefault(o);
  const name = agentComposerModelName(o);
  const defaultLabel = isDefault && name ? 'Default (' + name + ')' : '';
  if (agentModelsFixed(o)) {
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
function agentModelShownRows(p, o) {
  const ui = p.ui();
  let rows = agentModelRows(o);
  if (ui.tab === 'star') {
    const starred = agentModelStarred(p.kind());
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

// The search box takes the keys, but a phone's keyboard would cover the sheet.
function agentModelPickerFocus(p) {
  if (agentCoarsePointer()) return;
  const search = p.box && p.box.querySelector('.agent-model-search input');
  if (search) search.focus({ preventScroll: true });
}

function agentModelPickerClose(p, refocus) {
  if (!p.isOpen()) return;
  p.toggle(false);
  if (refocus && p.button) p.button.focus({ preventScroll: true });
}

function agentModelPick(p, row) {
  if (row && !row.selected) p.change({ model: row.value || 'default' });
}

function agentModelPickerKey(p, e) {
  if (!p.isOpen() || e.isComposing) return;
  const box = p.box;
  const take = () => { e.preventDefault(); e.stopPropagation(); };
  if (e.key === 'Escape') { take(); agentModelPickerClose(p, true); return; }
  const o = p.options();
  const digit = /^Digit([1-9])$/.exec(e.code || '');
  if (digit && !e.altKey && !e.shiftKey && (agentComposerIsMac() ? e.metaKey && !e.ctrlKey : e.ctrlKey && !e.metaKey)) {
    const item = box.querySelectorAll('.agent-model-row')[digit[1] - 1];
    if (item) { take(); item.click(); }
    return;
  }
  const inSearch = !!e.target.closest('.agent-model-search');
  if (e.key === 'Enter' && inSearch) {
    // Never the message's Enter: in a session this box sits in the composer's form.
    take();
    if (o && p.ui().query.trim()) agentModelPick(p, agentModelShownRows(p, o).rows[0]);
    return;
  }
  if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
  const column = inSearch ? box.querySelector('.agent-model-list') : e.target.closest('.agent-model-list, .agent-effort-list, .agent-model-rail');
  const items = column ? [...column.querySelectorAll('.agent-model-row, .agent-effort-row, .agent-model-tab')].filter((n) => !n.disabled) : [];
  if (!items.length) return;
  take();
  const at = items.indexOf(document.activeElement.closest('button'));
  const next = at + (e.key === 'ArrowDown' ? 1 : -1);
  if (next < 0 && column.classList.contains('agent-model-list')) box.querySelector('.agent-model-search input').focus();
  else items[Math.max(0, Math.min(items.length - 1, next))].focus();
}

// ---------------------------------------------------------------------------
// The DOM
// ---------------------------------------------------------------------------

// Every picker on the page, by its menu's id: mounted again, the new one
// takes the old one's place.
const agentModelPickers = new Map();

function agentModelPickerMount(p) {
  const button = el('button', 'agent-composer-btn agent-options');
  button.type = 'button';
  button.id = p.ids.button;
  button.hidden = true;
  button.setAttribute('aria-haspopup', 'dialog');
  button.setAttribute('aria-expanded', 'false');
  button.setAttribute('aria-controls', p.ids.box);
  button.onclick = () => p.toggle(!p.isOpen());
  const box = el('div', 'agent-pickers');
  box.id = p.ids.box;
  box.hidden = true;
  box.setAttribute('role', 'dialog');
  box.setAttribute('aria-label', 'Model, effort and permission mode');
  box.addEventListener('keydown', (e) => agentModelPickerKey(p, e));
  p.button = button;
  p.box = box;
  agentModelPickers.set(p.ids.box, p);
}

document.addEventListener('pointerdown', (e) => {
  for (const p of agentModelPickers.values()) {
    if (!p.box.hidden && !p.box.contains(e.target) && !p.button.contains(e.target)) agentModelPickerClose(p, false);
  }
}, true);

function agentModelPickerDraw(p) {
  const { box, button } = p;
  if (!box || !button) return;
  const o = p.options();
  const kind = p.kind();
  const open = !!(p.isOpen() && o);
  const label = o ? p.label(o) : null;
  const agents = open ? p.agents() : null;
  const pane = open ? p.pane() : null;
  const note = p.note();
  const sigs = p.sigs();
  const sig = JSON.stringify([o, note, open, kind, label, open && [p.ui(), agents, p.title(), pane && pane.textContent, agentModelStarred(kind)]]);
  if (sigs.pickers === sig) return;
  sigs.pickers = sig;

  button.hidden = !o;
  button.setAttribute('aria-expanded', open ? 'true' : 'false');
  if (label) {
    button.textContent = '';
    button.appendChild(agentPickerIcon(label.icon));
    const text = el('span', 'agent-options-text', label.model);
    if (label.effort) text.appendChild(el('span', 'agent-options-effort', ' ' + label.effort));
    if (label.extra) text.appendChild(el('span', 'agent-options-mode', ' · ' + label.extra));
    button.appendChild(text);
    button.title = label.says;
    button.setAttribute('aria-label', 'Model: ' + label.says);
  }

  // Rebuilt in place: what had the focus, and where the list was, stay.
  const active = box.contains(document.activeElement) ? document.activeElement : null;
  const focused = active && active.dataset.fk;
  const caret = active && focused === 'search' ? active.selectionStart : null;
  const list = box.querySelector('.agent-model-list');
  const scroll = list ? list.scrollTop : 0;
  box.textContent = '';
  box.hidden = !open;
  if (!open) return;

  const head = el('div', 'agent-sheet-head');
  head.appendChild(el('span', 'agent-sheet-title', p.title()));
  const done = agentPickerButton('agent-sheet-done', 'done', () => p.toggle(false));
  done.textContent = 'Done';
  head.appendChild(done);
  box.appendChild(head);

  const main = el('div', 'agent-model-main');
  main.appendChild(agentModelRail(p, agents));
  if (pane) main.appendChild(pane);
  else {
    main.appendChild(agentModelColumn(p, o));
    main.appendChild(agentEffortColumn(p, o));
  }
  box.appendChild(main);
  if (note) {
    const line = el('div', 'agent-picker-note', note);
    line.setAttribute('role', 'status');
    box.appendChild(line);
  }
  if (o.permission_modes) box.appendChild(agentPickerFoot(p, o));

  const now = box.querySelector('.agent-model-list');
  if (now) now.scrollTop = scroll;
  if (focused) {
    const again = [...box.querySelectorAll('[data-fk]')].find((n) => n.dataset.fk === focused);
    const to = again || box.querySelector('.agent-model-search input');
    if (to) to.focus({ preventScroll: true });
    if (again && caret != null) again.setSelectionRange(caret, caret);
  }
  if (p.placed) p.placed();
}

// `fk` names the control across a rebuild, so it keeps the focus.
function agentPickerButton(cls, fk, onclick) {
  const b = el('button', cls);
  b.type = 'button';
  b.dataset.fk = fk;
  b.onclick = onclick;
  return b;
}

function agentModelRail(p, agents) {
  const rail = el('div', 'agent-model-rail');
  rail.setAttribute('role', 'group');
  rail.setAttribute('aria-label', 'Agents');
  const tab = ({ key, kind, label, off, title, inUse }) => {
    const b = agentPickerButton('agent-model-tab', 'tab:' + key, () => p.setTab(key));
    b.appendChild(agentPickerIcon(kind));
    b.dataset.tip = label;
    b.setAttribute('aria-label', label);
    b.setAttribute('aria-pressed', p.ui().tab === key ? 'true' : 'false');
    if (title) b.title = title;
    if (inUse) b.classList.add('in-use');
    b.disabled = !!off;
    rail.appendChild(b);
  };
  tab({ key: 'star', kind: 'star', label: 'Starred models' });
  agents.forEach(tab);
  const add = agentPickerButton('agent-model-tab agent-model-add', 'add', () => {
    agentModelPickerClose(p, false);
    if (window.openSettings) window.openSettings('integrations');
  });
  add.appendChild(agentPickerIcon('plus'));
  add.dataset.tip = 'Set up agents';
  add.setAttribute('aria-label', 'Set up agents in Settings');
  rail.appendChild(add);
  return rail;
}

function agentModelColumn(p, o) {
  const column = el('div', 'agent-model-column');
  const field = el('label', 'agent-model-search');
  field.appendChild(agentPickerIcon('search'));
  const search = document.createElement('input');
  search.id = p.ids.search;
  search.type = 'text';
  search.placeholder = 'Search models…';
  search.setAttribute('aria-label', 'Search models');
  search.autocomplete = 'off';
  search.spellcheck = false;
  search.value = p.ui().query;
  search.dataset.fk = 'search';
  field.appendChild(search);
  column.appendChild(field);
  const list = el('div', 'agent-model-list');
  list.setAttribute('role', 'group');
  list.setAttribute('aria-label', 'Models');
  column.appendChild(list);
  // Only the list follows the typing: the box keeps its caret and its input method.
  search.oninput = () => { p.ui().query = search.value; agentModelFillList(list, p, o); };
  agentModelFillList(list, p, o);
  return column;
}

function agentModelFillList(list, p, o) {
  const kind = p.kind();
  const starred = agentModelStarred(kind);
  const { rows, more } = agentModelShownRows(p, o);
  const fixed = agentModelsFixed(o);
  const key = agentComposerIsMac() ? '⌘' : 'Ctrl ';
  list.textContent = '';
  rows.forEach((row, i) => {
    const line = el('div', 'agent-model-item');
    const pick = agentPickerButton('agent-model-row', 'model:' + row.value, () => agentModelPick(p, row));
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
        p.redraw();
      });
      star.appendChild(agentPickerIcon(on ? 'star' : 'starLine'));
      star.setAttribute('aria-pressed', on ? 'true' : 'false');
      star.setAttribute('aria-label', 'Star ' + row.label);
      line.appendChild(star);
    }
    list.appendChild(line);
  });
  if (!rows.length) {
    list.appendChild(el('div', 'agent-model-empty', p.ui().query.trim() ? 'No models match.'
      : 'Star a model to keep it here.'));
  }
  if (more) {
    const show = agentPickerButton('agent-model-more', 'more', () => { p.ui().expanded = true; p.redraw(); });
    show.textContent = 'Show more';
    list.appendChild(show);
  }
}

function agentEffortColumn(p, o) {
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
      if (!selected) p.change({ effort: value || 'default' });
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

// Words, and maybe a button, in place of the lists.
function agentPickerPane(title, text, button) {
  const pane = el('div', 'agent-handoff-pane');
  pane.appendChild(el('div', 'agent-handoff-title', title));
  pane.appendChild(el('p', null, text));
  if (button) pane.appendChild(button);
  return pane;
}

function agentPickerFoot(p, o) {
  const foot = el('div', 'agent-picker-foot');
  if (typeof o.ultracode === 'boolean') {
    const ultra = agentPickerButton('agent-ultracode', 'ultracode', () => p.change({ ultracode: !o.ultracode }));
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
  mode.id = p.ids.mode;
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
  if (o.default_mode_label) option('', o.default_mode_label);
  if (o.permission_mode && !modes.some((m) => m.value === o.permission_mode)) {
    option(o.permission_mode, o.permission_mode_label || o.permission_mode).disabled = true;
  }
  for (const m of modes) option(m.value, m.label || m.value, m.description);
  mode.value = o.permission_mode || '';
  const chosen = modes.find((m) => m.value === mode.value);
  if (chosen && chosen.description) mode.title = chosen.description;
  mode.onchange = () => p.change({ permission_mode: mode.value });
  field.appendChild(mode);
  foot.appendChild(field);
  if (chosen && chosen.description) foot.appendChild(el('div', 'agent-picker-desc', chosen.description));
  return foot;
}

// ---------------------------------------------------------------------------
// The SDK session view's
// ---------------------------------------------------------------------------

// The agents this machine has (`list-agents`), read when the menu opens.
let agentPickerAgents = [];

function agentPickerKind(sessionId) {
  return agentComposerRow(sessionId).agent_kind || 'claude-code';
}

// agent-composer.js holds the options and the open state (`sheetOpen`,
// `picker`), and makes the changes.
const agentSessionPicker = {
  ids: { button: 'agent-options', box: 'agent-pickers', search: 'agent-model-search', mode: 'agent-mode' },
  button: null,
  box: null,
  sigs: () => agentComposerOpenState.sigs,
  ui: () => agentComposerOpenState.picker,
  setTab(key) {
    agentComposerOpenState.picker = { tab: key, query: '', expanded: false };
    agentComposerRender();
  },
  isOpen: () => !!(agentComposerOpenState && agentComposerOpenState.sheetOpen),
  toggle: (open) => agentComposerToggleSheet(open),
  redraw: () => agentComposerRender(),
  options: () => agentComposerFor(agentComposerOpenState.sessionId).options,
  change: (change) => agentComposerSetOption(change),
  kind: () => agentPickerKind(agentComposerOpenState.sessionId),
  agents() {
    const kind = this.kind();
    const own = { key: kind, kind, label: agentPickerName(kind, agentPickerAgents), inUse: true };
    // The primary Manager's agent is picked in Settings, never handed off.
    if (agentComposerRow(agentComposerOpenState.sessionId).is_primary_manager) return [own];
    return [own].concat(agentPickerAgents.filter((a) => a.kind && a.kind !== kind).map((a) => {
      const off = a.available === false;
      return { key: a.kind, kind: a.kind, label: agentPickerName(a.kind, agentPickerAgents) + (off ? ' (not installed)' : ''), off };
    }));
  },
  pane() {
    const { tab } = this.ui();
    return tab === 'star' || tab === this.kind() ? null : agentHandoffPane(agentComposerOpenState, this.kind());
  },
  note: () => agentComposerFor(agentComposerOpenState.sessionId).optionsNote,
  label(o) {
    const { model, effort } = agentModelButtonLabel(o);
    return { icon: this.kind(), model, effort, says: model + (effort ? ', ' + effort + ' effort' : '') };
  },
  title: () => 'Model',
};

function agentSessionPickerOpened(state) {
  state.picker = { tab: agentPickerKind(state.sessionId), query: '', expanded: false };
  rpc('list-agents').then((r) => {
    agentPickerAgents = (r && r.agents) || [];
    if (agentComposerOpenState === state) agentComposerRender();
  }, () => { /* the rail keeps the session's own agent */ });
}

function agentSessionPickerRender(state) {
  const root = document.getElementById('agent-view');
  if (root) root.classList.toggle('agent-sheet-open', !!(state.sheetOpen && agentSessionPicker.options()));
  agentModelPickerDraw(agentSessionPicker);
}

function agentHandoffPane(state, kind) {
  const target = state.picker.tab;
  const name = agentPickerName(target, agentPickerAgents);
  const go = agentPickerButton('agent-handoff-go', 'handoff', async () => {
    go.disabled = true;
    go.textContent = 'Handing off…';
    await handoffAgent(state.sessionId, target);
    if (agentComposerOpenState === state) agentModelPickerClose(agentSessionPicker, false);
  });
  go.textContent = 'Hand off to ' + name;
  return agentPickerPane('Hand off to ' + name, name + ' takes over this session’s branch and files in a terminal, with a short brief. '
    + 'It doesn’t get this conversation, and it picks its own model. ' + agentPickerName(kind, agentPickerAgents) + ' stops.', go);
}
