'use strict';
// Crow web UI — Terminal: xterm attach, wheel/touch/scrollback/reload/keys. Extracted from app.js (CROW-1155).

// ---------------------------------------------------------------------------
// Terminal (xterm.js on one /terminal WebSocket; switch windows via control frame)
// ---------------------------------------------------------------------------
let term = null;
let fitAddon = null;
let searchAddon = null;
let termWs = null;
let termSkelTimer = null; // #677: safety timeout that clears the skeleton overlay
let termReconnectDelay = 1000; // #687: backoff between reconnect attempts (ms), reset on open
// CROW-1027: id of the pending onclose auto-reconnect. Tracked so a manual
// ↻ Reload (or attachWindow) can cancel it before opening its own socket —
// otherwise the stray timer fires a SECOND attach that races the reload's on the
// shared window/term (dead-wheel double-connect hazard).
let termReconnectTimer = null;

// In-flight state for the header's ↻ Reload button (CROW-979). Module state, not
// DOM state: `refreshLive` repaints the whole detail header every 4s, so a busy
// flag parked on the button node would be wiped mid-reload — the same reason
// `ticketRefreshPending` lives out here rather than on `.tickets-refresh`.
let terminalReloadPending = false;
let terminalReloadSettleTimer = null;
// A reattach is sub-second; this only has to be long enough not to cut a slow one
// short. It exists for the case where `onopen` never comes at all (see below).
const TERMINAL_RELOAD_SETTLE_MS = 10000;

function paintTerminalReloadState() {
  if (!selectedId) return;
  const s = sessions.find((x) => x.id === selectedId);
  if (s) renderHeader(s);
}

// Repaint only when the button is actually out of date. `refreshTerminals` runs on
// paths where nothing about the button changed (add/close terminal, a background
// "terminals changed" push), and an unconditional renderHeader there would also
// drop a press on another of the header's buttons.
function syncTerminalReloadEnabled() {
  const btn = document.querySelector('#detail-header .action-btn-reload');
  if (!btn) return;
  if (btn.disabled !== (terminalReloadPending || !activeTerminal)) paintTerminalReloadState();
}

// Header ↻ Reload. `reloadTerminal()` is synchronous and returns before the new
// socket is up, so "done" is the socket opening — cleared from connectTerminalWs's
// `onopen`, which fires for this reload and for the auto-reconnect that follows a
// failed one. `onclose` retries forever with backoff, though, so a daemon that
// never comes back would leave this spinning: the settle timer is the floor under
// that. Deliberately NOT routed through attachWindow(), whose
// `win === attachedWindow` guard would make an explicit reload a no-op.
function reloadTerminalAction() {
  if (terminalReloadPending) return; // coalesce a double-tap
  // Read `activeTerminal` here rather than at render time: renderHeader runs in
  // selectSession *before* the awaited refreshTerminals that rebinds it, so the
  // value captured during a paint can be the previous session's row.
  if (!term || !activeTerminal) return; // nothing attached — the button is disabled anyway
  terminalReloadPending = true;
  clearTimeout(terminalReloadSettleTimer);
  terminalReloadSettleTimer = setTimeout(clearTerminalReloadPending, TERMINAL_RELOAD_SETTLE_MS);
  paintTerminalReloadState();
  reloadTerminalWithFreshFlags();
}

// CROW-1403: when the surface's scrollback is capped to 0 (the alt-buffer
// flag), re-read `list-terminals` before reloading. The window may have left
// the alt buffer since the last read. Reloading on the stale flag replays the
// history into a 0-line buffer, which is why Reload could not bring an earlier
// conversation back. Uncapped surfaces reload synchronously, as before.
function reloadTerminalWithFreshFlags() {
  const capped = !!(term && term.options && term.options.scrollback === 0);
  if (!capped || typeof refreshTerminals !== 'function') { reloadTerminal(); return; }
  Promise.resolve()
    .then(() => refreshTerminals())
    .catch(() => {})
    .then(() => reloadTerminal());
}

// Idempotent: `onopen` also fires for reconnects nobody asked for, and repainting
// the header on each of those would be needless churn.
function clearTerminalReloadPending() {
  if (!terminalReloadPending) return;
  clearTimeout(terminalReloadSettleTimer);
  terminalReloadSettleTimer = null;
  terminalReloadPending = false;
  paintTerminalReloadState();
}

// Skeleton loading overlay (#677): mask the artifact-prone xterm (re)attach
// window (blank/garbled grid, reflow flash, mid-paint scrollback replay) with
// the CROW-613 shimmer. Toggled via a `.loading` class on #terminal-wrap.
// Idempotent (#687): a sustained reconnect loop re-enters this per attempt, so
// no-op when already up — re-adding `.loading` would restart the shimmer and, in
// the old code, re-arm the safety auto-hide, producing the strobe. The safety
// auto-hide now lives in connectTerminalWs's `onopen` (connected-but-quiet PTY
// case only), never in the connecting/reconnecting path.
function showTerminalSkeleton() {
  const wrap = document.getElementById('terminal-wrap');
  if (!wrap || wrap.classList.contains('loading')) return;
  wrap.classList.add('loading');
}
function hideTerminalSkeleton() {
  clearTimeout(termSkelTimer);
  termSkelTimer = null;
  const wrap = document.getElementById('terminal-wrap');
  if (wrap) wrap.classList.remove('loading', 'reconnecting');
}
// #687: switch the overlay to a calm, steady "Reconnecting…" treatment during a
// sustained disconnect (distinct from the brief attach shimmer). Cleared on a
// successful (re)attach (onopen) and on hide.
function setTerminalReconnecting(on) {
  const wrap = document.getElementById('terminal-wrap');
  if (wrap) wrap.classList.toggle('reconnecting', on);
}

// Terminal font stack: Nerd Fonts → system monospace.
const DEFAULT_TERM_FONT = '"MesloLGS NF", "MesloLGS Nerd Font", "JetBrainsMono Nerd Font", "Hack Nerd Font", "FiraCode Nerd Font", "IBM Plex Mono", ui-monospace, Menlo, Monaco, monospace';

// --- Per-surface hybrid scroll model (ADR-0013) -----------------------------
//
// Crow runs three scroll models side by side, chosen per tmux window:
//
//   * PLAIN SHELL / REVIEW surfaces keep the unified model — output flows into
//     xterm's 50k scrollback, the daemon replays tmux history on reconnect
//     (CROW-606), and the wheel scrolls that local buffer.
//   * AGENT-TUI surfaces own their own viewport like a naked terminal.
//     crowd sets `alternate-screen on` for those windows so an agent that
//     requests smcup keeps full-frame repaints in the alt buffer, which has
//     no scrollback. Inline renderers (Cursor, and Claude Code builds that
//     render inline — CROW-1023) never issue smcup: their history is a clean
//     transcript in the main buffer, so they keep the unified 50k and the
//     wheel at a non-mouse-tracking prompt scrolls that local viewport
//     (#850 / CROW-1010). Capping xterm scrollback to 0 on `agent_surface`
//     alone deleted Cursor's only scroll path (the #1008/#1009 regression).
//
// `agent_surface` comes from `list-terminals`, sourced from the tmux window
// option crowd actually set — NOT from `term.buffer.active.type`. The client
// can't use the buffer type here: crow-tmux.conf strips the client's
// smcup/rmcup, and `terminal-overrides` is keyed on the client's TERM while a
// single tmux client serves every tab, so there is no per-window client buffer
// state to read. `uses_alternate_screen` is the sibling flag: true only for a
// window that has ACTUALLY entered the alt buffer — detected per-window from
// tmux's runtime `#{alternate_on}` as of the last read (CROW-1023; no longer
// sticky since CROW-1403), not a
// per-kind guess, so the two diverging Claude Code builds (alt vs inline) route
// correctly. The buffer/mouse-mode checks below are kept as an additional
// signal for surfaces that do legitimately enter the alt buffer.
function activeSurfaceIsAgent() {
  return !!(activeTerminal && activeTerminal.agent_surface);
}

function activeSurfaceUsesAltScreen() {
  return !!(activeTerminal && activeTerminal.uses_alternate_screen);
}

// Only true alt-buffer agents (Claude Code) skip xterm's local history —
// they live in tmux's scrollback-less alt buffer. Inline agents (Cursor)
// keep UNIFIED_SCROLLBACK: their transcript is the scrollback, and the
// wheel at a non-mouse-tracking prompt scrolls it (CROW-1010). Plain shells
// keep the unified 50k (CROW-606). One shared xterm, so this must re-run on
// every tab bind — not just at construct time. A missing flag (older daemon)
// keeps 50k rather than capping — taking scrollback away is what broke Cursor.
const UNIFIED_SCROLLBACK = 50000;
// Returns true when this call RAISED the cap from 0. xterm discards what a cap
// cuts off, so the caller has to ask crowd for a replay to bring the history
// back (CROW-1403).
function applySurfaceScrollback() {
  if (!term || !term.options) return false;
  const wanted = (activeSurfaceIsAgent() && activeSurfaceUsesAltScreen())
    ? 0 : UNIFIED_SCROLLBACK;
  if (term.options.scrollback === wanted) return false;
  // CROW-1047: the alt-buffer latch caps xterm from 50k → 0. Truncating while
  // the user is mid-history in the transitional unlatched window resets ydisp to
  // 0 on the oldest surviving lines — session start — instead of a few lines up.
  // Defer until they return to the live edge; maybePollAltScreenLatch re-calls
  // this on every refreshTerminals pass until the cap lands.
  if (wanted === 0) {
    const buf = term.buffer && term.buffer.active;
    if (buf && buf.viewportY < buf.baseY) return false;
  }
  const raised = term.options.scrollback === 0;
  term.options.scrollback = wanted;
  return raised;
}

// CROW-1023: `uses_alternate_screen` is detected per-window from tmux's RUNTIME
// alt-buffer state, which an alt-buffer agent (e.g. Claude Code 2.1.233) only
// reaches AFTER it launches and issues smcup — usually a few seconds after
// new-terminal/recreate snapshots the row at `false`. `list-terminals` is not
// polled (onServerChanged/refreshLive don't re-read it), so without this nudge
// an alt-buffer agent's row would stay `false`, applySurfaceScrollback would
// leave xterm at UNIFIED_SCROLLBACK, and its live frames would fossilize in the
// local viewport — the #822 regression the cap-to-0 exists to prevent.
//
// So while the ATTACHED surface is an agent surface not yet latched to the alt
// buffer, re-read `list-terminals` on a short bounded schedule until it latches
// (`uses_alternate_screen` flips true → applySurfaceScrollback caps to 0 and
// xterm discards any frames that fossilized in the meantime) or the budget runs
// out — at which point it is a genuinely inline build (Cursor / inline Claude)
// that correctly keeps the 50k. Bounded and per-surface: switching to a new
// unlatched agent tab refreshes the budget; a latched or non-agent surface arms
// nothing. Not a tab-switch dependency (that was the review gap) — it self-arms
// from every refreshTerminals until the flag settles.
const ALT_LATCH_POLL_MS = 1000;
const ALT_LATCH_POLL_MAX = 15; // ~15s: agent launch + first alt-screen frame
let altLatchPollTimer = null;
let altLatchPollTermId = null;
let altLatchPollLeft = 0;
function maybePollAltScreenLatch() {
  const t = activeTerminal;
  // A window must exist (else `uses_alternate_screen` is still the pre-window
  // prior, not a real read) and the surface must be an as-yet-uncapped agent.
  const unlatched = !!(t && t.agent_surface && t.window != null && !t.uses_alternate_screen);
  if (!unlatched) { // latched, gone, or not an agent surface → stop watching
    clearTimeout(altLatchPollTimer);
    altLatchPollTimer = null;
    altLatchPollTermId = null;
    return;
  }
  if (t.id !== altLatchPollTermId) { // a fresh surface to stabilize → fresh budget
    altLatchPollTermId = t.id;
    altLatchPollLeft = ALT_LATCH_POLL_MAX;
  }
  if (altLatchPollLeft <= 0) return; // gave up → a genuinely inline build (keeps 50k)
  if (altLatchPollTimer) return;     // already scheduled
  altLatchPollTimer = setTimeout(() => {
    altLatchPollTimer = null;
    altLatchPollLeft -= 1;
    refreshTerminals(); // rebinds activeTerminal + applySurfaceScrollback, then re-arms here
  }, ALT_LATCH_POLL_MS);
}

// Mouse-mode swallow — same handler as web/terminal.html (CROW-581). The agent
// TUIs turn the xterm mouse protocol on themselves, and crow-tmux.conf's
// `mouse off` means tmux forwards those DECSETs straight through to this
// client.
//
// On a PLAIN SHELL we drop them: left alone, xterm.js enters mouse-reporting
// mode and every mouse MOVE emits an SGR report to the PTY → the TUI repaints →
// the viewport is yanked to the bottom while the user is scrolled up;
// drag-select and the browser context menu are eaten too (#776).
//
// On an AGENT SURFACE we let them THROUGH, so the agent claims the wheel and
// owns its own scroll exactly like a naked terminal (ADR-0013). The cost is the
// one the swallow was avoiding: native drag-select and the right-click menu are
// eaten inside agent windows. Hold ⌥ (Alt) to force selection anyway — that's
// why `macOptionClickForcesSelection` is enabled in the Terminal config, since
// xterm.js gates the Mac force-selection path on it and it defaults to false.
const MOUSE_MODES = new Set([1000, 1001, 1002, 1003, 1005, 1006, 1015, 1016]);
function swallowMouseMode(params) {
  if (activeSurfaceIsAgent()) return false; // agent surface → let it own the mouse
  const arr = params && params.params ? params.params : params;
  const len = arr ? arr.length : 0;
  for (let i = 0; i < len; i++) {
    const v = arr[i];
    if (MOUSE_MODES.has(Array.isArray(v) ? v[0] : v)) return true; // handled → drop it
  }
  return false; // not a mouse mode → let xterm apply it normally
}

// The modifier that forces a text selection when the app owns the mouse.
// Mirrors xterm.js's own `shouldForceSelection`: Alt on macOS (which is why
// `macOptionClickForcesSelection` must be enabled), Shift on every other
// platform. Best-effort UA sniff — only ever used for a label.
function forceSelectModifierLabel() {
  const ua = (navigator.userAgent || '') + ' ' + (navigator.platform || '');
  return /Mac|iPhone|iPad|iPod/.test(ua) ? '⌥' : 'Shift';
}

// True when the wheel/touch scroll should be FORWARDED to the app on the other
// end instead of scrolling xterm's local buffer. Shared by the wheel and touch
// shims so both agree on who owns the surface.
//
// Forwarding is right in exactly one case: the app is actively MOUSE-TRACKING,
// so the tick becomes an SGR wheel button (`\x1b[<64/65`) it scrolls its own
// transcript with (an agent TUI showing a scrollable view, vim, htop, …).
// Everything else — a plain shell AND an agent TUI idling at its prompt —
// scrolls the local xterm viewport. Forwarding a NON-mouse wheel would fall to
// sendScrollToPTY's arrow-key branch, which Claude Code / Cursor read as
// input-HISTORY navigation rather than scrollback — the #850 bug. Scrolling the
// local viewport instead matches the desktop terminal and web/terminal.html,
// neither of which forwards a non-mouse wheel.
//
// `agent_surface` (daemon-supplied) is AUTHORITATIVE whenever we have it and is
// consulted BEFORE the mouse-mode check — that ordering is load-bearing, not
// defensive coding. There is ONE shared xterm instance across every tab, and
// agent surfaces now let DECSET 1000–1016 through, so
// `term.modes.mouseTrackingMode` can outlive the tab that set it: `attachWindow`
// clears it via `clearTermBuffer()` (in-place agent switch) or `reloadTerminal()`
// (shells) when the socket is already OPEN, and skips that during a reconnect.
// If we tested the mode first,
// a shell tab visited right after an agent tab would inherit that stale mode and
// forward the wheel to the PTY — regressing the exact shell path this model
// exists to preserve. So a KNOWN surface reads its own kind and only an agent
// that is genuinely mouse-tracking forwards. The alt-buffer / mouse-tracking
// fallbacks apply ONLY before the first `list-terminals` lands (no metadata).
function appOwnsScroll() {
  const modes = (term && term.modes) || {};
  const mouseTracking = !!(modes.mouseTrackingMode && modes.mouseTrackingMode !== 'none');
  if (activeTerminal && typeof activeTerminal.agent_surface === 'boolean') {
    // Agent TUI → forward only while it's mouse-tracking (SGR wheel scrolls the
    // agent's transcript); at a plain prompt fall through to a LOCAL viewport
    // scroll instead of the arrow keys it reads as history nav (#850). A plain
    // shell always scrolls locally, even if a prior agent tab left the shared
    // xterm mouse-tracking.
    return activeTerminal.agent_surface && mouseTracking;
  }
  if (mouseTracking) return true;
  const buf = term && term.buffer && term.buffer.active;
  return !!(buf && buf.type === 'alternate');
}

// CROW-1020: xterm paints its scrollbar slider from the JS `theme` object, not
// from CSS, so the thumb has to be handed across from theme.css's --scroll-*
// tokens rather than styled in place. Left alone, xterm derives the slider from
// the FOREGROUND at 0.20 alpha — under WCAG 2.2
// §1.4.11's 3:1 floor, which is why the bar read as "gone" even while it was
// technically being drawn.
//
// A missing token yields an omitted key, so xterm falls back to its own default
// instead of us duplicating the literal here — theme.css stays the one place the
// palette is written down. `rgba(r, g, b, a)` is one of the forms xterm's
// css.toColor parses (alongside #rgb/#rrggbb/#rrggbbaa), so the token text goes
// over verbatim.
const TERM_SCROLLBAR_TOKENS = {
  scrollbarSliderBackground: '--scroll-thumb',
  scrollbarSliderHoverBackground: '--scroll-thumb-hover',
  scrollbarSliderActiveBackground: '--scroll-thumb-active',
};
function scrollbarTheme() {
  const theme = {};
  if (typeof getComputedStyle !== 'function' || !document.documentElement) return theme;
  const css = getComputedStyle(document.documentElement);
  for (const key of Object.keys(TERM_SCROLLBAR_TOKENS)) {
    const value = (css.getPropertyValue(TERM_SCROLLBAR_TOKENS[key]) || '').trim();
    if (value) theme[key] = value;
  }
  return theme;
}

// theme.css is the palette. crowXtermTheme() (theme.js) reads the active
// --term-* tokens; scrollbarTheme() adds the thumb. Re-applied on `crow-theme`
// so a Settings / system switch repaints the live grid.
function terminalTheme() {
  const base = (typeof crowXtermTheme === 'function') ? crowXtermTheme() : {};
  return { ...base, ...scrollbarTheme() };
}
window.addEventListener('crow-theme', () => {
  if (term && term.options) term.options.theme = terminalTheme();
});

// CROW-1020: xterm 6 scrolls through a VS Code scrollable element built with
// `vertical: ScrollbarVisibility.Auto`, so the thumb fades out whenever the
// pointer is off the grid — you cannot grab what is not drawn. app.css pins it
// visible while this class is on.
//
// The class is gated on the buffer actually HAVING history, not just on the
// surface allowing it: with nothing to scroll, xterm sizes the slider to the
// whole track, so an ungated pin would paint a permanent stripe down every
// empty terminal. `baseY` (lines that have scrolled off the top) is exactly
// xterm's own "is the bar needed" test, and it is 0 in the alternate screen —
// which is where alt-buffer agents like Claude Code live and where there is no
// local scrollback to reach anyway (see applySurfaceScrollback).
function updateTerminalScrollbar() {
  const wrap = document.getElementById('terminal-wrap');
  if (!wrap) return;
  const buf = term && term.buffer && term.buffer.active;
  wrap.classList.toggle('has-scrollback', !!buf && buf.baseY > 0);
}

function ensureTerminal() {
  if (term) return;
  fitAddon = new FitAddon.FitAddon();
  const imageAddon = new ImageAddon.ImageAddon({ sixelSupport: true, iipSupport: true, kittySupport: true });
  searchAddon = new SearchAddon.SearchAddon();
  const webLinksAddon = new WebLinksAddon.WebLinksAddon();
  // Config block mirrors web/terminal.html (the standalone debug page). It also
  // named CrowTerminal/Resources/xterm/terminal.html, but that page lost its
  // last consumer when ADR-0010 retired the macOS app — its crowWrite/crowInput
  // bridge has no caller — so it is no longer a front-end to stay in sync with.
  term = new Terminal({
    cursorBlink: !crowMotion.resting(), // steady while nobody is using the window
    fontSize: 14,
    fontFamily: DEFAULT_TERM_FONT,
    theme: terminalTheme(),
    scrollback: UNIFIED_SCROLLBACK,
    allowTransparency: true,
    // Required to switch `term.unicode.activeVersion` off Unicode 6 (CROW-1157).
    allowProposedApi: true,
    // Escape hatch for agent surfaces, where we stop swallowing mouse modes so
    // the agent owns the wheel (ADR-0013) — which also means xterm reports
    // drags to the app instead of selecting text. xterm.js's Mac force-select
    // path is `altKey && macOptionClickForcesSelection`, and this option
    // DEFAULTS TO FALSE, so without it ⌥-drag would silently do nothing and
    // there'd be no way to select text inside an agent window at all.
    macOptionClickForcesSelection: true,
  });
  crowMotion.onChange((resting) => { term.options.cursorBlink = !resting; });
  term.loadAddon(fitAddon);
  // CROW-1157: xterm.js defaults to Unicode 6 cell widths, so emoji and many
  // symbols in Claude Code's status line (`ctx: 0%`, mode glyphs) occupy 1
  // cell here while tmux and Node's string-width count them as 2. Claude then
  // CUP-places the hardware cursor several columns past the glyphs it painted,
  // which reads as a caret floating after the footer while typed text inserts
  // at the prompt. Unicode 11 matches that wcwidth; load before open()/first
  // write so no PTY frame is measured on the old tables. Guarded like the
  // viewport addon — a failed /xterm fetch must not take ensureTerminal down.
  if (typeof Unicode11Addon === 'object' && Unicode11Addon
      && typeof Unicode11Addon.Unicode11Addon === 'function') {
    try {
      term.loadAddon(new Unicode11Addon.Unicode11Addon());
      term.unicode.activeVersion = '11';
    } catch (_) { /* addon or proposed unicode API unavailable */ }
  }
  term.loadAddon(imageAddon);
  term.loadAddon(searchAddon);
  term.loadAddon(webLinksAddon);

  // Registered before open()/first write so no mode toggle slips past.
  term.parser.registerCsiHandler({ prefix: '?', final: 'h' }, swallowMouseMode);
  term.parser.registerCsiHandler({ prefix: '?', final: 'l' }, swallowMouseMode);
  // CROW-1403: a replay's ED3 must not throw a scrolled-up reader to line 1.
  term.parser.registerCsiHandler({ final: 'J' }, noteScrollbackClear);

  // #677: seed the skeleton before first open() so it covers the initial xterm
  // layout / first-fit reflow flash; connectTerminalWs() re-arms it below.
  showTerminalSkeleton();
  term.open(document.getElementById('terminal'));
  applySurfaceScrollback();
  // Jump-to-bottom pill (#668), shared with the desktop surface. Must load after
  // open() so the addon can anchor its button to the terminal's container.
  term.loadAddon(new CrowJumpBottomAddon.CrowJumpBottomAddon());
  // CROW-988: keep the grid inside the *visual* viewport so a phone's software
  // keyboard can't sit on top of the prompt line. Inert without
  // window.visualViewport and while nothing keyboard-sized occludes the page, so
  // desktop is untouched. Feeds the same coalesced fitTerminal every other
  // resize route uses. Guarded like the WebGL load below — a failed asset fetch
  // must not take ensureTerminal (and with it the whole terminal) down.
  if (typeof CrowViewportAddon === 'object' && CrowViewportAddon
      && typeof CrowViewportAddon.CrowViewportAddon === 'function') {
    term.loadAddon(new CrowViewportAddon.CrowViewportAddon({ onResize: fitTerminal }));
  }
  // WebGL renderer for throughput; must load after open(). Falls back to the
  // default renderer if the GL context is unavailable or gets lost.
  //
  // CROW-1078: skipped on touch surfaces (iOS/iPad). A WebGL canvas is its own
  // compositor layer that often fails to re-composite while Safari animates the
  // *visual* viewport with the software keyboard, so the drawn cursor strands at
  // its old screen position while the IME caret (a DOM textarea) follows the
  // keyboard — the two land on different cells. The DOM/canvas renderer follows
  // the viewport correctly and honors the viewport addon's post-inset repaint.
  // `keyboardCapable()` is the SAME touch test the viewport addon gates on,
  // shared from its namespace so the two can't drift; requiring `visualViewport`
  // too makes this condition identical to "the viewport addon will engage" — so
  // WebGL is dropped on exactly the surfaces where the keyboard can animate the
  // viewport, and non-visualViewport webviews keep WebGL unchanged. If the addon
  // failed to load, `skipWebgl` stays false and WebGL loads exactly as before.
  let skipWebgl = false;
  try {
    skipWebgl = !!window.visualViewport
      && typeof CrowViewportAddon === 'object' && CrowViewportAddon
      && typeof CrowViewportAddon.keyboardCapable === 'function'
      && CrowViewportAddon.keyboardCapable();
  } catch (_) { skipWebgl = false; }
  if (!skipWebgl) {
    try {
      const webglAddon = new WebglAddon.WebglAddon();
      // crow#1845: unlike the brand mark, this can't loop. The addon's own
      // webglcontextlost listener does call preventDefault(), but it uses the
      // restored context (rebuilds its GL state on webglcontextrestored), and
      // it fires onContextLoss only after 3 s with no restore. Then the addon
      // is disposed here, so this fires at most once per terminal.
      webglAddon.onContextLoss(() => {
        // crow#1801: logged with a snapshot before the addon falls back.
        if (window.crowDiag) window.crowDiag.contextLost('xterm', null);
        webglAddon.dispose();
      });
      term.loadAddon(webglAddon);
    } catch (_) { /* WebGL unavailable → canvas/DOM renderer */ }
  }
  term.onData(sendToPTY);
  // CROW-934: hydrate the shell scrollback from tmux when the user reaches the
  // top of what the live stream actually delivered.
  term.onScroll(maybeHydrateScrollback);
  // CROW-1020: keep the "there is history to grab" class in step with the
  // buffer. Same pair of triggers as the #668 jump-to-bottom pill, for the same
  // reason — onScroll is what fires when the user moves, onRender is what fires
  // when output (or a tab bind, or a reload) changes what there is to move
  // through. classList.toggle with an unchanged value is a no-op, so the
  // per-frame call costs nothing.
  term.onScroll(updateTerminalScrollbar);
  term.onRender(updateTerminalScrollbar);
  term.attachCustomKeyEventHandler(handleTerminalKey);
  enableTouchScroll(document.getElementById('terminal'));
  enableWheelScroll(document.getElementById('terminal'));
  enableFileDrop(document.getElementById('terminal'));
  window.addEventListener('resize', fitTerminal);
  // #667: on regaining focus/visibility, this surface reclaims ownership of the
  // shared tmux window size — so "window-size latest" converges to "the surface
  // you most recently focused." Same-size reclaim uses `if_needed` so it does
  // not SIGWINCH the agent (CROW-1162). Registered once (ensureTerminal is
  // `if (term) return` guarded).
  window.addEventListener('focus', takeTerminalOwnership);
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) takeTerminalOwnership();
  });
  // Observe the container itself, not just the window: splitter drags / panel
  // collapses resize the surface without firing a window `resize` (#661). Both
  // routes funnel through the coalesced, deduped fitTerminal.
  if (window.ResizeObserver) {
    new ResizeObserver(fitTerminal).observe(document.getElementById('terminal'));
  }
  // The first fit can run with the Menlo fallback before the Nerd Font loads;
  // once its cell metrics settle the grid recomputes, so re-fit (deduped).
  if (document.fonts && document.fonts.ready) document.fonts.ready.then(fitTerminal);
  connectTerminalWs();
}

// The one guarded writer to the PTY socket, shared by term.onData and the touch
// scroll shim below (mirrors terminal.html's sendToPTY of the same name).
function sendToPTY(text) {
  if (!text || terminalDetached) return;
  if (termWs && termWs.readyState === WebSocket.OPEN) termWs.send(new TextEncoder().encode(text));
}

// One rendered row in CSS pixels. `.xterm-screen` is exactly rows × cellHeight
// under both the WebGL and DOM renderers, so it's a truer metric than the
// container's clientHeight (which carries padding and, on mobile, the keyboard
// inset / dPR mis-fit that made the old `clientHeight / rows` yield delta 0).
function terminalCellHeight(node) {
  const rows = (term && term.rows) || 0;
  if (rows > 0) {
    const screen = term.element && term.element.querySelector('.xterm-screen');
    const h = screen ? screen.clientHeight / rows : 0;
    if (isFinite(h) && h >= 4) return h;
    const fallback = (node ? node.clientHeight : 0) / rows;
    if (isFinite(fallback) && fallback >= 4) return fallback;
  }
  return 18;
}

// Translate N lines of scroll into what a wheel tick would send, for the case
// where the local buffer can't scroll: the alternate screen has no scrollback,
// so term.scrollLines is a silent no-op there (#777 — on mobile that read as
// "the same frame forever"). Matches enableWheelScroll's policy of letting a
// fullscreen TUI own the wheel. Negative = up/back.
const MAX_PTY_SCROLL_LINES = 24; // a fling must not flood the PTY
function sendScrollToPTY(lines) {
  const n = Math.min(Math.abs(lines), MAX_PTY_SCROLL_LINES);
  if (n === 0) return;
  const up = lines < 0;
  const modes = (term && term.modes) || {};
  // Mouse-reporting apps (and tmux, whose `mouse on` relays to them) want SGR
  // wheel buttons 64/65. The cursor-key branch is now only the UNCLASSIFIED
  // alt-buffer fallback (a genuine fullscreen app like less/vim before
  // list-terminals lands): appOwnsScroll no longer forwards a non-mouse agent
  // wheel here, so this branch never turns an agent's wheel into history nav
  // (#850).
  let seq;
  if (modes.mouseTrackingMode && modes.mouseTrackingMode !== 'none') {
    seq = up ? '\x1b[<64;1;1M' : '\x1b[<65;1;1M';
  } else {
    const ss3 = modes.applicationCursorKeysMode;
    seq = up ? (ss3 ? '\x1bOA' : '\x1b[A') : (ss3 ? '\x1bOB' : '\x1b[B');
  }
  sendToPTY(seq.repeat(n));
}

// xterm.js doesn't scroll its scrollback on touch drags — map a one-finger
// vertical swipe to the terminal so it's scrollable on mobile. Registered
// non-passive and preventDefault'ed: a passive listener can't stop iOS Safari's
// native overscroll, so the browser rubber-banded the canvas while this shim
// tried to scroll the buffer, and the native gesture won (#777). `#terminal`
// also carries `touch-action: none` so Safari never claims the gesture at all.
function enableTouchScroll(node) {
  let lastY = null;
  let accum = 0; // sub-cell remainder, so slow drags aren't truncated away
  node.addEventListener('touchstart', (e) => {
    if (e.touches.length === 1) { lastY = e.touches[0].clientY; accum = 0; }
    else lastY = null; // pinch/multi-touch is not ours
  }, { passive: true });
  node.addEventListener('touchmove', (e) => {
    if (lastY == null || e.touches.length !== 1 || !term) return;
    e.preventDefault(); // own the gesture instead of racing Safari's overscroll
    const y = e.touches[0].clientY;
    accum += (lastY - y) / terminalCellHeight(node);
    lastY = y;
    const delta = Math.trunc(accum);
    if (delta === 0) return;
    accum -= delta;
    // Same ownership test as the wheel (ADR-0013) so touch and wheel never
    // disagree about who owns the surface.
    if (appOwnsScroll()) sendScrollToPTY(delta);
    else scrollLocal(delta);
    if (typeof tuiNoteTouchmove === 'function') tuiNoteTouchmove(true, delta);
  }, { passive: false });
  node.addEventListener('touchend', () => { lastY = null; accum = 0; }, { passive: true });
  node.addEventListener('touchcancel', () => { lastY = null; accum = 0; }, { passive: true });
}

// Device normalization for the wheel (CROW-835). Translate ONE `wheel` event
// into fractional PHYSICAL notches so a notched mouse, a trackpad, and a
// free-spinning wheel all land at ~1 notch per detent — instead of the old fixed
// ±3, which (forwarded to an agent that already scrolls several lines per notch)
// flew multiple pages. `e.deltaMode` disambiguates the unit; the pixel branch
// magnitude-snaps a discrete detent to exactly one notch regardless of whether
// the device reports 100/120/240 px, while sub-detent trackpad deltas fall
// through to the accumulator in enableWheelScroll.
const WHEEL_NOTCH_MIN_PX = 40; // a single pixel-mode delta at least this big is one detent
function wheelNotches(e) {
  const mode = e.deltaMode || 0;
  if (mode === 1) { // line mode (Firefox mouse): OS 3 lines/notch
    const lines = e.deltaY;
    // Magnitude-snap like the pixel branch (CROW-835): one DOM event is one
    // physical detent even when the OS reports many lines (free-spin / fling).
    // Without this, a forwarded SGR burst can fly Claude's transcript to the top.
    return Math.abs(lines) >= 3 ? Math.sign(lines) : lines / 3;
  }
  if (mode === 2) { // page mode (rare)
    return Math.abs(e.deltaY) >= 1 ? Math.sign(e.deltaY) : e.deltaY;
  }
  const px = e.deltaY;                  // pixel mode (Chrome/Safari mouse + all trackpads)
  return Math.abs(px) >= WHEEL_NOTCH_MIN_PX ? Math.sign(px) : px / WHEEL_NOTCH_MIN_PX;
}

// Route the wheel by surface (ADR-0013, refined by #850) — the mirror of what
// enableTouchScroll does for touch:
//
//   * PLAIN SHELL, or an AGENT SURFACE idling at its prompt → scroll xterm's
//     local viewport. On a shell that's the 50k scrollback; on an agent (whose
//     transcript lives in tmux's scrollback-less alt buffer) it's a harmless
//     no-op — but critically NOT the arrow-key history nav forwarding used to
//     produce (#850). Matches the desktop terminal and web/terminal.html.
//   * MOUSE-TRACKING app (an agent showing a scrollable view, vim, htop) →
//     forward the tick so it becomes an SGR wheel button the app scrolls its
//     own transcript with, like a naked terminal.
//
// This handler always CONSUMES the event (capture + preventDefault +
// stopPropagation) so xterm's own alternate-scroll fallback never runs. That
// fallback emits ARROW KEYS, which Claude Code reads as input-history
// navigation — the #776/#850 bug. `appOwnsScroll` (mouse-tracking, per above)
// decides forward-vs-local; forwarding goes through sendScrollToPTY, which caps
// a fling so it can't flood the PTY.
//
// Magnitude is device-normalized to whole notches (wheelNotches) with a
// sub-notch accumulator (mirroring enableTouchScroll's `accum`), then scaled by
// the user's per-path sensitivity (CROW-835): a forwarded wheel sends
// `agentWheelNotches` reports per notch (default 1 — one detent in, one out),
// a local scroll moves `wheelScrollLines` lines per notch (default 3 — the
// historical feel). The `if (!term)` guard is the only early exit; a partial
// notch simply consumes the event and waits for more.
function enableWheelScroll(node) {
  let accum = 0; // sub-notch remainder, so slow trackpad dust isn't truncated away
  node.addEventListener('wheel', (e) => {
    if (!term) return;
    e.preventDefault();
    e.stopPropagation();
    accum += wheelNotches(e);
    const notches = Math.trunc(accum);
    if (notches !== 0) {
      accum -= notches;
      if (appOwnsScroll()) sendScrollToPTY(notches * (uiConfig.agentWheelNotches || 1));
      else scrollLocal(notches * (uiConfig.wheelScrollLines || 3));
    }
  }, { capture: true, passive: false });
}

// Drag-and-drop files into the composer (#644 images, #652 any file). The
// browser can't read a dropped file's filesystem path (and may be a remote
// client), so upload the bytes to crowd, which writes them into the session's
// artifacts dir on the host and returns an absolute path. We then paste that
// (escaped) path into the terminal — parity with a Finder drop into the
// standalone Cursor/Claude Code TUIs, which the agents already consume. No
// trailing newline → the path is inserted, not submitted, so the user can add a
// prompt before pressing Enter. Images additionally surface in the Artifacts
// panel; other files (source, docs, archives, PDFs) are referenced by path only.
function enableFileDrop(node) {
  node.addEventListener('dragover', (e) => {
    // dataTransfer.files is empty during dragover — only .types is populated —
    // so accept any file drag here (all types are handled on drop).
    if (isFileDrag(e)) {
      e.preventDefault();
      e.dataTransfer.dropEffect = 'copy';
    }
  });
  node.addEventListener('drop', (e) => {
    const files = e.dataTransfer && e.dataTransfer.files;
    if (!files || !files.length) return; // not a file drop → leave to the browser
    e.preventDefault();                   // never navigate the app away on a file drop
    if (selectedId) uploadDroppedFiles(Array.from(files)); // images + non-images alike
  });
}

function isFileDrag(e) {
  return !!(e.dataTransfer && Array.from(e.dataTransfer.types || []).includes('Files'));
}

// Backslash-escape whitespace and shell metacharacters, matching what
// Terminal.app/iTerm insert on a Finder drop (the byte stream the agent TUIs
// already parse). In practice the artifacts path has none of these, so this is
// belt-and-suspenders.
function shellEscapePath(p) {
  return p.replace(/([\s'"\\$`&|;<>()*?!#~\[\]{}])/g, '\\$1');
}

// crowd's per-file caps (Artifacts.swift `maxUploadBytes` and, for a video,
// `maxVideoUploadBytes`). Checked here too so a phone doesn't spend minutes
// sending a file the server will refuse with 413.
const MAX_ARTIFACT_UPLOAD_BYTES = 10 * 1024 * 1024;
const MAX_ARTIFACT_VIDEO_BYTES = 500 * 1024 * 1024;

// A video by its name, as crowd tells one (`videoExtensions`).
function isVideoFileName(name) {
  return /\.(mp4|webm|mov)$/i.test(name || '');
}

function artifactUploadLimit(name) {
  return isVideoFileName(name) ? MAX_ARTIFACT_VIDEO_BYTES : MAX_ARTIFACT_UPLOAD_BYTES;
}

function overUploadLimitReason(name) {
  return 'over the ' + artifactUploadLimit(name) / (1024 * 1024) + ' MB upload limit';
}

// Upload each file to the session's artifacts dir and return the escaped host
// paths, in order. Shared by the terminal drop and picker and the Chat composer
// (chat.js, #1390). A file that fails doesn't stop the rest of the batch; the
// failures are named in one alert once the batch is done (CROW-1587), where they
// used to be skipped without a word.
async function uploadFilesAsArtifacts(sid, files) {
  const paths = [];
  const failures = [];
  for (const picked of files) {
    const { name, data, reason } = await uploadArtifact(sid, picked);
    if (data && data.path) paths.push(shellEscapePath(data.path));
    else failures.push({ name, reason: reason || 'the server returned no path' });
  }
  if (failures.length) reportUploadFailures(failures);
  return paths;
}

// Upload one file to the artifacts dir of `sid`, a session's id or New's draft
// id (new-box-files.js). Never throws: { name, data } with crowd's answer
// (`name`, `path`, `url`), or { name, reason }. `signal` can end it early.
async function uploadArtifact(sid, picked, signal) {
  const file = await convertHeicToJpeg(picked);
  const name = file.name || 'file';
  if (typeof file.size === 'number' && file.size > artifactUploadLimit(name)) {
    return { name, reason: overUploadLimitReason(name) };
  }
  try {
    const res = await fetch('/artifacts/' + encodeURIComponent(sid), {
      method: 'POST',
      headers: {
        // Empty for unknown types — the server derives the extension from the
        // filename, so fall back to a generic binary type.
        'Content-Type': file.type || 'application/octet-stream',
        'X-Filename': encodeURIComponent(name),
      },
      body: file,
      credentials: 'same-origin',
      signal,
    });
    if (!res.ok) return { name, reason: uploadFailureReason(res.status, name) };
    return { name, data: await res.json() };
  } catch (_) {
    return { name, reason: 'network error' };
  }
}

// Artifacts.swift's POST statuses, in words.
function uploadFailureReason(status, name) {
  if (status === 413) return overUploadLimitReason(name);
  if (status === 400) return 'empty, or a name the server refused';
  if (status === 401 || status === 403) return 'not allowed — sign in again';
  return 'upload failed (HTTP ' + status + ')';
}

function reportUploadFailures(failures) {
  const body = failures.length === 1
    ? 'Couldn’t attach ' + failures[0].name + ': ' + failures[0].reason + '.'
    : 'Couldn’t attach ' + failures.length + ' files: '
      + failures.map((f) => f.name + ' (' + f.reason + ')').join('; ') + '.';
  if (typeof alertModal === 'function') alertModal(body, { title: 'Attach failed' });
}

// iPhone photos are HEIC, which the agents can't read. Safari usually hands a
// file input a JPEG copy, but a photo picked through Files (or dropped from a
// Mac) arrives as the original HEIC. Re-encode those, and only those, to JPEG
// through a canvas (CROW-1587). Safari decodes HEIC natively; a browser that
// can't (Chrome, Firefox) fails to load the image, and the original is uploaded
// unchanged rather than dropped.
const HEIC_MAX_EDGE = 4096; // keeps the canvas under iOS Safari's ~16.7M-pixel cap

function isHeicFile(file) {
  return /^image\/hei[cf](-sequence)?$/i.test((file && file.type) || '')
    || /\.hei[cf]$/i.test((file && file.name) || '');
}

async function convertHeicToJpeg(file) {
  if (!isHeicFile(file)) return file;
  let url = null;
  try {
    url = URL.createObjectURL(file);
    const img = await new Promise((resolve, reject) => {
      const im = new Image();
      im.onload = () => resolve(im);
      im.onerror = () => reject(new Error('decode'));
      im.src = url;
    });
    const w0 = img.naturalWidth || img.width, h0 = img.naturalHeight || img.height;
    if (!w0 || !h0) return file;
    const scale = Math.min(1, HEIC_MAX_EDGE / Math.max(w0, h0));
    const canvas = document.createElement('canvas');
    canvas.width = Math.round(w0 * scale);
    canvas.height = Math.round(h0 * scale);
    const ctx = canvas.getContext('2d');
    if (!ctx) return file;
    ctx.drawImage(img, 0, 0, canvas.width, canvas.height);
    const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/jpeg', 0.9));
    if (!blob) return file;
    const base = (file.name || 'photo').replace(/\.hei[cf]$/i, '');
    return new File([blob], base + '.jpg', { type: 'image/jpeg' });
  } catch (_) {
    return file;
  } finally {
    if (url) { try { URL.revokeObjectURL(url); } catch (_) { /* ignore */ } }
  }
}

// True while a modalDialog (e.g. the upload-failure alert) is on screen. Focus
// must stay on its OK button: its key listener stops only Enter and Escape, so
// with xterm focused every other key would reach the PTY behind the dialog.
function modalDialogOpen() {
  return !!document.querySelector('.modal-dialog-backdrop');
}

async function uploadDroppedFiles(files) {
  const sid = selectedId;
  const paths = await uploadFilesAsArtifacts(sid, files);
  // Switched sessions mid-upload (a HEIC decode plus a phone upload can take
  // seconds): `term` is one shared instance now pointed at the other session's
  // window, so pasting would hand it this session's path. The file is already
  // in its own session's artifacts dir; just don't paste it elsewhere.
  if (selectedId !== sid) return;
  if (paths.length && term) {
    // On a phone, focusing xterm's textarea throws the keyboard over the
    // terminal the user just picked a file for (CROW-1587). The Chat composer
    // makes the same call. Nor while a failure alert is up (see above).
    if (!isCoarsePointer() && !modalDialogOpen()) term.focus();
    // Route through xterm's paste so bracketed-paste mode wraps it (same path as
    // pasteIntoTerminal); onData forwards the wrapped bytes to the PTY.
    term.paste(paths.join(' ') + ' ');
  }
}

// A hidden `<input type="file" multiple>` behind a visible control: the only way
// to add a file on a touch device, which can't drag one into a browser tab
// (CROW-1587). Offscreen rather than `display: none`, which some iOS releases
// refuse to open from a script click. The value is cleared after every pick, so
// choosing the same file twice still fires `change`.
function makeFilePicker(id, onFiles) {
  const input = document.createElement('input');
  input.type = 'file';
  input.multiple = true;
  input.id = id;
  input.className = 'file-picker-input';
  input.tabIndex = -1;
  input.setAttribute('aria-hidden', 'true');
  input.addEventListener('change', () => {
    const files = Array.from(input.files || []);
    input.value = '';
    if (files.length) onFiles(files);
  });
  return input;
}

// Terminal "Attach file…" (right-click / long-press menu, and the header button
// on touch). One input for the page, created on first use; the session is read
// when the files arrive, the same as a drop.
function openTerminalFilePicker() {
  if (!selectedId || !term) return;
  let input = document.getElementById('terminal-file-input');
  if (!input || input.tagName !== 'INPUT') {
    input = makeFilePicker('terminal-file-input', (files) => {
      if (selectedId) uploadDroppedFiles(files);
    });
    document.body.appendChild(input);
  }
  input.click();
}

// The terminal's custom key handler (attached in ensureTerminal). At module
// scope so the jsdom suite can drive it directly — same reason swallowMouseMode
// lives out here.
//
// Cmd/Ctrl+C copies the selection (falling through to SIGINT when nothing is
// selected so Ctrl+C still interrupts), Cmd+F opens our find prompt. Lets the
// browser own copy instead of tmux's copy-mode. Shift+Enter is rewritten to a
// distinguishable CSI-u sequence (see the branch).
//
// A branch that shadows a browser default must preventDefault(): returning
// false only makes xterm skip its OWN key handling (its _keyDown returns early,
// before any cancel()), so the browser's default gesture still runs (#875).
function handleTerminalKey(e) {
  if (e.type !== 'keydown') return true;
  // Shift+Enter → CSI-u, so Claude Code can tell it from a plain Enter and
  // inserts a newline instead of submitting (#598/CROW-916). xterm.js's key
  // table has no shiftKey branch for keyCode 13 — `e.altKey ? ESC+CR : CR` —
  // so both chords otherwise arrive at the PTY as the same bare \r, and
  // xterm.js 6.0 has no CSI-u/modifyOtherKeys support of its own to turn on.
  // crow-tmux.conf's `extended-keys on` + `xterm*:extkeys` carries this to
  // apps that negotiate extended keys and downgrades it to a plain \r for apps
  // that don't, so nothing leaks into vim or a shell.
  //
  // Option+Enter is deliberately NOT handled: xterm already maps altKey + Enter
  // to ESC CR natively, so a branch here would only restate the library.
  // `!e.altKey` keeps Shift+Option+Enter on that native path.
  //
  // preventDefault() is load-bearing, not cosmetic. xterm cancels Enter itself
  // (`o.cancel = true`), but returning false makes its _keyDown return BEFORE
  // that cancel (#875) — and this handler waves the keypress phase straight
  // through, so an uncancelled keydown would let keypress fire and write a
  // second \r.
  //
  // Ported from CrowTerminal's terminal.html (#599), which stopped being a live
  // surface when the macOS app was retired (ADR 0010).
  if (e.key === 'Enter' && e.shiftKey && !e.altKey && !e.ctrlKey && !e.metaKey) {
    sendToPTY('\x1b[13;2u');
    e.preventDefault();
    e.stopPropagation();
    return false;
  }
  if (e.key === 'PageUp' && e.shiftKey) healEmptyScrollback(); // xterm does the scrolling
  const mod = e.metaKey || e.ctrlKey;
  if (mod && (e.key === 'c' || e.key === 'C') && term.hasSelection()) {
    copyToClipboard(term.getSelection());
    // Safe to own the gesture: copyToClipboard always delivers — writeText, or
    // fallbackCopy's execCommand in a non-secure context.
    e.preventDefault();
    e.stopPropagation();
    return false;
  }
  // #875: Cmd+V is deliberately NOT handled here. Pasting explicitly *and*
  // returning false double-pasted, because the browser's native paste gesture
  // still fired xterm's own `paste` listener (on the helper textarea) and wrote
  // the clipboard a second time. Leaving the event alone gives exactly one
  // paste — xterm's listener routes it through paste(), so bracketed-paste
  // wrapping is applied once, then onData → sendToPTY. macOS Cmd+V produces no
  // key data in xterm, so nothing leaks to the PTY either.
  //
  // The native gesture is also strictly more capable than reading the clipboard
  // ourselves: it needs no clipboard-read permission and works over plain http
  // (`--host 0.0.0.0`), where navigator.clipboard doesn't exist at all. The
  // right-click menu still calls pasteIntoTerminal() — a click is not a paste
  // gesture, so there it's the only path.
  if (e.metaKey && (e.key === 'f' || e.key === 'F')) {
    // Without this the browser's own find bar opens over our prompt.
    e.preventDefault();
    e.stopPropagation();
    textPrompt('Find in terminal', '', { okLabel: 'Find' }).then((q) => {
      if (!q || !searchAddon) return;
      // Every line first, also when the lines here have a match: an earlier one
      // may be in lines the live stream dropped, and nothing would say so.
      withAllScrollback(() => { try { searchAddon.findNext(q); } catch (_) {} });
    });
    return false;
  }
  // Cmd+A on a Mac is xterm's own "select all", which can only select the lines
  // it has. Fetch the older ones first, like the menu's Select all.
  if (e.metaKey && !e.ctrlKey && !e.altKey && (e.key === 'a' || e.key === 'A')
      && (scrollbackIncomplete() || clearedWithGaps()) && forceSelectModifierLabel() === '⌥') {
    e.preventDefault();
    e.stopPropagation();
    withAllScrollback(() => term.selectAll());
    return false;
  }
  if (switcherBindingOpens(e, uiConfig.switcherBinding)) {
    if (uiConfig.switcherEnabled && switcherCapturesInTerminal()) {
      switcherOnBinding(e);
      e.preventDefault();
      e.stopPropagation();
      return false;
    }
  }
  return true;
}

// Paste the browser clipboard into the terminal (writes to the PTY, same path
// as typing). readText() needs a user gesture — the right-click menu click is
// one. Cmd+V never comes through here (#875); the browser pastes it natively.
function pasteIntoTerminal() {
  if (!term || !(navigator.clipboard && navigator.clipboard.readText)) return;
  navigator.clipboard.readText().then((text) => {
    // Route through xterm's paste so bracketed-paste mode wraps it when the app
    // enabled it — otherwise hidden newlines in the clipboard auto-execute in the
    // shell (review). onData then forwards the (wrapped) bytes to the PTY.
    if (text) term.paste(text);
  }).catch(() => { /* denied / empty */ });
}

// Our own right-click menu for the terminal (copy selection / paste / select
// all / clear) — replaces the browser default, which we suppress. Copy appears
// only when there's a selection.
function showTerminalMenu(e) {
  e.preventDefault();
  closeContextMenu();
  if (!term) return;
  const sel = term.getSelection();
  const items = [];
  if (sel) items.push({ label: 'Copy', action: () => copyToClipboard(sel) });
  items.push({ label: 'Paste', action: pasteIntoTerminal });
  if (selectedId) items.push({ label: 'Attach file…', action: openTerminalFilePicker });
  items.push({ label: 'Select all', action: () => withAllScrollback(() => term.selectAll()) });
  items.push({ label: 'Clear', action: () => {
    term.clear();
    scrollbackPartial = false;
    scrollbackDirty = false;
    scrollbackCleared = true;
  } });
  items.push({ label: 'Reload terminal', action: reloadTerminalWithFreshFlags });
  if (typeof appendTuiMenuItems === 'function') appendTuiMenuItems(items);
  const menu = el('div', 'ctx-menu');
  for (const it of items) {
    const item = el('div', 'ctx-item', it.label);
    item.onclick = (ev) => { ev.stopPropagation(); closeContextMenu(); it.action(); };
    menu.appendChild(item);
  }
  // On an agent surface the app receives the mouse (ADR-0013), so a plain drag
  // scrolls the agent instead of selecting. Surface the escape hatch rather
  // than leaving the user to discover it. xterm.js's force-select modifier is
  // platform-dependent — ⌥ on macOS (gated on macOptionClickForcesSelection,
  // set in ensureTerminal), Shift everywhere else — and this UI is reachable
  // from any browser, so name the right key for the client we're running on.
  if (activeSurfaceIsAgent() && !sel) {
    const hint = el('div', 'ctx-hint', `Hold ${forceSelectModifierLabel()} to select text`);
    menu.appendChild(hint);
  }
  document.body.appendChild(menu);
  const x = Math.min(e.clientX, window.innerWidth - menu.offsetWidth - 8);
  const y = Math.min(e.clientY, window.innerHeight - menu.offsetHeight - 8);
  menu.style.left = Math.max(4, x) + 'px';
  menu.style.top = Math.max(4, y) + 'px';
  armContextMenuClose();
}

// CROW-1027: cancel a queued onclose auto-reconnect. Idempotent — safe to call
// when nothing is pending, and a no-op when the timer's own callback (which nulls
// the id first) is what's running.
function clearTermReconnectTimer() {
  clearTimeout(termReconnectTimer);
  termReconnectTimer = null;
}

// CROW-1403: name the window this socket is about to select. crowd starts the
// PTY at that window's current size, so attaching resizes nothing. Without a
// size the PTY is 0×0, which tmux reads as 80×24. Under `window-size latest`
// every attach squeezed the shared agent window to 80 columns on every surface
// until applyTermFit sent the real grid. A reconnect while this tab is
// unfocused never sends one (#667), so the window stayed squeezed until the
// user came back.
function terminalSocketPath() {
  const win = activeTerminal && activeTerminal.window;
  return Number.isInteger(win) && win >= 0 ? '/terminal?window=' + win : '/terminal';
}

// CROW-1403: keep the reader's place across a scrollback replay.
//
// Every replay crowd sends (CROW-606) opens with ESC[3J. That includes
// connect, reload, a dropped-socket auto-reconnect, the CROW-1027 heal, CROW-934
// shell hydrate, and an in-place agent switch. xterm's ED3 drops the
// scrollback and sets ydisp to 0. While the user is scrolled up
// (isUserScrolling), the rebuilt history then streams in below a viewport
// pinned there, so they land on line 1 of the session. A reconnect or a hydrate
// that fires mid-read turned ordinary incremental scrolling into a jump to the
// top.
//
// tmux never forwards an app's ED3 to its client. It clears the pane's own
// history instead (measured against tmux 3.x), so an ED3 on this socket is
// always a crowd replay or our own clearTermBuffer. When one is parsed, record
// how far above the live edge the reader is. Once the message that carried it
// has been parsed, put them back at that distance. Use distance from the bottom,
// not the absolute line: a hydrate can bring back older lines at the top, which
// moves every absolute index while the tail stays put.
//
// The distance alone is right only while xterm holds every line the pane does.
// The live stream is thinned (CROW-934), so after a burst the same text sits
// further up in the replay than it did in xterm. So remember the rows the reader
// had in front of them too, and look for those first. This is what lets a reader
// at the very top ask for older lines and stay on the line they were reading:
// without the text, a few hundred thinned rows would put them near the bottom of
// a 20k history (#1435 review), which is why line 1 used to be left alone.
//
// A view that still shows part of the live screen can have a gap in the middle:
// Ctrl-C skips what a slow link hadn't carried. Its top rows are then from before
// the gap, thousands of lines up, and its bottom rows are where the reader is. So
// the live screen's rows are remembered as well, and come first in such a view.
let replayScrollAnchor = null; // { linesFromBottom, viewportY, baseY, rows, liveRows, selection } between an ED3 and the end of its message
const ANCHOR_ROWS = 10; // rows compared: enough to tell one build-log line from the next

function bufferRowText(buf, row) {
  const line = typeof buf.getLine === 'function' ? buf.getLine(row) : null;
  return line ? line.translateToString(true) : null;
}

// A replay clears the screen (ED2) just before the scrollback (ED3). By the ED3
// the live rows are blank, so the view is read at the ED2.
let viewBeforeErase = null;

function scrolledUpView() {
  const buf = term && term.buffer && term.buffer.active;
  if (!buf || buf.viewportY >= buf.baseY) return null;
  const rowsFrom = (first) => Array.from({ length: ANCHOR_ROWS }, (_, i) => bufferRowText(buf, first + i));
  return {
    linesFromBottom: buf.baseY - buf.viewportY,
    viewportY: buf.viewportY,
    baseY: buf.baseY,
    rows: rowsFrom(buf.viewportY),
    liveRows: rowsFrom(buf.baseY),
    selection: typeof term.getSelectionPosition === 'function' ? term.getSelectionPosition() : null,
  };
}

function noteScrollbackClear(params) {
  const arr = params && params.params ? params.params : params; // same shapes swallowMouseMode takes
  const first = arr && arr.length ? arr[0] : 0;
  const what = Array.isArray(first) ? first[0] : first;
  if (what === 2) viewBeforeErase = scrolledUpView();
  if (what === 3 && replayScrollAnchor === null) {
    const now = scrolledUpView();
    const before = viewBeforeErase;
    const same = now && before && before.viewportY === now.viewportY && before.baseY === now.baseY;
    replayScrollAnchor = same ? before : now;
  }
  return false; // xterm still performs the clear
}

// The row of `buf` where the anchor's rows start, or null when they are gone.
// Searches outward from `near`, and wants the longest run of matching rows, so
// a blank or repeated first row doesn't win over the real place. The rows after
// the first may differ: thinned output has lines missing between them.
function findAnchorRows(buf, rows, near) {
  if (!rows.some((t) => t)) return null; // nothing but blank rows: no place to recognize
  let best = null;
  let bestRun = 0;
  const last = buf.baseY;
  for (let d = 0; d <= last; d++) {
    for (const row of d === 0 ? [near] : [near - d, near + d]) {
      if (row < 0 || row > last) continue;
      let run = 0;
      let text = false;
      while (run < rows.length && rows[run] !== null && bufferRowText(buf, row + run) === rows[run]) {
        text = text || rows[run] !== '';
        run += 1;
      }
      if (run === rows.length) return row;
      if (text && run > bestRun) { best = row; bestRun = run; }
    }
  }
  return best;
}

// Write callback for every socket message. A no-op unless that message carried
// a replay that started while the reader was scrolled up.
function restoreReplayScroll() {
  const anchor = replayScrollAnchor;
  replayScrollAnchor = null;
  viewBeforeErase = null;
  if (!anchor || !term || typeof term.scrollToLine !== 'function') return;
  const buf = term.buffer && term.buffer.active;
  if (!buf) return;
  const byDistance = Math.max(0, buf.baseY - anchor.linesFromBottom);
  const top = findAnchorRows(buf, anchor.rows, byDistance);
  // How far each part moved: what was on the live screen, and what was above it.
  const live = findAnchorRows(buf, anchor.liveRows, buf.baseY);
  const liveMove = live === null ? null : live - anchor.baseY;
  const topMove = top === null ? liveMove : top - anchor.viewportY;
  const move = anchor.linesFromBottom < term.rows && liveMove !== null ? liveMove : topMove;
  term.scrollToLine(move === null ? byDistance : Math.max(0, anchor.viewportY + move));
  // The rebuild drops xterm's selection. Put it back on the same text, so
  // selecting upward past the lines we have doesn't lose what was selected.
  const sel = anchor.selection;
  if (!sel || move === null || typeof term.select !== 'function') return;
  // Each end moves with its own part, so a selection across a gap takes in the
  // lines that filled it.
  const moved = (y) => y + (y >= anchor.baseY && liveMove !== null ? liveMove : topMove);
  const startRow = moved(sel.start.y);
  const length = (moved(sel.end.y) - startRow) * term.cols + sel.end.x - sel.start.x;
  if (startRow >= 0 && length > 0) term.select(sel.start.x, startRow, length);
}

// Synchronized output (DEC 2026): xterm draws nothing between the two. A replay
// rebuilds the buffer from its first line, so without this a scrolled-up reader
// watches the oldest lines flash past before they are put back.
const SYNC_OUTPUT_ON = '\x1b[?2026h';
const SYNC_OUTPUT_OFF = '\x1b[?2026l';

// Hand one socket message to xterm.
function writeTerminalFrame(data) {
  const bytes = new Uint8Array(data);
  const replay = isReplayFrame(bytes);
  noteTerminalFrame(replay, bytes);
  const buf = term.buffer && term.buffer.active;
  const hold = replay && !!buf && buf.viewportY < buf.baseY;
  if (hold) term.write(SYNC_OUTPUT_ON);
  term.write(bytes, () => {
    restoreReplayScroll();
    if (hold) term.write(SYNC_OUTPUT_OFF);
    if (replay) noteReplayDrawn();
  });
}

// Tell crowd how much of this socket's output has arrived. For a shell, crowd
// then hands a slow link only what it can carry soon, and can drop the rest when
// the user presses Ctrl-C. On arrival, not once drawn: a hidden tab draws late,
// and would hold output back for no reason. A running total, so crowd can't lose
// count. An older crowd ignores the message.
const TERM_ACK_BYTES = 4096; // crowd keeps at least four times this in flight
function terminalAcks(socket) {
  let received = 0;
  let told = 0;
  return (bytes) => {
    received += bytes;
    if (received - told < TERM_ACK_BYTES || socket.readyState !== WebSocket.OPEN) return;
    told = received;
    socket.send(JSON.stringify({ type: 'ack', bytes: received }));
  };
}

function connectTerminalWs() {
  if (sessionDead) { hideTerminalSkeleton(); return; } // don't loop after an expired remote cookie (review Yellow); clear any overlay so the #679 scrim owns the screen
  // CROW-1027: this attach supersedes any queued auto-reconnect — drop it so two
  // sockets can't race on the shared window/term.
  clearTermReconnectTimer();
  // #677: cover this (re)attach — initial connect, auto-reconnect, and the
  // explicit Reload path — with the skeleton. Agent tab/session switches no
  // longer tear the socket down (CROW-1035); they raise the overlay from
  // switchAgentWindow instead. `painted` gates the hide to the FIRST PTY byte
  // of THIS socket.
  showTerminalSkeleton();
  let painted = false;
  termWs = new WebSocket(wsURL(terminalSocketPath()));
  termWs.binaryType = 'arraybuffer';
  termWs.onopen = () => {
    // Says that this page acks. Otherwise crowd learns it only once the first
    // replay has arrived whole, and until then sends a flood without a limit.
    termWs.send(JSON.stringify({ type: 'ack', bytes: 0 }));
    // Connected — this is the brief attach case, not a reconnect loop. Drop the
    // steady "Reconnecting…" treatment, reset the backoff, and (only now) arm
    // the safety auto-hide so the overlay never strands on a quiet PTY that
    // sends no immediate output. #687: this timer must NOT live in
    // showTerminalSkeleton, or it re-fires during the disconnect loop → strobe.
    setTerminalReconnecting(false);
    clearTerminalReloadPending(); // CROW-979: the header ↻ settles when we're attached again
    termReconnectDelay = 1000;
    clearTimeout(termSkelTimer);
    termSkelTimer = setTimeout(hideTerminalSkeleton, 1500);
    // A fresh PTY starts at a default winsize, so force the real size through
    // even if cols/rows match the previous socket, and fit synchronously so the
    // resize reaches the PTY before the scrollback replay (select-window) below.
    lastTermCols = 0;
    lastTermRows = 0;
    applyTermFit();
    if (typeof tuiBindOnOpen === 'function') tuiBindOnOpen();
    if (activeTerminal) {
      requestReplay(attachReplayLines());
      // Keep the attach bookkeeping truthful after any (re)connect — initial
      // connect, reloadTerminal, or a dropped-socket auto-reconnect (#673).
      attachedWindow = activeTerminal.window;
      // CROW-1027: the fit above races the replay's capture, which can rebuild a
      // one-screen (dead-wheel) buffer. Verify shortly after and re-capture if so.
      armScrollbackHeal();
    }
  };
  const ws = termWs;
  ws.startedAt = Date.now();
  const ack = terminalAcks(ws);
  termWs.onmessage = (event) => {
    ws.heardAt = Date.now();
    if (event.data instanceof ArrayBuffer) ack(event.data.byteLength);
    // The socket is still the previous session's window until the next
    // select-window. Drop those frames while the empty state is up.
    if (terminalDetached) return;
    if (event.data instanceof ArrayBuffer) {
      writeTerminalFrame(event.data);
      // Fade the skeleton out once the first real content has landed — rAF so
      // the hide follows the paint, not precedes it.
      if (!painted) { painted = true; requestAnimationFrame(hideTerminalSkeleton); }
    }
  };
  termWs.onclose = (event) => {
    // #687: a sustained disconnect must show ONE steady overlay, not strobe. So
    // don't hide here — keep the overlay up (idempotent showTerminalSkeleton is
    // a no-op if already loading) and switch it to the calm "Reconnecting…"
    // state; it clears on the first painted byte once reconnected. Only cancel
    // the connected-quiet safety auto-hide so it can't fire mid-loop and blank
    // the overlay. A dead session still stops reconnecting and hands off to the
    // #679 expired scrim.
    clearTimeout(termSkelTimer);
    termSkelTimer = null;
    // CROW-956: 1009 is crowd's per-message ceiling. The only thing big enough
    // to hit it on this socket is a paste — sendToPTY ships the whole clipboard
    // in one frame — and the reconnect below is otherwise indistinguishable
    // from a daemon restart, so the paste just silently vanished. A modal
    // rather than a term.write: the skeleton overlay goes up on this same path
    // and would hide an in-buffer notice, which the reconnect's scrollback
    // replay would then overwrite anyway.
    if (event && event.code === 1009) {
      alertModal('That paste was too large for the terminal — send it in smaller pieces.');
    }
    // A search or Select all was waiting for lines that won't come now.
    if (replayWait && replayWait.then.length) {
      showNoticeToast('The connection dropped while earlier output was loading. Try again once the terminal is back.');
    }
    // CROW-934: this path reconnects WITHOUT going through reloadTerminal, so it
    // needs the same teardown — a sync left in flight across the drop would have
    // the fresh attach's own replay consumed as its replay (#935 review).
    resetScrollbackSync();
    if (sessionDead) { hideTerminalSkeleton(); return; }
    setTerminalReconnecting(true);
    showTerminalSkeleton();
    // CROW-1027: track the id so a manual reload can cancel this before it fires
    // (null it first inside the callback so a later clear is a harmless no-op).
    termReconnectTimer = setTimeout(() => { termReconnectTimer = null; connectTerminalWs(); }, termReconnectDelay);
    termReconnectDelay = Math.min(termReconnectDelay * 2, 10000);
  };
  termWs.onerror = () => termWs.close(); // funnels to onclose (keeps overlay up)
}

// /rpc went silent and has opened again on another socket (rpc.js). This socket
// has no polls to notice a dead link by, and would sit frozen under "Connected".
// So it starts over, and at once, not at the end of a wait of up to 10 s, unless
// it brought something since `since`. Until /rpc is back it is left alone: the
// link may only have stalled.
function onTerminalLinkBack(since) {
  if (!termWs) return;
  if (termWs.readyState === 1 && termWs.heardAt > since) return;
  // As new as /rpc's own.
  if (termWs.readyState === 0 && Date.now() - termWs.startedAt < 3000) return;
  if (termWs.readyState <= 1) dropSocket(termWs);
  connectTerminalWs();
}

// Resize path (#661): in a browser the window `resize` event and normal page
// churn (flexbox, scrollbar appearance, devicePixelRatio changes) fire
// constantly, so an unguarded fit()+resize storms tmux with SIGWINCH and the
// grid thrashes into the corruption in the screenshot. Coalesce bursts to one
// fit per animation frame, drop no-op resizes, and never fit a 0×0/detached
// container (degenerate proposeDimensions makes a junk grid). Mirrors the
// desktop surface's applyFit/scheduleFit dedup in
// CrowTerminal/Resources/xterm/terminal.html.
let lastTermCols = 0;
let lastTermRows = 0;
let fitScheduled = false;

function applyTermFit() {
  if (!term || !fitAddon) return;
  // #667: a backgrounded surface must not become tmux's "latest" client and
  // steal the shared window size. Multiple surfaces (Tauri desktop, browser,
  // phone) share one grouped-session window whose size is `window-size latest`,
  // so an idle tab that fit()s + resizes on relayout would reflow the window for
  // the surface actually in use → the garbled rows from #661. Gate here: only
  // the focused/visible surface owns the size. It re-asserts on regaining focus
  // via takeTerminalOwnership() (window focus / visibilitychange).
  if (document.hidden || !document.hasFocus()) return;
  const node = document.getElementById('terminal');
  if (!node || !node.isConnected || node.clientWidth < 1 || node.clientHeight < 1) return;
  try { fitAddon.fit(); } catch (_) { return; }
  // Only tell the PTY when the grid actually changed — a same-size resize is a
  // needless SIGWINCH that makes the agent TUI re-reflow and clobber (#637).
  if (term.cols === lastTermCols && term.rows === lastTermRows) return;
  lastTermCols = term.cols;
  lastTermRows = term.rows;
  sendTermResize(false);
}

// Push cols/rows to the PTY. `ifNeeded` (CROW-1162) asks the daemon to skip the
// ioctl when the tmux window is already this size, so a tab-refocus can reclaim
// `window-size latest` without a same-size SIGWINCH. Ordinary fits (the grid
// actually changed) always ioctl.
function sendTermResize(ifNeeded) {
  if (!termWs || termWs.readyState !== WebSocket.OPEN) return;
  const msg = { type: 'resize', rows: term.rows, cols: term.cols };
  if (ifNeeded) msg.if_needed = true;
  termWs.send(JSON.stringify(msg));
}

// Coalesce a burst of resize/observer events into a single fit per frame. Used
// by the window `resize` listener and the container ResizeObserver; the WS-open
// path calls applyTermFit() directly so the PTY winsize is set synchronously
// before the scrollback replay (select-window).
function fitTerminal() {
  if (fitScheduled) return;
  fitScheduled = true;
  requestAnimationFrame(() => { fitScheduled = false; applyTermFit(); });
}

// #667: on regaining focus, re-assert this surface's size so it becomes tmux's
// "latest" client and reclaims the shared window size from whatever background
// surface last touched it — even if this surface's own grid didn't change (which
// applyTermFit's lastTermCols/lastTermRows dedup would otherwise swallow).
//
// CROW-1162: do NOT reset the dedup and force a same-size ioctl. TIOCSWINSZ
// always becomes tmux MSG_RESIZE, which redraws the client and SIGWINCHes the
// agent TUI even when cols/rows are unchanged. Fit locally; if the grid moved,
// send a real resize; if it didn't, send `if_needed` so the daemon ioctl's only
// when the *window* (another surface) actually differs. Wired to window `focus`
// and document `visibilitychange`.
function takeTerminalOwnership() {
  if (!term || !fitAddon) return;
  if (document.hidden || !document.hasFocus()) return;
  const node = document.getElementById('terminal');
  if (!node || !node.isConnected || node.clientWidth < 1 || node.clientHeight < 1) return;
  try { fitAddon.fit(); } catch (_) { return; }
  const same = term.cols === lastTermCols && term.rows === lastTermRows;
  lastTermCols = term.cols;
  lastTermRows = term.rows;
  sendTermResize(same);
}

// Same leading sequence as `TerminalCockpit.replayFrame` (CROW-606): home, clear
// screen, clear scrollback. Used on in-place agent switches instead of
// `term.reset()` — reset also clears `mouseTrackingMode` and other parser state
// tmux re-sends only as deltas, which is what parked Claude's caret below the
// TUI after #1036 (CROW-1035, CROW-1043).
const TERM_BUFFER_CLEAR = '\x1b[H\x1b[2J\x1b[3J';

function clearTermBuffer() {
  if (!term) return;
  // Our own ED3, not a replay: whatever the reader was looking at belongs to
  // the window being left, so drop the anchor noteScrollbackClear takes.
  try { term.write(TERM_BUFFER_CLEAR, () => { replayScrollAnchor = null; }); } catch (_) {}
}

function selectWindow(win, opts) {
  if (win == null) return;
  if (termWs && termWs.readyState === WebSocket.OPEN) {
    const msg = { type: 'select-window', window: win };
    if (opts && opts.replay === false) msg.replay = false;
    if (opts && opts.repaint) msg.repaint = true;
    if (opts && opts.lines) msg.lines = opts.lines;
    termWs.send(JSON.stringify(msg));
  }
}

// CROW-934: keep a shell's local history true to tmux's pane.
//
// Two things leave xterm with less than the pane holds.
//
//   * The attach asks only for the newest ATTACH_REPLAY_LINES. A full history is
//     megabytes, it arrives as one message, and everything typed waits behind it
//     on the same socket. On a slow link that left the terminal dead for tens of
//     seconds after every page load and reconnect.
//   * tmux collapses pane redraws when the attached client can't drain them fast
//     enough, and the browser IS that slow client. Measured against the bundled
//     config: `seq 1 20000` leaves all 19 989 lines in the pane's own history,
//     but a browser-paced reader receives only ~337 of them (a raw reader gets
//     19 768). So output that arrived live may have holes (CROW-1026).
//
// crowd's `select-window` reply carries the authoritative copy (`capture-pane`,
// CROW-606) and REBUILDS the buffer in place, so asking again is idempotent.
// There are three reasons to ask:
//
//   * The reader reached the top and lines are missing: fetch all of it.
//   * The reader scrolled up into live output: fetch the newest lines again,
//     which fills the holes (`healScrollback`).
//   * ⌘F and Select all work on the lines xterm has, so they fetch what is
//     missing first (`withAllScrollback`). When it can't be fetched, they say so.
//
// Nothing is fetched for a reader at the live edge. Until this was so, a
// command whose output scrolled was followed 400 ms later by the full history.
//
// Only a PLAIN SHELL is eligible. An agent surface, alt-buffer OR inline, must
// not mid-session re-capture (CROW-1048). Cursor never issues smcup; its live
// bytes ARE the transcript, and re-injecting capture-pane onto that already-
// painted chrome is how the idle prompt tip, model line, and cwd stacked after
// every tool call. So an agent can't fetch older lines later, and its attach
// still asks for everything (`attachReplayLines`).
//
// `onScroll` is NOT a user-scroll event: xterm fires it for every line pushed at
// the bottom, and a viewport the user parked at the top stays pinned at
// `ydisp === 0`. Three brakes keep that from becoming a capture per output line
// (#935 review):
//
//   * One replay at a time (`replayWait`).
//   * A heal needs output with possible holes (`scrollbackDirty`) in view: rows
//     down to `scrollbackSyncMark` came from a replay and have no holes.
//   * Heals are HYDRATE_MIN_INTERVAL_MS apart, and so is a fetch of everything
//     because of holes, which also happens only once per arrival at the top.
//     Fetching the lines a short replay left out isn't held to that: once it
//     lands, there are none left to fetch.
const ATTACH_REPLAY_LINES = 2000;
const HYDRATE_MIN_INTERVAL_MS = 5000;
// How long to wait for a replay that never comes: crowd sends none when tmux
// can't be read. Long, because a full history takes over a minute at 50 KB/s and
// asking twice only makes it later.
const REPLAY_WAIT_MAX_MS = 120000;
let replayWait = null; // { lines, then } while a replay we asked for is on its way
let replayWaitTimer = null;
let scrollbackPartial = false; // the last replay stopped short of the pane's oldest line
let scrollbackDirty = true; // live output since the last replay may have lines missing
let scrollbackSyncMark = null; // xterm marker: every row down to it came from a replay
// The menu's Clear emptied this page's buffer, and no replay has filled it since.
// The pane still holds what was cleared, so a fetch would bring all of it back:
// Select all would copy 50,000 old lines instead of the last command's output.
let scrollbackCleared = false;
let topFetchDue = false; // the reader reached the top while lines were missing
let lastHydrateAt = 0;
let lastViewportY = 0; // previous scroll position, to detect arrival at the top
let lastAtLiveEdge = true; // ...and leaving the bottom

// CROW-1027: post-attach scrollback self-heal. The reload/attach fits (resizes)
// the pane immediately before select-window replays it, so `capture-pane` can run
// mid-reflow and come back ONE screen tall — the replay's ESC[3J then wipes what
// little history the buffer had, leaving `baseY === 0` and a dead wheel. A brief
// settle after attach, then a re-capture when the buffer really is one screen
// tall, rebuilds it against a now-settled pane. Gated on `baseY === 0` so a
// healthy attach (the common case) sends nothing, and bounded so it never loops.
const SCROLLBACK_HEAL_MS = 250; // distinct from 1500 (skeleton) / 10000 (reload settle)
const SCROLLBACK_HEAL_MAX = 2; // bounded re-captures — accept a genuine one-screen pane after this
let scrollbackHealTimer = null;
let scrollbackHealLeft = 0;

// CROW-1026: the reader can stop on a hole anywhere. Debounce off `onScroll`:
// the timer re-arms on each scroll AND each output line, so it fires once, only
// after both have gone quiet.
const HYDRATE_SCROLL_IDLE_MS = 400;
let hydrateIdleTimer = null;

// How much history an attach asks for: ATTACH_REPLAY_LINES further up than the
// reader, which leaves room for output printed while disconnected. undefined is
// all of it, for an agent. A reader far up must not cost the whole history again
// on every reconnect: crowd closes a socket whose ping waits more than 30
// seconds, so on a very slow link each of those replays ended in the next one.
function attachReplayLines() {
  if (activeSurfaceIsAgent()) return undefined;
  const buf = term && term.buffer && term.buffer.active;
  return ATTACH_REPLAY_LINES + (buf ? buf.baseY - buf.viewportY : 0);
}

// Ask crowd for the pane's newest `lines` rows of history (all of it without).
// `then` runs once they are drawn.
function requestReplay(lines, then) {
  if (!activeTerminal || activeTerminal.window == null) return;
  if (!termWs || termWs.readyState !== WebSocket.OPEN) return;
  replayWait = { lines, then: then ? [then] : [] };
  clearTimeout(replayWaitTimer);
  replayWaitTimer = setTimeout(giveUpReplay, REPLAY_WAIT_MAX_MS);
  setHistoryLoading(!activeSurfaceIsAgent());
  selectWindow(activeTerminal.window, { lines });
}

function finishReplayWait() {
  const wait = replayWait;
  replayWait = null;
  clearTimeout(replayWaitTimer);
  replayWaitTimer = null;
  setHistoryLoading(false);
  if (wait) for (const fn of wait.then) fn();
}

// No replay came. What waited for it runs on the lines that are here, and says so.
function giveUpReplay() {
  if (replayWait && replayWait.then.length) {
    showNoticeToast('Couldn’t load earlier output. This covers only the lines already here.');
  }
  finishReplayWait();
}

// Shows "Loading earlier output…" over the top rows. CSS waits a moment before
// it appears, so a fast link never flashes it.
function setHistoryLoading(on) {
  const wrap = document.getElementById('terminal-wrap');
  if (wrap) wrap.classList.toggle('history-loading', on);
}

// Every replay starts with TERM_BUFFER_CLEAR, and nothing else on this socket
// does: tmux never forwards an ED3 (see noteScrollbackClear).
function isReplayFrame(bytes) {
  for (let i = 0; i < TERM_BUFFER_CLEAR.length; i++) {
    if (bytes[i] !== TERM_BUFFER_CLEAR.charCodeAt(i)) return false;
  }
  return true;
}

// Output that stays on one row: what typing and editing a command line looks
// like. Text, CR, BS, BEL, and the sequences tmux uses for them.
const ROW_TEXT = /^(?:[\x08\x0d\x07\x20-\x7e\x80-\xff]|\x1b\[[0-9;]*[@CDGKPXm]|\x1b\[\?(?:12|25|2026)[hl]|\x1b\(B)*$/;

// Whether a message may mean lines left the screen, which are the only ones that
// can be missing. That takes a line feed, a scroll, or a redraw that visits other
// rows, so anything not known to stay on the cursor's row counts. A wrong guess
// costs one fetch too many, never a line missing without a word. What the screen
// looks like afterwards says nothing: Ctrl-L leaves the same prompt whatever was
// printed before it. Nor does how far the buffer grew: tmux repaints instead of
// scrolling, so a burst of 2,000 lines adds 0 to 6 rows.
function mayLeaveCursorRow(bytes) {
  let text = '';
  for (let i = 0; i < bytes.length; i++) text += String.fromCharCode(bytes[i]);
  return !ROW_TEXT.test(text);
}

// Per-message bookkeeping, in the order the messages arrive. A replay was
// captured after everything sent before it, so only later output can have holes.
function noteTerminalFrame(replay, bytes) {
  if (replay) scrollbackDirty = false;
  else if (!scrollbackDirty) scrollbackDirty = mayLeaveCursorRow(bytes);
}

// A replay is in the buffer and the reader is back in place.
function noteReplayDrawn() {
  const buf = term && term.buffer && term.buffer.active;
  if (!buf) return;
  // A cut-off replay is exactly `lines` of history plus the pane's screen. An
  // older crowd ignores `lines` and sends everything; that reads as cut off too,
  // and costs one more fetch if the reader goes to the top. One that comes after
  // the page gave up on it proves nothing about what is missing.
  if (replayWait) scrollbackPartial = !!replayWait.lines && buf.baseY + term.rows >= replayWait.lines;
  scrollbackCleared = false;
  // On the last row of history, not on the screen: xterm drops a marker when its
  // row is erased, and tmux erases the screen's rows all the time.
  if (scrollbackSyncMark) scrollbackSyncMark.dispose();
  scrollbackSyncMark = buf.baseY > 0 && typeof term.registerMarker === 'function'
    ? term.registerMarker(-buf.cursorY - 1) : null;
  topFetchDue = false;
  lastViewportY = buf.viewportY;
  lastAtLiveEdge = buf.viewportY >= buf.baseY;
  finishReplayWait();
  // The attach check waits for this rather than asking again while the first
  // replay is still on its way.
  if (scrollbackHealLeft > 0 && scrollbackHealTimer === null) verifyScrollbackAfterAttach();
  // They may have reached the top while this was on its way.
  if (scrollbackPartial && buf.viewportY === 0) maybeHydrateScrollback();
}

// `scrollbackPartial` stays as it is until the lines are here. If none come, the
// page still knows that it lacks them, and asks again after REPLAY_WAIT_MAX_MS
// at the soonest.
function fetchAllScrollback(then) {
  requestReplay(undefined, then);
}

// Whether a shell's buffer may lack lines the pane has: older ones not fetched
// yet, or live output that came thinned. What the user cleared isn't missing.
function scrollbackIncomplete() {
  return !activeSurfaceIsAgent() && !scrollbackCleared && (scrollbackPartial || scrollbackDirty);
}

// Whether lines printed since the menu's Clear may be missing. They can't be
// fetched without bringing back what was cleared, so the reader is told instead.
function clearedWithGaps() {
  return !activeSurfaceIsAgent() && scrollbackCleared && scrollbackDirty;
}

// Run `fn` once xterm holds the pane's whole history: right away when it does.
function withAllScrollback(fn) {
  if (activeSurfaceIsAgent()) { fn(); return; }
  if (clearedWithGaps()) {
    showNoticeToast('Some output since you cleared may be missing here. “Reload terminal” brings all of it back.');
  }
  if (replayWait) {
    replayWait.then.push(replayWait.lines ? () => withAllScrollback(fn) : fn);
    return;
  }
  if (!scrollbackIncomplete() || !termWs || termWs.readyState !== WebSocket.OPEN) { fn(); return; }
  fetchAllScrollback(fn);
}

// Shared by reloadTerminal and the onclose auto-reconnect: both tear the socket
// down, and a replay still on its way is lost with it.
function resetScrollbackSync() {
  clearTimeout(hydrateIdleTimer); // CROW-1026: drop a pending mid-buffer re-sync too
  hydrateIdleTimer = null;
  if (replayWait) replayWait.then = []; // meant for the buffer being left
  finishReplayWait();
  scrollbackDirty = true;
  scrollbackCleared = false;
  topFetchDue = false;
  lastHydrateAt = 0; // the new surface gets its own budget, not the old one's
  lastViewportY = 0; // ...and its own scroll history, not the old one's position
  lastAtLiveEdge = true;
  // CROW-1027: drop any pending self-heal — a fresh attach arms its own.
  clearTimeout(scrollbackHealTimer);
  scrollbackHealTimer = null;
  scrollbackHealLeft = 0;
}

// CROW-1027: arm the post-attach scrollback check. Called from onopen after
// select-window, so it runs once per (re)attach; resetScrollbackSync clears it on
// the next teardown.
function armScrollbackHeal() {
  clearTimeout(scrollbackHealTimer);
  scrollbackHealLeft = SCROLLBACK_HEAL_MAX;
  scrollbackHealTimer = setTimeout(verifyScrollbackAfterAttach, SCROLLBACK_HEAL_MS);
}

// If the attach's replay rebuilt a one-screen buffer (`baseY === 0`) on a surface
// that owns its scrollback locally, re-issue one select-window so crowd re-captures
// the pane — by now the resize's reflow has settled, so the capture carries the
// full history and the wheel comes back. A healthy buffer (`baseY > 0`) sends
// nothing. Bounded by scrollbackHealLeft so a genuinely one-screen pane is accepted
// rather than re-captured forever.
//
// Only a replay that has been drawn can be judged. `baseY === 0` while the first
// one is still on its way is not a one-screen pane, and asking again then only
// makes the wait longer.
function verifyScrollbackAfterAttach() {
  scrollbackHealTimer = null;
  if (!term || !activeTerminal) return;
  // Only a TRUE alt-buffer agent (Claude Code that entered the alt screen)
  // forwards the wheel and has no local scrollback to repair (AC #3). An inline
  // agent — Cursor, or an inline-rendering Claude build (CROW-1023) — keeps the
  // unified 50k and CAN land on a one-screen buffer after a resize-then-capture
  // attach, so connect/reload still heals. This is NOT the same gate as
  // maybeHydrateScrollback: that skip is mid-session (CROW-1048); this heal is
  // first-attach only and is not armed from switchAgentWindow.
  if (activeSurfaceIsAgent() && activeSurfaceUsesAltScreen()) return;
  if (activeTerminal.window == null) return;
  if (!termWs || termWs.readyState !== WebSocket.OPEN) return;
  const buf = term.buffer && term.buffer.active;
  if (!buf || buf.type === 'alternate') return;
  if (replayWait) return; // noteReplayDrawn calls back
  if (buf.baseY > 0 || scrollbackHealLeft <= 0) { // healthy, or a real one-screen pane
    scrollbackHealLeft = 0;
    return;
  }
  scrollbackHealLeft -= 1;
  requestReplay(attachReplayLines()); // re-capture against the now-settled pane
  scrollbackHealTimer = setTimeout(verifyScrollbackAfterAttach, SCROLLBACK_HEAL_MS);
}

// Fill holes the thinned live stream left where the reader is looking. Asks for
// the newest lines only, at least down from where they are, so it costs the same
// whatever the pane holds. Older lines they had fetched go with it; the top
// fetches those again.
function healScrollback() {
  if (activeSurfaceIsAgent()) return; // CROW-1048
  if (replayWait || !scrollbackDirty) return;
  const buf = term.buffer.active;
  const mark = scrollbackSyncMark;
  if (mark && !mark.isDisposed && buf.viewportY + term.rows <= mark.line + 1) return;
  const now = Date.now();
  const wait = lastHydrateAt + HYDRATE_MIN_INTERVAL_MS - now;
  if (wait > 0) { scheduleHydrateIdle(wait); return; }
  lastHydrateAt = now;
  requestReplay(Math.max(ATTACH_REPLAY_LINES, buf.baseY - buf.viewportY + term.rows));
}

// Scroll xterm's own buffer, for the wheel and for touch.
function scrollLocal(lines) {
  if (lines < 0) healEmptyScrollback();
  term.scrollLines(lines);
}

// Looking up with no history here at all. tmux scrolls several lines with one
// `CSI n S`, and xterm doesn't keep those. After a fast command it can have
// nothing to scroll, and then it reports no scroll, so nothing else would notice
// that the pane has lines to show.
function healEmptyScrollback() {
  const buf = term.buffer && term.buffer.active;
  if (buf && buf.baseY === 0 && !scrollbackCleared) healScrollback();
}

// The reader is at the top: fetch everything when lines are missing.
function hydrateTop() {
  if (replayWait) return; // noteReplayDrawn looks again
  if (!scrollbackPartial) {
    if (!topFetchDue) return;
    const now = Date.now();
    const wait = lastHydrateAt + HYDRATE_MIN_INTERVAL_MS - now;
    if (wait > 0) { scheduleHydrateIdle(wait); return; }
    lastHydrateAt = now;
  }
  topFetchDue = false;
  fetchAllScrollback();
}

function scheduleHydrateIdle(ms) {
  clearTimeout(hydrateIdleTimer);
  hydrateIdleTimer = setTimeout(hydrateWhenIdle, ms);
}

function hydrateWhenIdle() {
  if (!term) return;
  if (activeSurfaceIsAgent()) return; // defense in depth (CROW-1048 / #1047)
  const buf = term.buffer.active;
  if (buf.viewportY >= buf.baseY) return; // nobody is reading history
  if (buf.viewportY === 0 && !scrollbackCleared) hydrateTop(); // arrived during the cooldown
  else healScrollback();
}

function maybeHydrateScrollback() {
  if (!term) return;
  // CROW-1048: don't even arm the idle timer on an agent TUI. Agents never
  // re-capture, but onScroll fires per output line and a 400ms timer per line
  // is wasted work — and a future edit that widened the capture gate would
  // silently re-stack Cursor chrome after every tool call.
  if (activeSurfaceIsAgent()) return;
  const buf = term.buffer.active;
  const atLiveEdge = buf.viewportY >= buf.baseY;
  const arrivedAtTop = buf.viewportY === 0 && lastViewportY !== 0;
  const leftLiveEdge = lastAtLiveEdge && !atLiveEdge;
  lastViewportY = buf.viewportY;
  lastAtLiveEdge = atLiveEdge;
  if (atLiveEdge) return; // includes `baseY === 0`: no history to look at
  scheduleHydrateIdle(HYDRATE_SCROLL_IDLE_MS);
  if (buf.viewportY === 0 && !scrollbackCleared) {
    if (arrivedAtTop) topFetchDue = scrollbackIncomplete();
    hydrateTop();
  } else {
    topFetchDue = false;
    if (leftLiveEdge || arrivedAtTop) healScrollback();
  }
}

// Which tmux window this shared surface shows changes on both a terminal-tab
// switch (switchTerminal) and a session switch (refreshTerminals).
//
// Shells keep the #673 full reload (term.reset + fresh socket): a plain
// select-window on the live socket left the grid mismatched when another
// surface had reshaped the window, and only Reload recovered it.
//
// Agent TUIs must NOT take that path (CROW-1035). The reload opens a new
// PTY and re-sizes it, which SIGWINCHes the agent. Switch those in place:
// clear the local buffer so the previous window's cells don't leak (not
// `term.reset()` — that also clears modes tmux won't re-send), then
// select-window on the live socket. No new PTY and no same-size SIGWINCH
// (#637). The select replays the pane's history, so an inline agent keeps its
// earlier conversation (CROW-1403); crowd skips that capture for a pane in the
// alt buffer.
//
// Only act when the target window differs, so background refreshes /
// re-clicking the active tab don't churn. When the socket isn't open yet,
// connectTerminalWs's onopen selects this window against a fresh surface.
let attachedWindow = null;
// CROW-1295: set while the selected session has no terminal, so the shared
// socket keeps streaming the previous window without painting or accepting
// keystrokes for it. Cleared once a real terminal is attached again.
let terminalDetached = false;
function attachWindow(win) {
  if (win == null || win === attachedWindow) return;
  attachedWindow = win;
  if (!termWs || termWs.readyState !== WebSocket.OPEN) return;
  if (activeSurfaceIsAgent()) { switchAgentWindow(win); return; }
  reloadTerminal();
}

// In-place window switch for agent TUIs. See attachWindow.
function switchAgentWindow(win) {
  if (!term) return;
  showTerminalSkeleton();
  clearTimeout(termSkelTimer);
  termSkelTimer = setTimeout(hideTerminalSkeleton, 1500);
  clearTermBuffer();
  applySurfaceScrollback();
  resetScrollbackSync();
  // CROW-1403: replay. Skipping it (CROW-1035/1048) cleared xterm and let tmux
  // repaint only the visible screen, so an inline agent's earlier conversation
  // was gone after every switch until a Reload. The stacking that made the
  // replay look harmful was the replay frame painting the screen one row low
  // (it trimmed the blank row under the agent's footer). The frame now keeps
  // every row and restores tmux's cursor, so the replayed screen and the live
  // redraw agree. crowd still skips the capture for a pane in the alt buffer.
  //
  // #1678: `repaint`, because the buffer was just cleared. tmux redraws a
  // client only when its window changes, and the socket can already be on
  // `win`. Coming back from an SDK session does that: showNoTerminalPane
  // detached without a select, so the socket stayed on the window you left,
  // and an idle alt-buffer agent stayed blank until Reload. With the flag,
  // crowd redraws when the window didn't change and leaves a real switch to
  // tmux's own redraw.
  selectWindow(win, { repaint: true });
  // CROW-1091: run the SAME sizing step the reload/connect attach runs, which
  // this in-place path had skipped. `reloadTerminal`/onopen call `applyTermFit()`
  // on attach — and `fitAddon.fit()` re-syncs xterm's scroll area, which is what
  // gives the history scrollbar its geometry — so a shell switch already resized
  // itself. The agent in-place switch (CROW-1035) did neither, so a switched-in
  // surface kept the previous window's grid geometry and its scrollbar sizing
  // until a manual reload re-ran the fit — the reported "no scroll bar until
  // refresh." Fit here too (deferred a frame via fitTerminal so it measures the
  // pane at its settled post-switch layout — the tab bar / header height differs
  // between session kinds), and re-check the pinned-visible class right away so it
  // reflects the switched-in buffer instead of the previous window's. No new
  // PTY, so this stays clear of the CROW-1035 24×80 attach; a same-size switch
  // fits to identical cols/rows, so applyTermFit sends no SIGWINCH (#637).
  //
  // CROW-1162: this is the same coalesced `fitTerminal` the container
  // ResizeObserver uses, so a post-switch layout settle does not double-fire a
  // PTY resize — both collapse to one applyTermFit per animation frame.
  fitTerminal();
  updateTerminalScrollbar();
  // Do not arm CROW-1027 here. In-place switch has no new PTY and no
  // SIGWINCH, so the mid-reflow one-screen capture that heal exists for
  // cannot happen, and a second select-window 250ms later would only
  // repeat the replay above. Connect/reload still arm the heal: that
  // attach really does resize first.
}

// Right-click "Reload terminal" (#661): recover a corrupted/thrashed surface
// without a full browser refresh. Reset the xterm buffer to drop the mangled
// grid, then force a clean WebSocket reconnect — the fresh attach re-fits and
// re-selects the window (onopen), so crowd replays the pane's tmux scrollback
// and repaints against a now-stable layout. Same recovery a page reload gives,
// scoped to the terminal surface. Detach the old socket's handlers first so its
// onclose/onerror can't reconnect or close the new socket (they reference the
// module-level termWs, which we're about to reassign).
function reloadTerminal() {
  if (!term) return;
  try { term.reset(); } catch (_) {}
  replayScrollAnchor = null; // the reset already sent the reader to the live edge
  lastTermCols = 0;
  lastTermRows = 0;
  // CROW-934: the reconnect re-selects the window, so crowd replays the pane
  // anyway — drop any in-flight re-sync (its restore would fight the fresh
  // attach) and treat the rebuilt buffer as needing one again.
  resetScrollbackSync();
  // CROW-1027: cancel a queued auto-reconnect so it can't open a second socket
  // that races the one we're about to build on the shared window/term.
  clearTermReconnectTimer();
  if (termWs) {
    const old = termWs;
    old.onopen = old.onmessage = old.onclose = old.onerror = null;
    try { old.close(); } catch (_) {}
    termWs = null;
  }
  connectTerminalWs();
}
