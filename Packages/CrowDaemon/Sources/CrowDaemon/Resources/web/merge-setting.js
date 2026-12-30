'use strict';
// Crow web UI — the merge setting (crow#1977): who merges a session's PR.
//
//   Ship     Crow merges it once it is approved and green.
//   Ask me   Crow never merges it on its own; once it is approved, it asks.
//   Hold     Crow leaves it alone.
//
// `list-sessions` rows carry it: `autonomy` (`ship`, `ask` or `hold`; null for
// a review, and for a Manager with no PR linked, crow#2089), `autonomy_source` (who chose it), and `merge_ask`
// while an Ask me PR is approved and waits for the operator to choose.
//
// One word, on the sidebar row (once the session has an open PR) and in the
// session header, opens a menu of the three. While the PR waits for a choice,
// both also show Ship and Hold buttons, as its Inbox card does (inbox.js).
// Every one of them is the RPC behind `crow set-autonomy`.

const MERGE_SETTINGS = ['ship', 'ask', 'hold'];
const MERGE_SETTING_WORD = { ship: 'Ship', ask: 'Ask me', hold: 'Hold' };
const MERGE_SETTING_HELP = {
  ship: 'Crow merges it once it is approved and green',
  ask: 'Crow asks you once it is approved',
  hold: 'Crow leaves it alone until you change this',
};
// Who chose it, for the tooltip. `set` needs no saying.
const MERGE_SETTING_SOURCE = {
  label: 'Set by the crow:merge label on GitHub.',
  workspace: 'This workspace\'s default.',
  default: 'The default: nobody has chosen.',
};

// session id → the setting being stored, so a poll or a repaint while the call
// runs shows what was picked, not what is being replaced.
const mergeSettingBusy = new Map();

function mergeSettingOf(s) {
  if (!s || s.kind === 'review') return null;
  const setting = mergeSettingBusy.get(s.id) || s.autonomy;
  return MERGE_SETTINGS.includes(setting) ? setting : null;
}

// An approved Ask me PR waits for Ship or Hold. Gone from the page the moment
// one is picked.
function mergeAsked(s) {
  return !!(s && s.merge_ask) && !mergeSettingBusy.has(s.id);
}

// What the row draws, or null: the setting of a session whose PR is still
// open. A session with no PR yet shows it in its header.
function mergeSettingRowView(s) {
  const setting = mergeSettingOf(s);
  if (!setting || s.status === 'completed' || s.status === 'archived') return null;
  const live = liveFor(s.id);
  const hasPR = (s.links || []).some((l) => l.type === 'pr') || !!live.pr_link;
  if (!hasPR || (live.pr && live.pr.is_merged)) return null;
  return { setting, busy: mergeSettingBusy.has(s.id), source: s.autonomy_source || null, asked: mergeAsked(s) };
}

// The header's: any session still going, unless its PR merged.
function mergeSettingHeaderView(s) {
  const row = mergeSettingRowView(s);
  if (row) return row;
  const setting = mergeSettingOf(s);
  const pr = s && liveFor(s.id).pr;
  if (!setting || s.status === 'completed' || s.status === 'archived' || (pr && pr.is_merged)) return null;
  return { setting, busy: mergeSettingBusy.has(s.id), source: s.autonomy_source || null, asked: false };
}

// The word. A row's node outlives the payload it was built from (domMorph), so
// the click reads the session's id off the node.
function mergeSettingControl(s, view) {
  const word = MERGE_SETTING_WORD[view.setting];
  const b = el('button', 'merge-setting is-' + view.setting + (view.busy ? ' busy' : ''), word);
  b.type = 'button';
  b.dataset.mergeSession = s.id;
  b.setAttribute('aria-haspopup', 'menu');
  b.setAttribute('aria-label', 'Merge setting: ' + word + '. Change it');
  b.title = word + ': ' + MERGE_SETTING_HELP[view.setting] + '.'
    + (MERGE_SETTING_SOURCE[view.source] && !view.busy ? '\n' + MERGE_SETTING_SOURCE[view.source] : '')
    + '\nClick to change it.';
  b.onclick = onMergeSettingClick;
  return b;
}

// The question an approved Ask me PR asks, with its two answers.
function mergeAskControl(s) {
  const wrap = el('span', 'merge-ask');
  const text = el('span', 'badge merge-ask-badge', 'Approved. Ship it?');
  text.title = s.merge_ask.message || '';
  wrap.appendChild(text);
  for (const setting of ['ship', 'hold']) {
    const b = el('button', 'merge-ask-btn merge-ask-' + setting, MERGE_SETTING_WORD[setting]);
    b.type = 'button';
    b.dataset.mergeSession = s.id;
    b.dataset.mergeSetting = setting;
    b.title = MERGE_SETTING_WORD[setting] + ': ' + MERGE_SETTING_HELP[setting] + '.';
    b.onclick = onMergeSettingClick;
    wrap.appendChild(b);
  }
  return wrap;
}

// One handler for the word and the two answers. In the sidebar's select mode
// the click is the row's: it ticks the session.
function onMergeSettingClick(e) {
  const node = e.currentTarget;
  if (selectionMode && node.closest('.session-row')) return;
  e.stopPropagation();
  const id = node.dataset.mergeSession;
  if (node.dataset.mergeSetting) { setMergeSetting(id, node.dataset.mergeSetting); return; }
  showMergeSettingMenu(id, node);
}

function showMergeSettingMenu(id, anchor) {
  const s = sessions.find((x) => x.id === id);
  const current = mergeSettingOf(s);
  if (!current) return;
  closeContextMenu();
  const menu = el('div', 'ctx-menu merge-setting-menu');
  menu.setAttribute('role', 'menu');
  for (const setting of MERGE_SETTINGS) {
    const item = el('button', 'ctx-item merge-setting-item' + (setting === current ? ' current' : ''));
    item.type = 'button';
    item.setAttribute('role', 'menuitemradio');
    item.setAttribute('aria-checked', String(setting === current));
    item.appendChild(el('span', 'merge-setting-item-word is-' + setting,
      MERGE_SETTING_WORD[setting] + (setting === current ? '  ✓' : '')));
    item.appendChild(el('span', 'merge-setting-item-help', MERGE_SETTING_HELP[setting]));
    item.onclick = (ev) => {
      ev.stopPropagation();
      closeContextMenu();
      // Picking what is in force already changes nothing, except on a default:
      // it is then the operator's choice, and a later default can't move it.
      setMergeSetting(id, setting);
    };
    menu.appendChild(item);
  }
  const r = anchor.getBoundingClientRect();
  placeContextMenu(menu, r.left, r.bottom + 2);
}

function mergeSettingChanged(id) {
  if (typeof inboxChanged === 'function') inboxChanged();
  else renderSidebar();
  if (typeof repaintHeaderFor === 'function') repaintHeaderFor(id, null);
}

// Store the setting. The word changes at once; crowd brings the PR's label
// into line before it answers, which can take a few seconds. A failure or a
// warning shows as every session action's does (sessionAction).
async function setMergeSetting(id, setting) {
  if (mergeSettingBusy.has(id)) return;
  mergeSettingBusy.set(id, setting);
  mergeSettingChanged(id);
  try {
    await sessionAction('set-autonomy', id, { autonomy: setting });
    // The word stays put until the rows say it too.
    await refreshSessions();
  } finally {
    mergeSettingBusy.delete(id);
    mergeSettingChanged(id);
  }
}
