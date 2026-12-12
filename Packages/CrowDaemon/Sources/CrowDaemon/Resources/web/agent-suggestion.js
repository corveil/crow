'use strict';
// Crow web UI — the SDK view's suggested next message (crow#1734). After a
// turn Claude Code may guess what the operator sends next; the runtime sends
// it as `suggestion.updated`, and crowd keeps the latest on the session's
// status row until a turn starts, so a snapshot brings it back on reload.
//
// While the agent is idle and the box is empty, the composer shows it grayed
// out in place of its placeholder:
//   - Tab, or → (the caret is at the end of an empty box), puts it in the box
//     as real text to edit or send;
//   - Option+click (Alt+click elsewhere) on it does the same;
//   - on a touch screen, a "Use suggestion" chip above the box does. It
//     floats over the bottom of the log, so showing or hiding it moves
//     nothing (crow#1751);
//   - typing anything else hides it for good (that suggestion: a later
//     turn's still shows, even in the same words);
//   - Enter sends what is in the box, so a suggestion not taken never goes.
// A new turn, a sent message or a new conversation (`/clear`) drops it.
// Settings → General's "Suggest your next message" off
// (`uiConfig.sdkPromptSuggestions`) hides it at once; a runner stops asking
// for suggestions when it next starts.
//
// agent-view.js keeps `view.suggestion` from the stream; agent-composer.js's
// render calls `agentSuggestionRender` last, after agent-requests.js has set
// the placeholder for the composer's mode.

// Per session: the key (`agentSuggestionKey`) of the suggestion the operator
// took or typed over, so it stays hidden when the box is emptied again.
const agentSuggestionDismissed = new Map();
// The placeholder this file put in the box, or null while it shows none.
let agentSuggestionShown = null;
// The key of the suggestion that placeholder is, or null.
let agentSuggestionShownKey = null;

// `{text, turn_id}` from an event payload or the status row, or null.
function agentSuggestionOf(p) {
  if (!p || typeof p.text !== 'string' || !p.text.trim()) return null;
  return { text: p.text, turn_id: typeof p.turn_id === 'string' ? p.turn_id : null };
}

// One suggestion, not its words: the turn it follows and its text. A later
// turn's suggestion shows even when it says the same thing ("Run the
// tests"). The status row keeps the turn, so a snapshot gives the same key.
function agentSuggestionKey(s) {
  return (s.turn_id || '') + '\n' + s.text;
}

// The setting, as loadUIConfig (rpc.js) read it: on unless it says off.
function agentSuggestionsOn() {
  return !(typeof uiConfig !== 'undefined' && uiConfig && uiConfig.sdkPromptSuggestions === false);
}

// The suggestion the composer shows now, or null.
function agentSuggestionVisible(view, input) {
  if (!view || !input || !view.suggestion || !agentSuggestionsOn()) return null;
  const text = view.suggestion.text;
  if (input.value !== '' || view.sending) return null;
  if (agentSuggestionDismissed.get(view.sessionId) === agentSuggestionKey(view.suggestion)) return null;
  // A subagent's thread has no composer (crow#1629).
  if (typeof agentThreadShown === 'function' && agentThreadShown()) return null;
  // An approval or a question owns the box (agent-requests.js).
  if (typeof agentComposerState === 'function' && agentComposerState(view).mode !== 'message') return null;
  const s = typeof agentComposerRow === 'function' ? agentComposerRow(view.sessionId) : {};
  if (typeof agentComposerTurnRunning === 'function' && agentComposerTurnRunning(view, s)) return null;
  if (typeof agentComposerRequestPending === 'function' && agentComposerRequestPending(view, s)) return null;
  return text;
}

function agentSuggestionHint() {
  const mac = typeof agentComposerIsMac === 'function' ? agentComposerIsMac() : false;
  return 'Suggested next message. Tab or ' + (mac ? '⌥-click' : 'Alt+click') + ' to use it.';
}

// Shows or hides the suggestion: the placeholder, its hint, its height and,
// on a touch screen, the chip.
function agentSuggestionRender() {
  const view = typeof agentView !== 'undefined' ? agentView : null;
  const input = document.getElementById('agent-input');
  const chip = document.getElementById('agent-suggestion-chip');
  if (!input) return;
  const text = agentSuggestionVisible(view, input);
  if (text) {
    if (input.placeholder !== text) input.placeholder = text;
    input.classList.add('agent-input-suggested');
    const hint = agentSuggestionHint();
    if (input.title !== hint) input.title = hint;
    agentSuggestionShown = text;
    agentSuggestionShownKey = agentSuggestionKey(view.suggestion);
    // Every time: the view's own sizing (a send, a session opening) fits
    // the box to its empty value.
    agentSuggestionFit(input, text);
  } else if (agentSuggestionShown !== null) {
    // Only what this file set: a request's mode may have set its own.
    if (input.placeholder === agentSuggestionShown) input.placeholder = typeof AGENT_PLACEHOLDER === 'string' ? AGENT_PLACEHOLDER : 'Message the agent…';
    input.classList.remove('agent-input-suggested');
    input.removeAttribute('title');
    agentSuggestionShown = null;
    agentSuggestionShownKey = null;
    if (typeof agentAutosize === 'function') agentAutosize(input);
  }
  const showChip = !!(text && typeof agentCoarsePointer === 'function' && agentCoarsePointer());
  if (chip) {
    if (showChip) agentSuggestionPlaceChip(chip);
    chip.hidden = !showChip;
  }
}

// The chip floats just above whatever sits under the log (the status line,
// the tray, the box), over the log's last lines like "↓ Latest": in the
// layout, hiding it on the first keystroke moved the log (crow#1751).
function agentSuggestionPlaceChip(chip) {
  const root = document.getElementById('agent-view');
  const log = document.getElementById('agent-log');
  if (!root || !log) return;
  const below = Math.max(0, Math.round(root.getBoundingClientRect().bottom - log.getBoundingClientRect().bottom));
  const bottom = (below + 8) + 'px';
  if (chip.style.bottom !== bottom) chip.style.bottom = bottom;
}

// The box grows to show the whole suggestion, as it would for typed text.
// Measured on a hidden copy (composer-viewport.js), so the box doesn't
// collapse under the log.
function agentSuggestionFit(input, text) {
  if (typeof composerFitHeight === 'function') { composerFitHeight(input, text); return; }
  input.value = text;
  const height = Math.min(input.scrollHeight, 160);
  input.value = '';
  if (height > 0) input.style.height = height + 'px';
}

// Puts the shown suggestion in the box as real text, the caret at its end.
// Returns false when none shows.
function agentSuggestionAccept() {
  const view = typeof agentView !== 'undefined' ? agentView : null;
  const input = document.getElementById('agent-input');
  const text = agentSuggestionVisible(view, input);
  if (!text) return false;
  // Taken: emptying the box again doesn't bring it back.
  agentSuggestionDismissed.set(view.sessionId, agentSuggestionKey(view.suggestion));
  input.value = text;
  // The box's own listeners save the draft, size it and render the composer.
  input.dispatchEvent(new Event('input', { bubbles: true }));
  try { input.focus(); } catch (_) { /* jsdom without layout */ }
  try { input.setSelectionRange(text.length, text.length); } catch (_) { /* not focusable yet */ }
  agentSuggestionRender();
  return true;
}

// The operator sent a message: the suggestion was for it, whatever it said.
function agentSuggestionSent(view) {
  if (!view) return;
  view.suggestion = null;
  agentSuggestionRender();
}

// The setting changed (loadUIConfig, rpc.js): show or hide at once.
function agentSuggestionSync() {
  agentSuggestionRender();
}

function agentSuggestionMount(root, composer, input) {
  const chip = el('button', 'agent-suggestion-chip', 'Use suggestion');
  chip.type = 'button';
  chip.id = 'agent-suggestion-chip';
  chip.hidden = true;
  chip.setAttribute('aria-label', 'Use the suggested message');
  chip.onclick = () => agentSuggestionAccept();
  root.insertBefore(chip, composer);

  // Ahead of the box's other handlers and the `/` menu's (both on the composer).
  input.addEventListener('keydown', (e) => {
    if (e.isComposing || e.altKey || e.metaKey || e.ctrlKey || e.shiftKey) return;
    if (e.key !== 'Tab' && e.key !== 'ArrowRight') return;
    if (!agentSuggestionAccept()) return;
    e.preventDefault();
    e.stopImmediatePropagation();
  }, true);
  input.addEventListener('click', (e) => {
    if (!e.altKey) return;
    if (agentSuggestionAccept()) e.preventDefault();
  });
  // Typing over it hides it for good. On capture, so it runs before the
  // box's other input handlers render the composer and hide it.
  input.addEventListener('input', () => {
    const view = typeof agentView !== 'undefined' ? agentView : null;
    if (view && agentSuggestionShownKey !== null && input.value !== '') {
      agentSuggestionDismissed.set(view.sessionId, agentSuggestionShownKey);
    }
    agentSuggestionRender();
  }, true);
}
