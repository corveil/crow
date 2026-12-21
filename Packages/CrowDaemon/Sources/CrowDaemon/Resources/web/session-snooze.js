'use strict';
// Crow web UI — Snoozing a session (crow#1828, trial flag `threads.snooze`).
//
// With the flag on, the session menu offers "Snooze…" (or "Unsnooze" for a
// snoozed session). The dialog's presets are worked out in this browser's time
// zone and sent to crowd as UTC: in 1 hour, in 3 hours, this evening at 18:00
// (tomorrow's once it is past 18:00), tomorrow at 9:00, Monday at 9:00 (a week
// out on a Monday), indefinitely, or a date and time picked by hand. A session
// with a PR can also wake on a change request, a failing check or the PR
// closing. Snoozing the open session goes home, so its SDK view lets go of the
// runner and crowd can park it. The Snoozed section is in sidebar.js and the
// badges in session-row.js.

// The PR events last ticked in the dialog, per browser.
const SNOOZE_WAKE_ON_KEY = 'crow.snooze.wakeOn';

// The dialog's presets at `now` (a Date; for tests), each `{ key, label,
// until }`: `until` a Date, or null for indefinitely. Day arithmetic goes
// through the Date constructor, so month and year ends and a DST change come
// out right.
function snoozePresets(now) {
  const n = now || new Date();
  const at = (days, hour) => new Date(n.getFullYear(), n.getMonth(), n.getDate() + days, hour, 0, 0, 0);
  const pastEvening = n.getHours() >= 18;
  // Days to the next Monday after today: 1 on a Sunday, 7 on a Monday.
  const toMonday = ((8 - n.getDay()) % 7) || 7;
  return [
    { key: 'hour', label: 'In 1 hour', until: new Date(n.getTime() + 3600000) },
    { key: 'hours3', label: 'In 3 hours', until: new Date(n.getTime() + 3 * 3600000) },
    { key: 'evening', label: pastEvening ? 'Tomorrow evening' : 'This evening', until: at(pastEvening ? 1 : 0, 18) },
    { key: 'tomorrow', label: 'Tomorrow morning', until: at(1, 9) },
    { key: 'monday', label: 'Monday morning', until: at(toMonday, 9) },
    { key: 'indefinite', label: 'Indefinitely', until: null },
  ];
}

// A `datetime-local` value (`2026-12-22T09:00`) as a Date in this browser's
// time zone, or null.
function snoozeLocalInput(value) {
  const m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?$/.exec(String(value || '').trim());
  if (!m) return null;
  const d = new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +(m[6] || 0), 0);
  return isNaN(d.getTime()) ? null : d;
}

// `d` as a `datetime-local` value, to the minute.
function snoozeInputValue(d) {
  const p = (x) => (x < 10 ? '0' : '') + x;
  return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) + 'T' + p(d.getHours()) + ':' + p(d.getMinutes());
}

function rememberedSnoozeWakeOn() {
  try {
    const v = JSON.parse(localStorage.getItem(SNOOZE_WAKE_ON_KEY) || '[]');
    return Array.isArray(v) ? v.filter((e) => e === 'review' || e === 'checks' || e === 'closed') : [];
  } catch (_) { return []; }
}

// The session menu's snooze item, or none: the flag is off, or it's the
// primary Manager. A finished session isn't offered one, but a snoozed one
// can always be unsnoozed.
function snoozeMenuItems(s) {
  if (!threadsSnoozeOn || !s || isPrimaryManager(s)) return [];
  if (s.snoozed_until) return [{ label: 'Unsnooze', action: () => unsnoozeSession(s.id) }];
  if (s.status === 'completed' || s.status === 'archived') return [];
  return [{ label: 'Snooze…', action: () => openSnoozeDialog(latestSession(s)) }];
}

// The snooze dialog. Resolves `{ until, wakeOn }` (`until` null for
// indefinitely) once a preset or a picked time is chosen, or null when it is
// cancelled.
function snoozeDialog(s, now) {
  return new Promise((resolve) => {
    let done = false;
    const backdrop = el('div', 'text-prompt-backdrop modal-dialog-backdrop snooze-dialog');
    const card = el('div', 'text-prompt-card snooze-card');
    card.setAttribute('role', 'dialog');
    card.setAttribute('aria-label', 'Snooze ' + (s.name || 'session'));
    card.appendChild(el('div', 'text-prompt-title', 'Snooze ' + (s.name || 'session')));
    const hasPR = typeof prUrlForSession === 'function' && !!prUrlForSession(s);
    const picked = new Set(hasPR ? rememberedSnoozeWakeOn() : []);
    function finish(value) {
      if (done) return;
      done = true;
      document.removeEventListener('keydown', onKey, true);
      backdrop.remove();
      if (value && hasPR) {
        try { localStorage.setItem(SNOOZE_WAKE_ON_KEY, JSON.stringify([...picked])); } catch (_) { /* private mode */ }
      }
      resolve(value);
    }
    backdrop.__finish = () => finish(null);
    const choose = (until) => finish({ until, wakeOn: [...picked] });

    const at = now || new Date();
    const list = el('div', 'snooze-presets');
    for (const p of snoozePresets(at)) {
      const b = el('button', 'snooze-preset');
      b.type = 'button';
      b.dataset.preset = p.key;
      b.appendChild(el('span', 'snooze-preset-label', p.label));
      if (p.until) b.appendChild(el('span', 'snooze-preset-time', snoozeTimeLabel(p.until.toISOString(), at)));
      b.onclick = () => choose(p.until);
      list.appendChild(b);
    }
    card.appendChild(list);

    const custom = el('div', 'snooze-custom');
    custom.appendChild(el('label', 'snooze-custom-label', 'Pick a date and time'));
    const input = el('input', 'text-prompt-input snooze-custom-input');
    input.type = 'datetime-local';
    input.value = snoozeInputValue(snoozePresets(at)[3].until);
    const go = el('button', 'text-prompt-btn primary snooze-custom-go', 'Snooze');
    go.type = 'button';
    const error = el('div', 'snooze-error');
    go.onclick = () => {
      const when = snoozeLocalInput(input.value);
      if (!when) { error.textContent = 'Pick a date and a time.'; return; }
      if (when.getTime() <= Date.now()) { error.textContent = 'Pick a time that is still ahead.'; return; }
      choose(when);
    };
    const row = el('div', 'snooze-custom-row');
    row.append(input, go);
    custom.append(row, error);
    card.appendChild(custom);

    if (hasPR) {
      const prBox = el('div', 'snooze-pr');
      prBox.appendChild(el('div', 'snooze-pr-title', 'Also wake it when its PR'));
      for (const [key, text] of [['review', 'gets a change request'], ['checks', 'has a check fail'],
        ['closed', 'is merged or closed']]) {
        const label = el('label', 'snooze-pr-item');
        const cb = el('input');
        cb.type = 'checkbox';
        cb.dataset.wake = key;
        cb.checked = picked.has(key);
        cb.onchange = () => { if (cb.checked) picked.add(key); else picked.delete(key); };
        label.append(cb, document.createTextNode(' ' + text));
        prBox.appendChild(label);
      }
      card.appendChild(prBox);
    }
    card.appendChild(el('div', 'snooze-note',
      'It also wakes for an approval, a question, a failed run, or a message you send it.'));

    const actions = el('div', 'text-prompt-actions');
    const cancel = el('button', 'text-prompt-btn', 'Cancel');
    cancel.type = 'button';
    cancel.onclick = () => finish(null);
    actions.appendChild(cancel);
    card.appendChild(actions);
    backdrop.appendChild(card);
    function onKey(e) {
      if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); finish(null); }
    }
    backdrop.addEventListener('mousedown', (e) => { if (e.target === backdrop) finish(null); });
    document.querySelectorAll('.modal-dialog-backdrop')
      .forEach((b) => (b.__finish ? b.__finish(false) : b.remove()));
    document.addEventListener('keydown', onKey, true);
    document.body.appendChild(backdrop);
    const first = list.querySelector('button');
    if (first) first.focus();
  });
}

async function openSnoozeDialog(s) {
  const choice = await snoozeDialog(s);
  if (!choice) return;
  await snoozeSession(s.id, choice.until, choice.wakeOn);
}

// Copy a snooze verb's answer onto the session as the sidebar holds it, so
// the row moves now rather than at the next poll.
function applySnoozeFields(id, res) {
  const s = sessions.find((x) => x.id === id);
  if (!s || !res) return;
  for (const k of ['snoozed_until', 'snoozed_at', 'snooze_wake_on', 'last_snooze_wake_at',
    'last_snooze_wake_reason', 'snooze_woke']) {
    if (k in res) s[k] = res[k];
  }
}

// `until` a Date, or null for indefinitely.
async function snoozeSession(id, until, wakeOn) {
  const params = { session_id: id };
  if (until) params.until = until.toISOString(); else params.indefinitely = true;
  if (wakeOn && wakeOn.length) params.wake_on = wakeOn;
  let res;
  try {
    res = await rpc('snooze-session', params);
  } catch (e) {
    alertModal('Snooze failed: ' + (e.message || e));
    return;
  }
  applySnoozeFields(id, res);
  // Out of sight: leave the session, so its SDK view stops following the
  // runner, which can then park.
  if (selectedId === id && typeof navigate === 'function') {
    navigate({ view: 'home' });
    if (typeof showHome === 'function') showHome();
  }
  renderSidebar();
}

async function unsnoozeSession(id) {
  let res;
  try {
    res = await rpc('unsnooze-session', { session_id: id });
  } catch (e) {
    alertModal('Unsnooze failed: ' + (e.message || e));
    return;
  }
  applySnoozeFields(id, res);
  renderSidebar();
}
