'use strict';
// Crow web UI — the SDK session view's composer controls (crow#1631). The view
// (agent-view.js) owns the text box, the log and the stream; this file adds:
//
//   - The box itself is New's (composer-box.js): attach, dictate and record at
//     the left, the context meter, the model and send at the right.
//   - Stop: while a turn runs the send button becomes Stop. A click interrupts
//     ("Stopping…" and a seconds timer); repeat clicks within 500 ms of the
//     stop landing do nothing. The runner closes the query 10 s on, and 10 s
//     after that the Stop counts as unresponsive: "Agent not responding to
//     Stop" with a Force stop button, which kills the agent's processes. The
//     turn ends in the log only when the runtime reports it.
//   - Steer or queue: with text in the box while a turn runs, Send steers it
//     into the turn (a steering wheel); ⌘/Ctrl-click or ⌘/Ctrl+Enter queues it. With a request
//     open it can't steer, so Send queues. Idle, Send starts a turn. A
//     harness that can't steer only queues, and one that can do neither
//     takes a message once its turn ends (the snapshot's `turns`
//     capabilities, crow#1873).
//   - The queue: crowd holds it (`agent_queue` on the session row), so every
//     browser shows the same one and a reload keeps it. Send now, Edit in the
//     composer, Remove from queue; "Queue paused" with Send next after a Stop.
//   - The model switcher (agent-model-picker.js): one button that names the
//     model and effort, and the menu it opens. The options it shows are read
//     and changed here, through `get-agent-options` and `set-agent-options`.
//   - Attachments: paste, drop or attach; each file uploads to the session's
//     artifact folder (`POST /artifacts/<session>`, never /rpc; HEIC becomes
//     JPEG first) and shows as a thumbnail. Send carries the uploaded names.
//     None for a harness that can't take images (`input`
//     `images_as_content_blocks: false`).
//   - Dictation (dictation.js) and a screen recording (new-box-record.js), as in
//     New. Sending waits for both. The recording goes with its transcript and stills.
//   - The context meter: a ring and "used / max" from the runner's
//     `usage.updated`; amber from 80 %, red from 90 %.
//   - The `/` menu of skills and commands: agent-slash.js (crow#1684), which
//     this file mounts and keeps in step with the session and the composer.
//
// Every control sends a `command_id`; crowd applies a repeat once. It calls
// the view's helpers and terminal.js's upload helpers, never Chat's.

const AGENT_STOP_CLOSE_MS = 10000;
const AGENT_STOP_UNRESPONSIVE_MS = 20000;
const AGENT_STOP_REPEAT_MS = 500;
const AGENT_METER_WARN = 0.8;
const AGENT_METER_DANGER = 0.9;
// Claude's levels, and Codex's `none` and `minimal` (crow#1873). OpenCode's
// are its models' variants, which mostly share these names; one that doesn't
// shows as it is named.
const AGENT_EFFORT_LABELS = {
  none: 'None', minimal: 'Minimal', low: 'Low', medium: 'Medium', high: 'High', xhigh: 'Extra High', max: 'Max',
};

// Per session, kept while another session is open: the files in the tray, a
// dictation, and the options last read. It is also the draft that dictation.js
// and new-box-record.js work on: `files` (its `items` are `attachments`),
// `text`, `busy` and `place`.
const agentComposerBySession = new Map();
// The open view's controls, or null while the view is closed.
let agentComposerOpenState = null;

function agentComposerFor(sessionId) {
  let held = agentComposerBySession.get(sessionId);
  if (!held) {
    // The box has this session's text, also behind a subagent's thread.
    const holds = () => !!agentComposerOpenState && agentComposerOpenState.sessionId === sessionId;
    const shown = () => holds() && agentViewOpen() && selectedId === sessionId && !selectedBoard
      && !(typeof agentThreadShown === 'function' && agentThreadShown());
    const input = () => (holds() ? document.getElementById('agent-input') : null);
    held = {
      files: { draft: sessionId, items: [] },
      get attachments() { return this.files.items; },
      set attachments(items) { this.files.items = items; },
      get text() { return agentDrafts.get(sessionId) || ''; },
      set text(text) { agentDrafts.set(sessionId, text); },
      busy: false,
      dictation: null,
      place: {
        shown, box: input, inline: true,
        // A question's answer while the box takes one (agent-requests.js), else the message.
        slot: () => (holds() && agentQuestionSlot(agentView)) || { key: 'message',
          get text() { return held.text; }, set text(text) { held.text = text; } },
        focus() { const box = shown() && input(); if (box) box.focus({ preventScroll: true }); },
        changed() { if (holds()) renderAgentSendState(); },
      },
      options: null, optionsSig: null, optionsLoading: false, optionsNote: null,
    };
    agentComposerBySession.set(sessionId, held);
  }
  return held;
}

function agentComposerNewId() {
  try {
    if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  } catch (_) { /* fall through */ }
  const hex = [];
  for (let i = 0; i < 32; i++) hex.push(Math.floor(Math.random() * 16).toString(16));
  hex[12] = '4';
  hex[16] = ((parseInt(hex[16], 16) & 0x3) | 0x8).toString(16);
  const h = hex.join('');
  return h.slice(0, 8) + '-' + h.slice(8, 12) + '-' + h.slice(12, 16) + '-' + h.slice(16, 20) + '-' + h.slice(20);
}

function agentComposerIsMac() {
  const p = (typeof navigator !== 'undefined' && (navigator.platform || navigator.userAgent)) || '';
  return /Mac|iPhone|iPad|iPod/i.test(p);
}

function agentComposerRow(sessionId) {
  return (typeof sessions !== 'undefined' && sessions.find((x) => x.id === sessionId)) || {};
}

// ---------------------------------------------------------------------------
// The view's lifecycle (agent-view.js calls these)
// ---------------------------------------------------------------------------

function agentComposerOpen(sessionId) {
  agentComposerOpenState = {
    sessionId,
    // A Stop this browser asked for: { requested_at, force_requested_at?, unresponsive_at? }.
    stop: null,
    stopInFlight: false,
    stopLandedAt: 0,
    forcing: false,
    // The latest `usage.updated` context seen in this view.
    usage: null,
    sheetOpen: false,
    meterOpen: false,
    phaseTimer: null,
    sigs: {},
  };
  const root = document.getElementById('agent-view');
  if (root) root.classList.remove('agent-sheet-open');
  if (typeof agentSlashOpenSession === 'function') agentSlashOpenSession(sessionId);
  agentComposerLoadOptions(sessionId, false);
  if (!dictationOffer) dictationCheck(() => agentComposerRender());
  agentComposerRender();
}

function agentComposerClose() {
  const state = agentComposerOpenState;
  if (state && state.phaseTimer) clearTimeout(state.phaseTimer);
  agentComposerOpenState = null;
  if (typeof agentSlashCloseSession === 'function') agentSlashCloseSession();
}

// One runtime event in the open view (agent-view.js agentOnEvent).
function agentComposerOnEvent(view, event) {
  const state = agentComposerOpenState;
  if (!state || !event || state.sessionId !== view.sessionId) return;
  const p = event.payload || {};
  switch (event.type) {
    case 'usage.updated':
      if (p.context && typeof p.context.used_tokens === 'number') {
        const prev = state.usage || {};
        state.usage = {
          used_tokens: p.context.used_tokens,
          window_tokens: typeof p.context.window_tokens === 'number' ? p.context.window_tokens : (prev.window_tokens || null),
        };
      }
      break;
    case 'turn.completed':
      // The runtime ended the turn: whatever Stop was in progress is over.
      state.stop = null;
      state.forcing = false;
      break;
    case 'notice':
      if (p.code === 'interrupt_unresponsive' && state.stop) state.stop.unresponsive_at = new Date(Date.now()).toISOString();
      if (p.code === 'permission_mode' && p.data && p.data.permission_mode) {
        const held = agentComposerFor(view.sessionId);
        if (held.options) held.options.permission_mode = p.data.permission_mode;
      }
      break;
    case 'turn.started':
    case 'request.opened':
    case 'request.resolved':
      break;
    default:
      return;
  }
  agentComposerRender();
}

// ---------------------------------------------------------------------------
// Turn, request and stop state
// ---------------------------------------------------------------------------

// Whether a turn runs: the view's own turns once it has any (they move
// before list-sessions does), else the runner's `turn_state`.
function agentComposerTurnRunning(view, s) {
  if (view && view.turns && view.turns.size) {
    let last = null;
    for (const t of view.turns.values()) last = t;
    if (last) return last.status === 'running';
  }
  return !!(s.agent_runner && s.agent_runner.turn_state === 'running');
}

function agentComposerRequestPending(view, s) {
  if (view && view.requests && view.requests.size) return true;
  if (s.pending_request) return true;
  return !!(s.agent_runner && Array.isArray(s.agent_runner.pending_requests) && s.agent_runner.pending_requests.length);
}

// How a message sent while a turn runs goes in: 'steer', 'queue', or null
// when the harness takes it only once the turn ends. Steering needs the agent
// free to take it: with a request open, or asked to (`queue`), it queues.
function agentComposerRunningMode(view, s, queue) {
  const steer = agentCan(view, 'turns', 'supports_active_steering');
  const queues = agentCan(view, 'turns', 'supports_queued_messages');
  if (queues && (queue || agentComposerRequestPending(view, s) || !steer)) return 'queue';
  if (steer && !agentComposerRequestPending(view, s)) return 'steer';
  return null;
}

// Whether the harness takes attached files: images go to it as content.
function agentComposerTakesFiles(view) {
  return agentCan(view, 'input', 'images_as_content_blocks');
}

// The Stop's phase at `now`, as crowd works it out (AgentStopState): force
// stopping; unresponsive when the runner said so or 20 s passed; closing
// from 10 s; else stopping. Null without a stop.
function agentComposerStopPhase(stop, now) {
  if (!stop) return null;
  if (stop.force_requested_at) return 'force_stopping';
  if (stop.unresponsive_at || stop.phase === 'unresponsive') return 'unresponsive';
  const t = Date.parse(stop.requested_at);
  const elapsed = Number.isNaN(t) ? 0 : now - t;
  if (elapsed >= AGENT_STOP_UNRESPONSIVE_MS) return 'unresponsive';
  if (elapsed >= AGENT_STOP_CLOSE_MS) return 'closing';
  return 'stopping';
}

// This browser's Stop and crowd's (`agent_runner.stop`), as one.
function agentComposerStop(state, s, running) {
  const mine = state && state.stop;
  const theirs = s.agent_runner && s.agent_runner.stop;
  if (!running && !(theirs && theirs.force_requested_at)) return null;
  if (!mine && !theirs) return null;
  const pick = (k) => (mine && mine[k]) || (theirs && theirs[k]) || null;
  const times = [mine && mine.requested_at, theirs && theirs.requested_at].filter(Boolean).sort();
  return {
    requested_at: times[0] || null,
    unresponsive_at: pick('unresponsive_at'),
    force_requested_at: pick('force_requested_at'),
    phase: theirs ? theirs.phase : null,
  };
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

function agentComposerRender() {
  const state = agentComposerOpenState;
  const view = typeof agentView !== 'undefined' ? agentView : null;
  if (!state || !view || view.sessionId !== state.sessionId) return;
  if (!document.getElementById('agent-composer')) return;
  const s = agentComposerRow(state.sessionId);
  const running = agentComposerTurnRunning(view, s);
  const pending = agentComposerRequestPending(view, s);
  const stop = agentComposerStop(state, s, running);
  const phase = agentComposerStopPhase(stop, Date.now());
  if (!running && !phase) { state.stop = null; state.forcing = false; }
  agentComposerRenderButtons(state, view, { running, pending, stop, phase, row: s });
  const held = agentComposerFor(state.sessionId);
  const attach = document.getElementById('agent-attach');
  if (attach) attach.hidden = !agentComposerTakesFiles(view);
  dictationRender(document.getElementById('agent-view'), held);
  const record = document.querySelector('#agent-composer .nb-record');
  if (record) {
    record.hidden = !newBoxCanRecord() || !agentComposerTakesFiles(view);
    record.disabled = newBoxRecordOn() || dictationActive(held);
  }
  agentComposerRenderStopBanner(state, phase);
  agentComposerRenderQueue(state, s);
  agentComposerRenderTray(state);
  agentSessionPickerRender(state);
  agentComposerRenderMeter(state, s);
  agentComposerArmPhaseTimer(state, stop, phase);
  if (typeof agentSlashSync === 'function') agentSlashSync();
  // Last: it may replace the placeholder agent-requests.js just set (crow#1734).
  if (typeof agentSuggestionRender === 'function') agentSuggestionRender();
  if (typeof agentTickNow === 'function') agentTickNow();
}

// Re-render at the next phase boundary (10 s, 20 s), when nothing else would.
function agentComposerArmPhaseTimer(state, stop, phase) {
  if (state.phaseTimer) { clearTimeout(state.phaseTimer); state.phaseTimer = null; }
  if (!stop || (phase !== 'stopping' && phase !== 'closing')) return;
  const t = Date.parse(stop.requested_at);
  if (Number.isNaN(t)) return;
  const next = phase === 'stopping' ? t + AGENT_STOP_CLOSE_MS : t + AGENT_STOP_UNRESPONSIVE_MS;
  state.phaseTimer = setTimeout(() => {
    if (agentComposerOpenState === state) agentComposerRender();
  }, Math.max(50, next - Date.now() + 50));
}

function agentComposerHasContent(state) {
  const input = document.getElementById('agent-input');
  const text = input && typeof input.value === 'string' ? input.value : '';
  const files = agentComposerFor(state.sessionId).attachments;
  return !!text.trim() || files.length > 0;
}

// Something said or attached isn't ready to go: sending waits for it. '' when
// nothing is.
function agentComposerWaits(held) {
  if (dictationActive(held)) return 'Waits for your dictation';
  if (held.attachments.some((a) => a.status === 'recording')) return 'Waits for the recording: stop it to send';
  if (held.attachments.some((a) => a.status !== 'ready')) return 'Waits for the upload';
  return '';
}

function agentComposerRenderButtons(state, view, st) {
  const send = document.getElementById('agent-send');
  const stopBtn = document.getElementById('agent-stop');
  if (!send || !stopBtn) return;
  const hasContent = agentComposerHasContent(state);
  const waits = agentComposerWaits(agentComposerFor(state.sessionId));
  // A live approval or an open question owns the composer (agent-requests.js,
  // crow#1630): its send declines with feedback or answers, under the label
  // and enabled state set there. Stop stays beside it.
  const mode = typeof agentComposerState === 'function' ? agentComposerState(view).mode : 'message';
  if (mode !== 'message') {
    send.classList.remove('idle');
    if (dictationActive(agentComposerFor(state.sessionId))) send.disabled = true;
    send.dataset.mode = mode;
    send.hidden = false;
  } else {
    const mod = agentComposerIsMac() ? '⌘' : 'Ctrl';
    const runningMode = st.running ? agentComposerRunningMode(view, st.row, false) : null;
    const queues = agentCan(view, 'turns', 'supports_queued_messages');
    let glyph = 'send';
    let label = 'Send message';
    let title = '';
    if (runningMode === 'queue') {
      glyph = 'queue';
      label = 'Queue message';
      title = st.pending ? 'The agent waits on a request, so this queues until the turn ends'
        : 'This agent can’t be steered mid-turn, so this queues until the turn ends';
    } else if (runningMode === 'steer') {
      glyph = 'steer';
      label = 'Steer message';
      title = queues ? 'Click to steer, ' + mod + '-click to queue' : 'Click to steer';
    }
    composerFace(send, glyph, label, waits || title);
    // Nothing to send yet: it doesn't stand out.
    send.classList.toggle('idle', !hasContent);
    send.dataset.mode = st.running ? (runningMode || 'none') : 'start';
    // While a turn runs and the box is empty, Stop stands where Send was. A
    // harness that can neither steer nor queue takes nothing until it ends.
    send.hidden = st.running && (!hasContent || !runningMode);
    send.disabled = !!view.sending || !!waits;
  }

  const showStop = st.running || !!st.phase;
  const stopping = !!st.phase;
  const stopSig = [showStop, st.phase, st.stop && st.stop.requested_at].join('|');
  if (state.sigs.stop !== stopSig) {
    state.sigs.stop = stopSig;
    stopBtn.hidden = !showStop;
    stopBtn.classList.toggle('stopping', stopping);
    composerFace(stopBtn, stopping ? null : 'stop', stopping ? 'Stopping…' : 'Stop', stopping ? '' : 'Stop the agent');
    stopBtn.querySelectorAll('.agent-stop-timer').forEach((n) => n.remove());
    if (stopping) {
      const since = st.stop && st.stop.requested_at;
      if (since) {
        const t = el('span', 'agent-stop-timer', '');
        t.dataset.since = since;
        stopBtn.appendChild(t);
      }
    }
  }
}

function agentComposerRenderStopBanner(state, phase) {
  const banner = document.getElementById('agent-stop-banner');
  if (!banner) return;
  const show = phase === 'unresponsive' || phase === 'force_stopping';
  const forcing = phase === 'force_stopping' || state.forcing;
  const sig = show + '|' + forcing;
  if (state.sigs.banner === sig) return;
  state.sigs.banner = sig;
  banner.hidden = !show;
  banner.textContent = '';
  if (!show) return;
  const text = el('div', 'agent-stop-text');
  text.appendChild(el('div', 'agent-stop-title', 'Agent not responding to Stop'));
  text.appendChild(el('div', 'agent-stop-body', 'It may be short on memory. Force stop kills its processes.'));
  banner.appendChild(text);
  const force = el('button', 'agent-force-stop', forcing ? 'Force stopping...' : 'Force stop');
  force.type = 'button';
  force.id = 'agent-force-stop';
  force.disabled = forcing;
  force.onclick = () => agentComposerForceStop();
  banner.appendChild(force);
}

function agentComposerRenderQueue(state, s) {
  const box = document.getElementById('agent-queue');
  if (!box) return;
  const q = s.agent_queue || null;
  const entries = (q && Array.isArray(q.entries)) ? q.entries : [];
  // An empty queue shows nothing, paused or not: there's nothing to send.
  const paused = !!(q && q.paused) && entries.length > 0;
  // crowd's Send now steers an entry into a running turn (AgentMessageQueue
  // `sendNow`): a harness that can't steer (crow#1873) gets it only between
  // turns, when it starts one.
  const sendNow = !agentComposerTurnRunning(agentView, s) || agentCan(agentView, 'turns', 'supports_active_steering');
  const sig = JSON.stringify([paused, sendNow, entries.map((e) => [e.id, e.text, e.attachments])]);
  if (state.sigs.queue === sig) return;
  state.sigs.queue = sig;
  box.textContent = '';
  box.hidden = !entries.length;
  if (box.hidden) return;
  if (paused) {
    const head = el('div', 'agent-queue-paused');
    head.appendChild(el('span', 'agent-queue-paused-label', 'Queue paused'));
    if (sendNow) {
      const next = el('button', 'agent-queue-btn agent-queue-send-next', 'Send next');
      next.type = 'button';
      next.onclick = () => agentComposerQueueAction('queue-send-now', null);
      head.appendChild(next);
    }
    box.appendChild(head);
  }
  entries.forEach((entry, i) => {
    const row = el('div', 'agent-queue-entry');
    row.dataset.queueId = entry.id;
    row.appendChild(el('div', 'agent-queue-label',
      'Queued message ' + (i + 1) + ' of ' + entries.length + ', not sent'));
    if (entry.text) row.appendChild(el('div', 'agent-queue-text', entry.text));
    const files = Array.isArray(entry.attachments) ? entry.attachments : [];
    if (files.length) row.appendChild(el('div', 'agent-queue-files', files.join(', ')));
    const actions = el('div', 'agent-queue-actions');
    const btn = (label, cls, fn) => {
      const b = el('button', 'agent-queue-btn ' + cls, label);
      b.type = 'button';
      b.onclick = fn;
      actions.appendChild(b);
    };
    if (sendNow) btn('Send now', 'agent-queue-send-now', () => agentComposerQueueAction('queue-send-now', entry.id));
    btn('Edit in the composer', 'agent-queue-edit', () => agentComposerQueueEdit(entry.id));
    btn('Remove from queue', 'agent-queue-remove', () => agentComposerQueueAction('queue-remove', entry.id));
    row.appendChild(actions);
    box.appendChild(row);
  });
}

function agentComposerRenderTray(state) {
  const tray = document.getElementById('agent-attachments');
  if (!tray) return;
  const files = agentComposerFor(state.sessionId).attachments;
  const sig = JSON.stringify(files.map((f) => [f.key, f.status, f.name, f.src, f.stage, f.note, f.seconds, f.poster]));
  if (state.sigs.tray === sig) return;
  state.sigs.tray = sig;
  tray.textContent = '';
  tray.hidden = !files.length;
  const note = document.querySelector('#agent-composer .nb-video-note');
  if (note) {
    note.textContent = files.map((f) => f.note).filter(Boolean).join(' ');
    note.hidden = !note.textContent;
  }
  for (const f of files) {
    const chip = el('div', 'agent-attachment');
    chip.classList.toggle('uploading', f.status === 'uploading');
    chip.dataset.key = f.key;
    if (f.video) {
      newBoxDrawVideoChip(chip, f, newBoxFileLabel(f));
    } else if (f.image && f.src) {
      const img = document.createElement('img');
      img.className = 'agent-attachment-thumb';
      img.src = f.src;
      img.alt = f.name;
      chip.appendChild(img);
    } else {
      chip.appendChild(el('span', 'agent-attachment-name', f.name));
    }
    const remove = el('button', 'agent-attachment-remove', '×');
    remove.type = 'button';
    remove.setAttribute('aria-label', 'Remove ' + f.name);
    remove.onclick = () => agentComposerRemoveAttachment(state.sessionId, f.key);
    chip.appendChild(remove);
    tray.appendChild(chip);
  }
}

// The model's effort levels and whether it has Auto mode, from the catalog.
function agentComposerModelInfo(options, model) {
  const list = (options && Array.isArray(options.models)) ? options.models : [];
  return list.find((m) => m.value === model || (m.resolved_model && m.resolved_model === model)) || null;
}

// None chosen: the agent's default model and effort (older crowd: no value).
function agentComposerModelIsDefault(o) {
  return o.model_default != null ? !!o.model_default : !o.model;
}
function agentComposerEffortIsDefault(o) {
  return o.effort_default != null ? !!o.effort_default : !o.effort;
}

// `claude-opus-5-6` → `Opus 5.6`, a dated id too; '' for anything else.
function agentComposerClaudeName(id) {
  const m = /^claude-([a-z]+)-(\d{1,2})(?:-(\d{1,2}))?(?!\d)/i.exec(id);
  if (!m) return '';
  return m[1].charAt(0).toUpperCase() + m[1].slice(1) + ' ' + m[2] + (m[3] ? '.' + m[3] : '')
    + (/\[1m\]$/i.test(id) ? ' (1M)' : '');
}

// The model the session runs on, by name and version (`Opus 5.6`); '' while
// crowd can't say, which a list's own `default` row doesn't either.
function agentComposerModelName(o) {
  if (!o || !o.model || o.model === 'default') return '';
  const name = agentComposerClaudeName(o.model);
  if (name) return name;
  const row = (Array.isArray(o.models) ? o.models : [])
    .find((m) => m.value !== 'default' && (m.value === o.model || m.resolved_model === o.model));
  // An alias (`opus`) by the model it runs now.
  return (row && (agentComposerClaudeName(row.resolved_model || '') || row.display_name)) || o.model;
}

// A default is in effect that crowd couldn't name: a change to it waits for
// the turn to end, say.
function agentComposerDefaultUnnamed(o) {
  if (!o) return false;
  const levels = Array.isArray(o.effort_levels) ? o.effort_levels : [];
  return (agentComposerModelIsDefault(o) && !agentComposerModelName(o))
    || (agentComposerEffortIsDefault(o) && levels.length > 0 && !o.effort);
}

// 84000 → "84k", 1000000 → "1M", 1500 → "1.5k".
function agentComposerTokens(n) {
  if (typeof n !== 'number' || !Number.isFinite(n)) return '';
  const fmt = (v) => (v >= 100 || Number.isInteger(v) ? String(Math.round(v)) : String(Math.round(v * 10) / 10));
  if (n >= 1e6) return fmt(n / 1e6) + 'M';
  if (n >= 1e3) return fmt(n / 1e3) + 'k';
  return String(n);
}

// '' below 80 %, 'warn' from 80 %, 'danger' from 90 %.
function agentComposerMeterTone(used, max) {
  if (!max || typeof used !== 'number') return '';
  const pct = used / max;
  if (pct >= AGENT_METER_DANGER) return 'danger';
  if (pct >= AGENT_METER_WARN) return 'warn';
  return '';
}

function agentComposerRenderMeter(state, s) {
  const meter = document.getElementById('agent-meter');
  if (!meter) return;
  const runnerCtx = (s.agent_runner && s.agent_runner.context) || null;
  const usage = state.usage || runnerCtx;
  const held = agentComposerFor(state.sessionId);
  const used = usage && typeof usage.used_tokens === 'number' ? usage.used_tokens : null;
  const max = (usage && usage.window_tokens) || (runnerCtx && runnerCtx.window_tokens)
    || (held.options && held.options.context_window) || null;
  const model = (s.agent_runner && s.agent_runner.model)
    || (held.options && (agentComposerModelName(held.options) || held.options.model_display_name)) || '';
  const sig = [used, max, model, state.meterOpen].join('|');
  if (state.sigs.meter === sig) return;
  state.sigs.meter = sig;
  meter.textContent = '';
  meter.hidden = used == null;
  if (used == null) return;
  const pct = max ? Math.min(1, used / max) : 0;
  const tone = agentComposerMeterTone(used, max);
  meter.classList.toggle('tone-warn', tone === 'warn');
  meter.classList.toggle('tone-danger', tone === 'danger');
  const label = agentComposerTokens(used) + (max ? ' / ' + agentComposerTokens(max) : '');
  const detail = used.toLocaleString('en-US') + (max ? ' of ' + max.toLocaleString('en-US') + ' tokens ('
    + Math.round(pct * 100) + '%)' : ' tokens') + (model ? ' · ' + model : '');
  meter.title = 'Context: ' + detail;
  meter.setAttribute('aria-label', 'Context used: ' + detail);
  const NS = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(NS, 'svg');
  svg.setAttribute('class', 'agent-meter-ring');
  svg.setAttribute('viewBox', '0 0 20 20');
  svg.setAttribute('aria-hidden', 'true');
  const r = 8;
  const c = 2 * Math.PI * r;
  const track = document.createElementNS(NS, 'circle');
  track.setAttribute('class', 'agent-meter-track');
  track.setAttribute('cx', '10'); track.setAttribute('cy', '10'); track.setAttribute('r', String(r));
  const fill = document.createElementNS(NS, 'circle');
  fill.setAttribute('class', 'agent-meter-fill');
  fill.setAttribute('cx', '10'); fill.setAttribute('cy', '10'); fill.setAttribute('r', String(r));
  fill.setAttribute('stroke-dasharray', (c * pct).toFixed(2) + ' ' + c.toFixed(2));
  fill.setAttribute('transform', 'rotate(-90 10 10)');
  svg.appendChild(track);
  svg.appendChild(fill);
  meter.appendChild(svg);
  meter.appendChild(el('span', 'agent-meter-label', label));
  if (state.meterOpen) {
    const pop = el('div', 'agent-meter-pop', detail);
    pop.setAttribute('role', 'status');
    meter.appendChild(pop);
  }
}

// ---------------------------------------------------------------------------
// The DOM (agent-view.js ensureAgentDom calls this once)
// ---------------------------------------------------------------------------

function agentComposerMount(root, form, input, send) {
  const queue = el('div', 'agent-queue');
  queue.id = 'agent-queue';
  queue.hidden = true;
  queue.setAttribute('aria-label', 'Queued messages');
  const banner = el('div', 'agent-stop-banner');
  banner.id = 'agent-stop-banner';
  banner.setAttribute('role', 'alert');
  banner.hidden = true;
  const tray = el('div', 'agent-attachments');
  tray.id = 'agent-attachments';
  tray.hidden = true;
  root.insertBefore(queue, form);
  root.insertBefore(banner, form);
  // What the video lacks (new-box-record.js).
  const videoNote = el('div', 'nb-video-note');
  videoNote.setAttribute('role', 'status');
  videoNote.hidden = true;
  root.insertBefore(dictationNote(), form);
  // The one message box (composer-box.js).
  const { box, bar, end } = composerBox(input);
  box.insertBefore(dictationHeard(), bar);
  box.insertBefore(tray, bar);
  box.insertBefore(videoNote, bar);
  form.appendChild(box);

  // Attach: a hidden file input behind a button, the way a phone adds one.
  const file = document.createElement('input');
  file.type = 'file';
  file.multiple = true;
  file.id = 'agent-file';
  file.hidden = true;
  file.onchange = () => {
    const picked = [...(file.files || [])];
    file.value = '';
    if (picked.length) agentComposerAddFiles(picked);
  };
  const attach = composerTool('nb-attach', 'paperclip', 'Attach images or files',
    'Attach images or files. You can also drop or paste them.');
  attach.id = 'agent-attach';
  attach.onclick = () => file.click();

  const meter = el('button', 'agent-meter');
  meter.type = 'button';
  meter.id = 'agent-meter';
  meter.hidden = true;
  meter.onclick = () => {
    if (!agentComposerOpenState) return;
    agentComposerOpenState.meterOpen = !agentComposerOpenState.meterOpen;
    agentComposerRender();
  };

  const stop = el('button', 'compose-send agent-stop');
  stop.type = 'button';
  stop.id = 'agent-stop';
  stop.hidden = true;
  stop.onclick = () => agentComposerStopClick();

  const draft = () => (agentComposerOpenState ? agentComposerFor(agentComposerOpenState.sessionId) : null);
  for (const tool of [file, attach, dictationControl(draft), newBoxRecordControl(draft)]) bar.insertBefore(tool, end);
  agentModelPickerMount(agentSessionPicker);
  end.append(meter, agentSessionPicker.button, send, stop);
  form.appendChild(agentSessionPicker.box);
  // The `/` menu (agent-slash.js): its keys are caught on the form, ahead of
  // the box's own.
  if (typeof agentSlashMount === 'function') agentSlashMount(form, input);

  // ⌘/Ctrl-click queues; a plain click steers (or sends, idle).
  send.addEventListener('click', (e) => {
    e.preventDefault();
    sendAgentMessage({ queue: !!(e.metaKey || e.ctrlKey) });
  });
  input.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && (e.metaKey || e.ctrlKey) && !e.isComposing) {
      e.preventDefault();
      e.stopImmediatePropagation();
      sendAgentMessage({ queue: true });
    }
  }, true);
  input.addEventListener('input', (e) => { agentComposerTyped(input, e); agentComposerRender(); });
  input.addEventListener('paste', (e) => {
    if (!agentComposerTakesFiles(agentView)) return;
    const files = agentComposerClipboardFiles(e.clipboardData);
    if (!files.length) return;
    e.preventDefault();
    agentComposerAddFiles(files);
  });
  // A subagent's thread has no composer (crow#1629): a drop there is ignored.
  const inThread = () => typeof agentThreadShown === 'function' && agentThreadShown();
  root.addEventListener('dragover', (e) => {
    if (inThread() || !agentComposerTakesFiles(agentView)) return;
    if (e.dataTransfer && [...(e.dataTransfer.types || [])].includes('Files')) e.preventDefault();
  });
  root.addEventListener('drop', (e) => {
    if (inThread() || !agentComposerTakesFiles(agentView)) return;
    const files = e.dataTransfer ? [...(e.dataTransfer.files || [])] : [];
    if (!files.length) return;
    e.preventDefault();
    agentComposerAddFiles(files);
  });
}

// The operator types to an agent that crowd stopped to save memory: tell crowd,
// which starts it now, so the seconds its start-up takes are over by the time
// they press Send (`warm-agent`). Only keys typed here count, from the second
// one on: an `input` the browser marks as typed, which adds a character or two.
// So a restored draft, a stray key, a paste, dictation, autofill and what the
// page puts in the box itself start nothing, and neither does a `/` command
// still being picked. Said at most once a minute while they type on, which
// keeps the agent up for them. crowd decides whether anything starts. A failure
// is silent: the send starts the agent itself and says what went wrong.
const AGENT_TYPING_EVERY_MS = 60_000;
const AGENT_TYPED_INPUT = new Set(['insertText', 'insertCompositionText', 'insertLineBreak']);
const agentTypingSaidAt = new Map();
// The keys typed since the box was last empty or changed session, and the
// length of its text then.
let agentTyped = { sessionId: null, keys: 0, length: 0 };
function agentComposerTyped(input, e) {
  const view = agentView;
  if (!view || view.composerMode === 'question') return;
  const length = input.value.length;
  const text = input.value.trim();
  // A session just opened: its draft was there before this key.
  if (agentTyped.sessionId !== view.sessionId) agentTyped = { sessionId: view.sessionId, keys: 0, length: length - 1 };
  // One character or none: a new message, also after a send emptied the box.
  const fresh = text.length < 2;
  const grew = length - (fresh ? 0 : agentTyped.length);
  const typed = !!text && AGENT_TYPED_INPUT.has(e.inputType) && grew >= 1 && grew <= 2;
  agentTyped.length = length;
  agentTyped.keys = (fresh ? 0 : agentTyped.keys) + (typed ? 1 : 0);
  if (!typed || fresh || agentTyped.keys < 2 || /^\/\S*$/.test(text)) return;
  if (agentComposerTurnRunning(view, agentComposerRow(view.sessionId))) return;
  const last = agentTypingSaidAt.get(view.sessionId);
  if (last && Date.now() - last < AGENT_TYPING_EVERY_MS) return;
  agentTypingSaidAt.set(view.sessionId, Date.now());
  rpc('warm-agent', { session_id: view.sessionId }).catch(() => {});
}

function agentComposerToggleSheet(open) {
  const state = agentComposerOpenState;
  if (!state) return;
  const next = typeof open === 'boolean' ? open : !state.sheetOpen;
  if (next === state.sheetOpen) return;
  state.sheetOpen = next;
  if (next) {
    agentSessionPickerOpened(state);
    agentComposerLoadOptions(state.sessionId, true);
  }
  agentComposerRender();
  if (next) agentModelPickerFocus(agentSessionPicker);
}

function agentComposerClipboardFiles(data) {
  if (!data) return [];
  const files = [...(data.files || [])];
  if (files.length) return files;
  const out = [];
  for (const item of [...(data.items || [])]) {
    if (item && item.kind === 'file' && typeof item.getAsFile === 'function') {
      const f = item.getAsFile();
      if (f) out.push(f);
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Sending (agent-view.js sendAgentMessage asks for these)
// ---------------------------------------------------------------------------

// What `send` carries besides the text: a command id, the mode, and the
// uploaded files' names. `blocked` while a file is still uploading.
function agentComposerSendParams(view, opts) {
  const s = agentComposerRow(view.sessionId);
  const held = agentComposerFor(view.sessionId);
  if (agentComposerWaits(held)) return { blocked: true };
  // A recording's transcript and stills go beside it.
  const names = held.attachments.flatMap((a) => [a.name].concat(a.extras || []));
  const params = { command_id: agentComposerNewId() };
  if (agentComposerTurnRunning(view, s)) {
    // Steering needs the agent free to take it: with a request open it queues.
    // A harness that can do neither takes the message once its turn ends.
    const mode = agentComposerRunningMode(view, s, !!(opts && opts.queue));
    if (!mode) return { blocked: true };
    params.mode = mode;
  }
  if (names.length) params.attachments = names;
  return { params, attachments: names };
}

// What the composer would send now: agent-requests.js refuses approval
// feedback while there are any (crow#1630).
function agentComposerAttachments(view) {
  return view ? agentComposerFor(view.sessionId).attachments.slice() : [];
}

// The send went: the tray empties, and a queued message shows at once.
function agentComposerSent(view, extra, result) {
  const held = agentComposerFor(view.sessionId);
  if (extra && extra.attachments && extra.attachments.length) {
    const sent = new Set(extra.attachments);
    for (const a of held.attachments) if (sent.has(a.name)) agentComposerRevoke(a);
    held.attachments = held.attachments.filter((a) => !sent.has(a.name));
  }
  if (result && result.queued && result.queue_id) {
    const s = agentComposerRow(view.sessionId);
    const q = s.agent_queue || { paused: false, pause_reason: null, entries: [] };
    if (!q.entries.some((e) => e.id === result.queue_id)) {
      s.agent_queue = Object.assign({}, q, { entries: q.entries.concat([{
        id: result.queue_id, position: q.entries.length + 1, text: extra && extra.text || '',
        attachments: extra && extra.attachments || [], queued_at: new Date(Date.now()).toISOString(),
      }]) });
    }
  }
  agentComposerRender();
}

// ---------------------------------------------------------------------------
// Stop and Force stop
// ---------------------------------------------------------------------------

async function agentComposerStopClick() {
  const state = agentComposerOpenState;
  if (!state || state.stopInFlight) return;
  // A double click lands twice: the second within 500 ms of the first does nothing.
  if (state.stopLandedAt && Date.now() - state.stopLandedAt < AGENT_STOP_REPEAT_MS) return;
  const firstStop = !state.stop;
  if (!state.stop) state.stop = { requested_at: new Date(Date.now()).toISOString() };
  state.stopInFlight = true;
  agentComposerRender();
  const commandId = agentComposerNewId();
  let stopped = false;
  try {
    await rpc('interrupt', { session_id: state.sessionId, command_id: commandId });
    stopped = true;
  } catch (e) {
    agentComposerError('Couldn’t stop: ' + ((e && e.message) || String(e)));
    if (agentComposerOpenState === state) state.stop = null;
  } finally {
    state.stopInFlight = false;
    state.stopLandedAt = Date.now();
  }
  agentComposerRender();
  if (stopped && firstStop) await agentComposerOfferChildStop(state.sessionId, commandId);
}

// crow#1831: the children `spawn-child` started from this session whose turn
// runs, which its Stop offers to stop too. A `spawn-child` child's row has
// `notify_parent` true or false; a session that only records its parent has
// null, and is never asked about. SDK children only: `interrupt` stops nothing
// else.
function agentComposerWorkingChildren(parentId) {
  if (typeof sessions === 'undefined' || !Array.isArray(sessions)) return [];
  const id = String(parentId).toLowerCase();
  return sessions.filter((c) => c && c.parent_session_id && String(c.parent_session_id).toLowerCase() === id
    && typeof c.notify_parent === 'boolean'
    && c.status !== 'completed' && c.status !== 'archived'
    && c.agent_runtime === 'sdk' && agentComposerTurnRunning(null, c));
}

function agentComposerChildCount(n) {
  return n === 1 ? '1 child' : n + ' children';
}

// The parent's Stop went out as always; then, when some of its children are
// working, ask whether they stop too. Stop all sends the parent's interrupt
// again under the same command id with `with_children`: crowd and the runner
// apply a repeat once, so a turn the parent started since keeps running.
// Only this one, Esc or a click outside leaves them running.
async function agentComposerOfferChildStop(parentId, commandId) {
  const children = agentComposerWorkingChildren(parentId);
  if (!children.length || typeof modalDialog !== 'function') return;
  const count = agentComposerChildCount(children.length);
  const all = await modalDialog({
    title: 'Also stop its ' + count + '?',
    body: 'Still working: ' + children.map((c) => c.name || c.id).join(', ') + '.',
    okLabel: 'Stop all',
    cancelLabel: 'Only this one',
  });
  if (!all) return;
  try {
    const res = await rpc('interrupt', { session_id: parentId, command_id: commandId, with_children: true });
    const failed = ((res && res.children) || []).filter((c) => c && c.outcome === 'error');
    if (failed.length) {
      agentComposerError('Couldn’t stop ' + failed.map((c) => c.name || c.session_id).join(', ')
        + ': ' + (failed[0].error || 'the runtime didn’t take it'));
    }
  } catch (e) {
    agentComposerError('Couldn’t stop its children: ' + ((e && e.message) || String(e)));
  }
}

async function agentComposerForceStop() {
  const state = agentComposerOpenState;
  if (!state || state.forcing) return;
  state.forcing = true;
  const now = new Date(Date.now()).toISOString();
  state.stop = Object.assign({ requested_at: now }, state.stop || {}, { force_requested_at: now });
  agentComposerRender();
  try {
    await rpc('interrupt', { session_id: state.sessionId, force: true, command_id: agentComposerNewId() });
  } catch (e) {
    agentComposerError('Couldn’t force stop: ' + ((e && e.message) || String(e)));
    if (agentComposerOpenState === state) {
      state.forcing = false;
      if (state.stop) delete state.stop.force_requested_at;
    }
  }
  agentComposerRender();
}

function agentComposerError(message) {
  const view = typeof agentView !== 'undefined' ? agentView : null;
  if (!view) return;
  view.sendError = message;
  if (typeof renderAgentSendState === 'function') renderAgentSendState();
}

// ---------------------------------------------------------------------------
// The queue
// ---------------------------------------------------------------------------

// crowd answers every queue verb with the queue after it.
function agentComposerApplyQueue(sessionId, result) {
  if (!result || !Array.isArray(result.entries)) return;
  const s = agentComposerRow(sessionId);
  s.agent_queue = { paused: !!result.paused, pause_reason: result.pause_reason || null, entries: result.entries };
}

async function agentComposerQueueAction(method, id) {
  const state = agentComposerOpenState;
  if (!state) return null;
  const sessionId = state.sessionId;
  const params = { session_id: sessionId, command_id: agentComposerNewId() };
  if (id) params.id = id;
  try {
    const result = await rpc(method, params);
    agentComposerApplyQueue(sessionId, result);
    agentComposerRender();
    return result;
  } catch (e) {
    agentComposerError('Couldn’t ' + (method === 'queue-remove' ? 'remove' : 'send') + ' the queued message: '
      + ((e && e.message) || String(e)));
    return null;
  }
}

// Take the entry out of the queue and put it back in the composer.
async function agentComposerQueueEdit(id) {
  const state = agentComposerOpenState;
  if (!state) return;
  const sessionId = state.sessionId;
  const result = await agentComposerQueueAction('queue-remove', id);
  if (!result || !result.removed || !result.entry || agentComposerOpenState !== state) return;
  const input = document.getElementById('agent-input');
  if (input) {
    const text = result.entry.text || '';
    input.value = input.value.trim() ? input.value.replace(/\s+$/, '') + '\n' + text : text;
    if (typeof agentAutosize === 'function') agentAutosize(input);
    if (typeof agentDrafts !== 'undefined') agentDrafts.set(sessionId, input.value);
    try { input.focus({ preventScroll: true }); } catch (_) { /* ignore */ }
  }
  const held = agentComposerFor(sessionId);
  for (const name of result.entry.attachments || []) {
    if (held.attachments.some((a) => a.name === name)) continue;
    held.attachments.push({
      key: agentComposerNewId(), name, status: 'ready', image: /\.(png|jpe?g|gif|webp)$/i.test(name),
      src: '/artifacts/' + encodeURIComponent(sessionId) + '/' + encodeURIComponent(name),
    });
  }
  agentComposerRender();
}

// ---------------------------------------------------------------------------
// Options
// ---------------------------------------------------------------------------

// Read the session's options once per runner, and again when crowd's row
// says they changed (another browser, the CLI) or `force`.
async function agentComposerLoadOptions(sessionId, force) {
  const held = agentComposerFor(sessionId);
  const s = agentComposerRow(sessionId);
  const r = s.agent_runner || {};
  // The model Claude Code reports means it runs: crowd can read its list.
  // A default crowd couldn't name yet is asked for again as turns start and end.
  const sigFor = (o) => JSON.stringify([s.agent_options || null, r.runner_id || null, !!r.connected, r.model || null,
    agentComposerDefaultUnnamed(o) ? r.turn_state || null : null]);
  const sig = sigFor(held.options);
  if (held.optionsLoading || (!force && held.options && held.optionsSig === sig)) return;
  held.optionsLoading = true;
  try {
    const result = await rpc('get-agent-options', { session_id: sessionId });
    if (result && Array.isArray(result.models)) {
      held.options = result;
      held.optionsSig = sigFor(result);
    }
  } catch (_) {
    // A terminal session, or crowd without the verb: no pickers.
  } finally {
    held.optionsLoading = false;
  }
  if (agentComposerOpenState && agentComposerOpenState.sessionId === sessionId) agentComposerRender();
}

// A session row moved (list-sessions): options that changed elsewhere reload.
function agentComposerOnSessions() {
  const state = agentComposerOpenState;
  if (!state) return;
  agentComposerLoadOptions(state.sessionId, false);
  agentComposerRender();
}

async function agentComposerSetOption(change) {
  const state = agentComposerOpenState;
  if (!state) return;
  const sessionId = state.sessionId;
  const held = agentComposerFor(sessionId);
  const o = held.options || {};
  // Shown at once: the model's effort levels and whether it offers Auto.
  if (change.model) {
    // `default`: Claude Code's default model, its `default` row if listed.
    const reset = change.model === 'default';
    const info = agentComposerModelInfo(o, change.model);
    const levels = info && Array.isArray(info.supported_effort_levels) ? info.supported_effort_levels : [];
    // Auto follows the model unless crowd says it doesn't (Codex: crow#1872).
    const auto = o.auto_per_model === false || !!(info && info.supports_auto_mode);
    // The effort stays only if the new model offers it, as crowd decides.
    const keep = !agentComposerEffortIsDefault(o) && levels.includes(o.effort);
    held.options = Object.assign({}, o, {
      model: reset && !info ? null : change.model,
      model_display_name: info ? info.display_name : (reset ? null : change.model),
      model_default: reset,
      effort_levels: levels,
      effort: keep ? o.effort : null,
      effort_default: !keep,
      permission_modes: (o.permission_modes || []).filter((m) => m.value !== 'auto' || auto),
    });
    // Only a harness whose Auto follows the model gets it here: otherwise
    // crowd's list is the harness's modes (crow#1873).
    if (info && o.auto_per_model !== false && Array.isArray(o.permission_modes) && auto
      && !o.permission_modes.some((m) => m.value === 'auto')) {
      held.options.permission_modes = o.permission_modes.concat([{
        value: 'auto', label: 'Auto',
        description: 'Approves routine actions automatically and asks before riskier ones.',
      }]);
    }
  }
  if (change.effort) {
    const reset = change.effort === 'default';
    held.options = Object.assign({}, held.options || o, { effort: reset ? null : change.effort, effort_default: reset });
  }
  if (change.permission_mode) held.options = Object.assign({}, held.options || o, { permission_mode: change.permission_mode });
  if (change.ultracode != null) held.options = Object.assign({}, held.options || o, { ultracode: change.ultracode });
  held.optionsNote = null;
  agentComposerRender();
  try {
    const result = await rpc('set-agent-options',
      Object.assign({ session_id: sessionId, command_id: agentComposerNewId() }, change));
    if (result) {
      // What the session keeps: none chosen is the default.
      held.options = Object.assign({}, held.options, {
        model: result.model != null ? result.model : held.options.model,
        model_default: result.model == null,
        effort: result.effort != null ? result.effort : (held.options.effort_default ? held.options.effort : null),
        effort_default: result.effort == null,
        permission_mode: result.permission_mode || held.options.permission_mode,
      });
      const mode = (held.options.permission_modes || []).find((m) => m.value === held.options.permission_mode);
      if (mode) held.options.permission_mode_label = mode.label;
      // An effort a new model lacks went back to the default, a change saved
      // without checking (the session's Claude Code isn't running), and when
      // it applies.
      const notes = [result.note, result.warning, result.applied === 'after_turn' ? 'Applies when this turn ends.' : null]
        .filter(Boolean).map(String);
      held.optionsNote = notes.length ? notes.join(' ') : null;
    }
    // Claude Code decides whether ultracode is on: another model may lack it.
    if (change.ultracode != null || (change.model && o.ultracode)) {
      await agentComposerLoadOptions(sessionId, true);
      if ((change.ultracode || o.ultracode) && change.ultracode !== false && held.options.ultracode === false) {
        held.optionsNote = 'Claude Code has Ultracode off: this model or its settings don’t allow it.';
      }
    }
  } catch (e) {
    agentComposerError('Couldn’t change the options: ' + ((e && e.message) || String(e)));
    agentComposerLoadOptions(sessionId, true);
  }
  agentComposerRender();
}

// ---------------------------------------------------------------------------
// Attachments
// ---------------------------------------------------------------------------

function agentComposerRevoke(a) {
  if (a && a.blob && typeof URL !== 'undefined' && typeof URL.revokeObjectURL === 'function') {
    try { URL.revokeObjectURL(a.blob); } catch (_) { /* ignore */ }
  }
}

function agentComposerRemoveAttachment(sessionId, key) {
  newBoxRecordDiscard(key);
  const held = agentComposerFor(sessionId);
  const gone = held.attachments.find((a) => a.key === key);
  agentComposerRevoke(gone);
  held.attachments = held.attachments.filter((a) => a.key !== key);
  agentComposerRender();
}

// Upload each file to the session's artifact folder, showing it at once.
// Every route that attaches comes here (the picker, a paste or a drop on the
// composer, a paste anywhere on the page, composer-focus.js), so a harness
// that takes no images as content (crow#1873) gets none by any of them.
async function agentComposerAddFiles(files) {
  const state = agentComposerOpenState;
  if (!state) return;
  if (!agentComposerTakesFiles(agentView)) return;
  const sessionId = state.sessionId;
  const held = agentComposerFor(sessionId);
  const failures = [];
  await Promise.all(files.map(async (picked) => {
    const file = typeof convertHeicToJpeg === 'function' ? await convertHeicToJpeg(picked) : picked;
    const name = file.name || 'file';
    if (typeof file.size === 'number' && file.size > artifactUploadLimit(name)) {
      failures.push({ name, reason: overUploadLimitReason(name) });
      return;
    }
    const image = /^image\//i.test(file.type || '');
    let blob = null;
    if (image && typeof URL !== 'undefined' && typeof URL.createObjectURL === 'function') {
      try { blob = URL.createObjectURL(file); } catch (_) { blob = null; }
    }
    const entry = { key: agentComposerNewId(), name, status: 'uploading', image, blob, src: blob };
    held.attachments.push(entry);
    agentComposerRender();
    try {
      const res = await fetch('/artifacts/' + encodeURIComponent(sessionId), {
        method: 'POST',
        headers: {
          'Content-Type': file.type || 'application/octet-stream',
          'X-Filename': encodeURIComponent(name),
        },
        body: file,
        credentials: 'same-origin',
      });
      if (!res.ok) throw new Error(typeof uploadFailureReason === 'function' ? uploadFailureReason(res.status, name) : 'HTTP ' + res.status);
      const data = await res.json();
      if (!data || !data.name) throw new Error('the server returned no name');
      entry.name = data.name;
      entry.status = 'ready';
      if (!entry.src && image && data.url) entry.src = data.url;
    } catch (e) {
      failures.push({ name, reason: (e && e.message) || 'network error' });
      agentComposerRevoke(entry);
      held.attachments = held.attachments.filter((a) => a !== entry);
    }
    if (agentComposerOpenState && agentComposerOpenState.sessionId === sessionId) agentComposerRender();
  }));
  if (failures.length && typeof reportUploadFailures === 'function') reportUploadFailures(failures);
}
