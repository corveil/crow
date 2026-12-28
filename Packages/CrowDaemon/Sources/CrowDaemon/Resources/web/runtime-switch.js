'use strict';
// Crow web UI — runtime switch (crow#1624): move a work session's or a
// Manager's (crow#1634) conversation
// between the terminal and the SDK runtime. The header pill says where the
// session's agent runs now; clicking it confirms, then calls `set-runtime`.
// The conversation id never changes: the other runtime resumes it by id.
// A mid-turn refusal offers "Switch anyway", which retries with `force`.

// Sessions with a switch in flight, so a header repaint keeps the pill busy.
const runtimeSwitchBusy = new Set();

function sessionRuntime(s) {
  return s && s.agent_runtime === 'sdk' ? 'sdk' : 'terminal';
}

function runtimeLabel(runtime) {
  return runtime === 'sdk' ? 'SDK' : 'Terminal';
}

// Work sessions, reviews (crow#1635) and Managers (crow#1634) of a harness
// that switches: crowd says which (`runtime_switchable`, crow#1873), and a
// crowd older than that switched only Claude Code. The pill shows while the
// SDK runtime flag is on, or for a session already on the SDK, so it can
// always come back.
function runtimeSwitchOffered(s) {
  if (!s || (s.kind !== 'work' && s.kind !== 'review' && s.kind !== 'manager')) return false;
  if (typeof s.runtime_switchable === 'boolean') {
    if (!s.runtime_switchable) return false;
  } else if (s.agent_kind && s.agent_kind !== 'claude-code') {
    return false;
  }
  if (sessionRuntime(s) === 'sdk') return true;
  return typeof uiConfig !== 'undefined' && !!uiConfig && uiConfig.sdkRuntimeEnabled === true;
}

function runtimeSwitchTarget(s) {
  return sessionRuntime(s) === 'sdk' ? 'terminal' : 'sdk';
}

// The header pill. null when the session can't switch.
function runtimeSwitchControl(s) {
  if (!runtimeSwitchOffered(s)) return null;
  const current = sessionRuntime(s);
  const target = runtimeSwitchTarget(s);
  const busy = runtimeSwitchBusy.has(s.id);
  const b = el('button', 'runtime-pill runtime-' + current + (busy ? ' busy' : ''), '');
  b.type = 'button';
  b.disabled = busy;
  const where = current === 'sdk' ? 'the SDK runtime' : 'a terminal';
  b.title = busy
    ? 'Switching runtime…'
    : 'Runs in ' + where + '. Click to move this conversation to '
      + (target === 'sdk' ? 'the SDK runtime' : 'a terminal') + '.';
  b.setAttribute('aria-label', 'Runtime: ' + runtimeLabel(current)
    + (busy ? ' (switching)' : '. Switch to ' + runtimeLabel(target)));
  if (typeof icon === 'function') b.appendChild(icon(current === 'sdk' ? 'bolt' : 'terminal', 12));
  b.appendChild(el('span', null, busy ? 'Switching…' : runtimeLabel(current)));
  b.onclick = (ev) => {
    ev.stopPropagation();
    if (!runtimeSwitchBusy.has(s.id)) switchSessionRuntime(s, target);
  };
  return b;
}

// The session menu's entry, beside "Switch agent…". null when not offered.
function runtimeSwitchMenuItem(s) {
  if (!runtimeSwitchOffered(s)) return null;
  const target = runtimeSwitchTarget(s);
  return {
    label: target === 'sdk' ? 'Switch to SDK runtime' : 'Switch to terminal runtime',
    action: () => switchSessionRuntime(s, target),
  };
}

// Confirm, then switch. Resolves true once the session runs on `target`.
async function switchSessionRuntime(s, target) {
  const body = target === 'sdk'
    ? 'Move “' + s.name + '” to the SDK runtime? Its terminal agent closes and the SDK picks the same conversation up. Shell tabs stay open.'
    : 'Move “' + s.name + '” to a terminal? The SDK runtime stops and a terminal agent picks the same conversation up.';
  const ok = await confirmModal(body, { title: 'Switch runtime', okLabel: 'Switch' });
  if (!ok) return false;
  return runRuntimeSwitch(s, target, false);
}

async function runRuntimeSwitch(s, target, force) {
  runtimeSwitchBusy.add(s.id);
  repaintRuntimeHeader(s.id);
  let error = null;
  try {
    const params = { session_id: s.id, runtime: target };
    if (force) params.force = true;
    await rpc('set-runtime', params);
  } catch (e) {
    error = e;
  } finally {
    runtimeSwitchBusy.delete(s.id);
  }
  // Refresh even after an error: a runner that fails to start leaves the
  // session on a fresh terminal.
  await refreshAfterRuntimeSwitch(s.id);
  if (!error) return true;
  const message = (error && error.message) || String(error);
  if (!force && /mid-turn/.test(message)) {
    const why = message.replace(/,? or switch anyway with --force\.?/, '.');
    const again = await confirmModal(
      why + ' Switching anyway stops the turn where it is.',
      { title: 'Agent is mid-turn', okLabel: 'Switch anyway', danger: true });
    return again ? runRuntimeSwitch(s, target, true) : false;
  }
  alertModal('Switch runtime failed: ' + message);
  return false;
}

// As `handoffAgent` does: the sidebar, then the open session's header and tabs.
async function refreshAfterRuntimeSwitch(sessionId) {
  try { await refreshSessions(); } catch (_) { /* the next poll catches up */ }
  if (selectedId !== sessionId) return;
  repaintRuntimeHeader(sessionId);
  try { await refreshTerminals(); } catch (_) { /* ditto */ }
}

function repaintRuntimeHeader(sessionId) {
  if (selectedId !== sessionId) return;
  const s = sessions.find((x) => x.id === sessionId);
  if (s && typeof renderHeader === 'function') renderHeader(s);
}
