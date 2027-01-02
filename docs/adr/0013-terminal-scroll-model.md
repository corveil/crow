# 0013 — Terminal scroll model: per-surface hybrid (unified scrollback for shells, native alt-screen for agent TUIs)

- **Status:** Accepted
- **Date:** 2026-07-23
- **Deciders:** @dhilgaertner

## Context

Crow's web terminal delivers a **single unified xterm.js scrollback**: the browser wheel scrolls a 50k-line buffer and, on (re)connect, the daemon replays the pane's full tmux history back into it (`capture-pane -pe -S -50000`, CROW-606). To get there, Crow deliberately strips a full-screen app's scroll ownership at three layers:

1. `crow-tmux.conf` — `set -gw alternate-screen off` keeps inner apps in the pane's **main** buffer (no alt buffer).
2. `crow-tmux.conf` — `terminal-overrides ',xterm*:smcup@:rmcup@,screen*:smcup@:rmcup@'` cancels the **client's** alt-screen capability too.
3. `web/terminal.js` — `swallowMouseMode` drops the DECSET 1000–1016 mouse-tracking sequences an agent emits to claim the wheel; `enableWheelScroll` owns the wheel and scrolls xterm's buffer.

This model is a good fit for **line-streaming** output (shells, `git log`, build logs, review diffs — text flows down and never repaints). It is a **bad fit for a continuously repainting full-frame TUI** like Claude Code or Cursor. Issue #822 reported the symptom: scrolling up in the web terminal shows **stacked duplicate copies of the agent's TUI** instead of a clean transcript.

**Root cause, confirmed by spike #822.** Denied a fixed viewport, an agent's full-frame repaints (streaming tokens, spinner, every keystroke) land in a main buffer that is itself scrolling. Each screen-clear-and-redraw deposits the prior frame into the 50k scrollback as sediment. Scrolling up walks the fossil record of past frames.

The spike measured this directly. Against the **live** tmux server, a Claude Code pane sat in the main buffer (`alternate_on=0`) with history accumulating while idle, and `capture-pane` showed the same footer stacked 3× in one pane's scrollback. An isolated-tmux A/B harness (a repainting TUI mimic) made it deterministic:

| Config | `alternate_on` | `history_size` | Stacked footer copies in scrollback |
|--------|:---:|:---:|:---:|
| `alternate-screen off` (current) | 0 | 1641 | **42** |
| `alternate-screen on` | 1 | **0** | **1** (the live frame only) |

Prior work healed a *related* degradation (stale alt-screen / 5000-line windows, #804/#821) but did not address this: the duplicate-frame artifact is a property of the core scroll model, not of degraded windows. The rationale for that model is today scattered across `crow-tmux.conf` comments and ADR-0001 (which is about tmux-as-backend, not scrolling); this ADR gives the scroll model its own record.

## Decision

Crow adopts a **per-surface hybrid** terminal scroll model:

- **Plain shell / review surfaces** keep the unified xterm.js scrollback (the current behavior): `alternate-screen off`, output flows into the 50k history, CROW-606 replay restores it, the browser wheel scrolls xterm.
- **Agent-TUI surfaces** (Claude Code, Cursor, and the Manager, which runs one too) own their own viewport and scrollback like a naked terminal: the daemon sets `alternate-screen on` **per agent window**, the client stops swallowing that window's mouse modes, and the wheel is forwarded to the app. No frame sediment because repaints stay in the alt buffer, which has no scrollback.

`swallowMouseMode` and `enableWheelScroll` become **conditional on surface kind** rather than global, sharing one predicate (`appOwnsScroll`): an agent surface, a real alternate buffer, or an app with active mouse tracking → the app owns the wheel; else xterm scrolls its scrollback. `enableTouchScroll` routes on the same predicate so touch and wheel can't disagree. How "agent surface" is determined is the crux, resolved below — it is *not* `buffer.active.type`.

This is the **Option B** of the spike. It is chosen over Option A (honor the alt screen everywhere) because A throws away the unified scrollback for *every* surface — regressing the exact behavior CROW-606, #776, and #777 were built to deliver — to fix a problem that only the repainting agent surfaces have.

### Resolved: how the client learns a surface is an agent TUI

The spike left this open, offering (a) scope the `smcup@/rmcup@` strip to non-agent surfaces, or (b) signal window-kind to the web client. **Option (a) turned out to be unimplementable**, verified against a live server during #824:

- `terminal-overrides` is a **server** option matched on the **client's `TERM`**, not on a window.
- `tmux list-clients` shows **one client serving every tab** — each web surface opens a single grouped `crowd-web-*` session and switches tabs with `select-window`. smcup is emitted once for the whole attachment, so there is no per-window client buffer state to scope.

So `term.buffer.active.type` is **permanently `'normal'`** on the web client, and routing on it cannot work. (The spike's Option B prototype did exactly that and was therefore inert: its `swallowMouseMode` early-return never fired, and its `mouseTrackingMode` fallback was suppressed by the very swallow it was meant to gate — a circular dependency that latched into the plain-shell path.)

**Chosen: (b), carried on the existing `list-terminals` RPC payload.** `crowd` emits a per-terminal `agent_surface` flag beside the existing `scrollback_degraded`, and `terminal.js` routes on it. The flag's source of truth is the `alternate-screen` **window option the daemon actually set**, read back via `#{alternate-screen}` in the same `list-windows` call that feeds degraded-detection — so daemon and client agree by construction, with no window-name matching. The `/terminal` socket was deliberately not used: its server→client direction is binary-only through a single writer task, so adding text frames would mean widening the stream type and racing that writer.

Classification is `SessionTerminal.isAgentSurface(session:)` — a managed work terminal, **or** a Manager session's terminal that carries a launch `command`. Every part is load-bearing, and the simpler alternatives all fail:

- `agentKind` never discriminates: it always resolves to a configured default, so every terminal has one.
- `trackReadiness` is `false` for Manager sessions, precisely because they launch the agent via `command`.
- `isManaged` **alone** under-classifies: `createManagerTerminal` builds its row without that flag, so it takes the memberwise default of `false` — yet the Manager runs a full-frame repainting agent and is one of the windows #822 was reported against.
- Session kind **alone** over-classifies in the other direction: a Manager session can hold additional plain shells (`new-terminal` with just a `session_id`), and those are line-streaming surfaces that must keep the unified scrollback. The `command != nil` test separates the Manager's agent terminal from them.

Boundary accepted: an extra Manager-session terminal created with an explicit `--command` is treated as an agent surface. The alternative is persisting a new per-terminal field; the cost here is only that a hand-launched full-screen program in that one spot gets the naked-terminal scroll model.

The predicate lives in `CrowCore` because the daemon needs it twice — to set the window option at creation/adopt, and as the `list-terminals` fallback before a window exists — and those two must not drift apart.

### Amendment — #850: forward an agent's wheel ONLY while it is mouse-tracking

The original decision forwarded an agent surface's wheel to the app unconditionally, expecting the app to scroll its own transcript "like a naked terminal." In practice Claude Code and Cursor do **not** enable mouse tracking at their idle prompt, so the forward fell to `sendScrollToPTY`'s cursor-key branch — and the agent read those arrow keys as **input-history navigation**, not scrollback (#850). Every wheel notch stepped through past prompts.

`appOwnsScroll` is refined so a **known agent surface forwards only while it is actively mouse-tracking** (the wheel becomes an SGR wheel button it scrolls its transcript with). At a plain prompt (no tracking) the wheel scrolls xterm's local viewport instead — on the scrollback-less alt buffer a harmless no-op, but never history nav. This is the behavior the desktop terminal and `web/terminal.html` already had (neither forwards a non-mouse wheel), so the amendment brings `terminal.js` to parity across surfaces. `enableTouchScroll` shares the predicate, so touch-drag matches. The alt-screen model itself is unchanged; only the wheel/touch *routing* on an agent surface is tightened. The cursor-key branch of `sendScrollToPTY` survives solely as the pre-classification alt-buffer fallback for genuine full-screen apps (less/vim).

### Amendment — #1008: inline-rendering agent surfaces need a second sediment kill

ADR-0013 assumed every agent TUI would *enter* the alt buffer once Crow set `alternate-screen on`. tmux can only *honor* an app's `smcup`; it cannot force an app that never requests it. Live measurement against `crow-tmux.sock` (2026-08-13) showed Claude Code at `alternate_on=1 history_size=0`, and every Cursor window — including a Cursor Manager — at `alternate_on=0` with `history_size` climbing through thousands of lines while `alternate-screen on` sat inert. Cursor's `agent` CLI has no fullscreen / TUI-mode flag. The classifier and the window option were not the bug; the model had no path for an agent surface that paints inline.

Two additions, keyed off a per-agent capability rather than a Cursor special case (ADR-0014):

1. **`CodingAgent.usesAlternateScreen`.** Claude Code is `true`. The protocol default is `false` (inline renderer) so an unverified harness takes the clamp rather than silently accumulating sediment. Opt in with `true` once a live pane shows `alternate_on=1`.
2. **For `usesAlternateScreen == false`, clamp the window's `history-limit` to 0 at birth** (session-option sandwich around `new-window`; the limit is frozen at creation, so a later `setw` does not stick). Crow still sets `alternate-screen on` so `list-terminals` `agent_surface` — sourced from that option — stays the same signal. The client additionally caps the shared xterm's `scrollback` to 0 while an agent surface is attached, because the wheel at a non-mouse-tracking prompt scrolls xterm's *local* viewport (#850) and live attach bytes would otherwise fossilize there even when tmux history is empty. Plain shells keep the unified 50k + CROW-606 replay.

`isScrollbackDegraded` treats an agent window at `history-limit 0` as healthy; a plain shell at 0 is still a CROW-804 casualty. Existing inline-agent windows cannot have their cap retrofitted on adopt — Recreate remains the tmux-side path; the client scrollback cap is the immediate wheel fix without a restart.

### Amendment — #1010: inline agents are a third surface class, not a sediment case

#1008/#1009 treated every `agent_surface` as needing a scrollback-less buffer. That premise is false for Cursor. Live capture against `crow-tmux.sock` (2026-08-13) of a Cursor window's 900+ line history showed each distinctive footer/banner element **exactly once** — a clean transcript, not stacked frames. Cursor neither mouse-tracks at its prompt (`mouse_any=0`) nor enters the alt buffer (`alternate_on=0`). `appOwnsScroll` is therefore `false` and the wheel falls to the #850 local-viewport path. Capping that viewport to 0 (`applySurfaceScrollback` keyed on `agent_surface`) made the wheel a no-op. Claude Code was unaffected: it mouse-tracks and lives in the alt buffer, so its wheel is forwarded as SGR.

There are **three** surface classes, not two:

| Surface | Example | `agent_surface` | `usesAlternateScreen` | Scrollback | Wheel |
|---|---|---|---|---|---|
| Plain shell | `git log`, review diffs | false | n/a | unified 50k + CROW-606 replay | local viewport |
| Alt-buffer agent TUI | Claude Code | true | true | none (alt buffer; client cap 0) | forwarded while mouse-tracking |
| Inline-streaming agent | Cursor | true | false | unified 50k + CROW-606 replay | local viewport (same as a shell) |

`agent_surface` (the `alternate-screen` option read-back) stays the wheel/mouse-swallow axis. Scrollback removal gates on `usesAlternateScreen` / `uses_alternate_screen` instead:

1. **Server.** The CROW-1008 `history-limit 0` sandwich around `new-window` for `usesAlternateScreen == false` is retracted. Inline agent windows are born at the unified 50k. Alt-buffer agents never needed the clamp (the alt buffer has no history). Leftover windows born under the clamp fail the history floor and are badged ⚠ Recreate — the limit is frozen at birth.
2. **Client.** `applySurfaceScrollback` caps xterm `scrollback` to 0 only when `agent_surface && uses_alternate_screen`. An inline agent, a plain shell, or a missing flag (older daemon) keeps `UNIFIED_SCROLLBACK`.
3. **Plumbing.** `list-terminals` grows a sibling `uses_alternate_screen` flag, sourced from `AgentRegistry.usesAlternateScreen(for:)` (the same capability `registerTerminal` already received). `agent_surface` is unchanged.

The `usesAlternateScreen` capability itself stays (ADR-0014): Claude Code is `true`, the protocol default is `false`. Unknown/nil kinds now resolve `false` so an unverified harness keeps the wheel rather than losing it.

### Amendment — #1023: `uses_alternate_screen` is per-window RUNTIME-detected, not a per-kind capability

#1010 sourced `uses_alternate_screen` from the static `CodingAgent.usesAlternateScreen` capability (Claude Code `true`). That assumes a harness's alt-buffer behavior is a property of the *kind*. It isn't — it is a property of the **build**. Live diagnosis on 2026-08-14 across two machines, both on latest crow, found two Claude Code builds that diverge:

| Claude Code build | `alternate_on` | `mouse_any` | Renders | Scroll under #1010 |
|---|:---:|:---:|---|---|
| `2.1.233` | 1 | 1 | alt buffer, full-frame repaint | works — SGR-forwarded wheel |
| the reported build (version TODO — capture `claude --version` on the inline machine) | 0 | 0 | **inline** (main buffer), streams | **dead** — capped-0, wheel no-op, no gutter |

For the inline build, the hardcoded `usesAlternateScreen = true` is simply wrong: `applySurfaceScrollback` caps its xterm scrollback to 0 (nothing to wheel, no reserved gutter → no scrollbar) *and* `appOwnsScroll` never forwards the wheel (not mouse-tracking) → `term.scrollLines()` against a zero-length buffer, a silent no-op. This is the unrestored half of #1009 (which #1014 fixed for inline agents *by kind* — but the kind is `claudeCode`, so an inline Claude was excluded). An inline Claude's transcript is a clean native scrollback — the #1010 Cursor case exactly (confirmed on live data: a `Cursor` Manager window on the `2.1.233` machine sat at `alternate_on=0` with a clean, non-stacked 628-line transcript).

A per-kind value cannot describe both builds. **The `alternate-screen` window OPTION** (which sources `agent_surface`) is always `on` for an agent window and so cannot tell them apart either. Only the **runtime `#{alternate_on}` pane state** — which the daemon *already reads* in `listWindowScrollback` for CROW-804 degraded-detection, then discarded — separates an app that entered the alt buffer from one that never did.

`uses_alternate_screen` therefore moves from the static capability to a **per-window runtime detection, latched sticky**:

1. **Server.** `windowScrollbackClassification` returns a third set, `altBuffer`, maintained by the pure `TmuxBackend.updatedAltBufferLatch`: the union of every window ever observed at `alternate_on=1`, pruned to windows that still exist. **Sticky** so a build that enters the alt screen once keeps the capped-0 model through its transient main-buffer drops (a shell-out, exit) instead of flip-flopping xterm's scrollback every poll; the latch is also cleared per index at (re)registration and kill so a recycled tmux index never inherits a stale observation. No extra tmux round-trip — the value rides the existing `list-windows` read.
2. **Emission.** `list-terminals` reports `uses_alternate_screen = altBuffer.contains(windowIndex)` when tmux answered and the terminal has a window; otherwise (pre-window, or read failure) it falls back to the static `AgentRegistry.usesAlternateScreen` prior — mirroring exactly how `agent_surface` falls back to `isAgentSurface`.
3. **Client — one nudge, else no rewiring.** `applySurfaceScrollback` and `fireScrollbackCapture` already gate on `agent_surface && uses_alternate_screen`, so the inline Claude inherits the Cursor treatment (unified 50k, CROW-606 replay, CROW-934 hydrate, CROW-1020 grabbable bar, #850 local wheel) for free. Because `list-terminals` is not polled, `maybePollAltScreenLatch` re-reads it on a bounded schedule while the attached surface is an unlatched agent, so an alt-buffer build's cap-to-0 isn't stranded behind the first (pre-alt) snapshot. One consistency fix: `verifyScrollbackAfterAttach` (CROW-1027 post-attach one-screen heal) moves off `agent_surface`-alone onto the same `&& uses_alternate_screen` axis, so an inline agent (and Cursor) also gets that heal; a true alt-buffer agent is still skipped.

The static `CodingAgent.usesAlternateScreen` capability is demoted to the **pre-window prior** (keep it matching the *common* build so the brief pre-window window is right); the runtime read is the source of truth once a window exists.

**Consequence — a startup transient + a bounded client re-poll.** An alt-buffer build (`2.1.233`) reports `uses_alternate_screen=false` between its window's creation and its first `alternate_on=1` — often several seconds, because a managed agent launches only at `.shellReady` and enters the alt screen later still. `list-terminals` is **not** polled (`onServerChanged`/`refreshLive` don't re-read it), so the client cannot passively wait for the flip: it would leave xterm at `UNIFIED_SCROLLBACK` and the alt-buffer agent's live frames would fossilize in the local viewport — a #822 regression. The client therefore re-reads `list-terminals` on a short bounded schedule (`maybePollAltScreenLatch`, ~1s × 15) **while the attached surface is an agent that hasn't latched**, stopping the moment it latches (`applySurfaceScrollback` caps to 0 and xterm discards the frames that fossilized meanwhile) or when the budget is spent — at which point it is a genuinely inline build that correctly keeps the 50k. The visible effect is a 14px gutter for the first second or two of a starting alt-buffer tab. The alternative (prior = capped) risks leaving a genuinely inline build capped-0 forever behind an unreliable "is it inline yet?" timeout, so the inline-until-proven-alt default + bounded re-poll is deliberate.

**Residual risk — the inline Claude transcript's cleanliness is inferred, not measured on that build.** The clean-transcript evidence is Cursor (and the mechanism — an app that never enters alt and never mouse-tracks is doing inline in-place repaint, the Cursor/Ink shape). If the inline Claude build full-frame-repaints into the main buffer instead, 50k could show some #1008-style duplication. Bounded: even then a working-but-slightly-duplicated scrollback with a grabbable bar strictly beats a dead wheel and no bar, and it is no worse than what Cursor users accept. Verify on the inline-build machine (`capture-pane -pe -S -2000`, eyeball for stacked frames) before merge; if it sediments, the detection still routes correctly and a bounded-dedup follow-up is the remedy — the fix is not lost.

The surface-class table is unchanged in shape, but the `usesAlternateScreen` column is now a **detected per-window** value; Claude Code appears in *either* the alt-buffer row (a build that enters alt) or the inline row (a build that doesn't), per its runtime `alternate_on`.

### Amendment — #1035 (reopened): in-place agent switch must not `term.reset()` or replay scrollback

#1036 made agent tab/session switches in-place instead of the #673 full reload, which was the right attach path — but it still called `term.reset()` before `select-window`. That nukes parser state (including `mouseTrackingMode`, CROW-1043) that tmux re-sends only as **deltas**, so an alt-buffer Claude's live redraw after reset parks the caret below the TUI input box even though the daemon already skipped the CROW-606 replay for `alternate_on=1`. Inline agents (Cursor) still took the replay on every in-place switch; #1048 stopped mid-session hydrate from doing the same thing, but connect/switch replay remained — a `capture-pane` dump of the idle chrome on top of the live attach is the one-line stack and viewport shift.

**Fix:**

1. **`switchAgentWindow` clears with `ESC[H ESC[2J ESC[3J` instead of `term.reset()`.** Same leading sequence as `replayFrame`, so old window cells/scrollback are dropped without clearing DECSET modes tmux won't re-emit. Shell switches still use `reloadTerminal()` → full reset.
2. **In-place agent switches send `select-window` with `replay: false`.** Connect, reload, CROW-934 hydrate, and CROW-1027 heal keep the default (replay when `alternate_on=0`). The daemon's existing alt-buffer skip remains as a backstop.

Mouse re-arm (CROW-1043) stays on every `select-window`, including `replay: false`.

### Amendment — #1043: `select-window` must re-arm the pane's mouse mode after the in-place switch's reset

#1035 made an agent tab/session switch happen **in place** (`clearTermBuffer()` + `select-window` with `replay: false` on the live socket) instead of the #673 full reload. An earlier pass used `term.reset()`, which also cleared xterm's `mouseTrackingMode` — and for an **alt-buffer** agent that is the surface's *only* scroll path. An alt-buffer Claude has `scrollback` capped to 0 (no local buffer, no bar); its wheel works solely because `appOwnsScroll()` is `agent_surface && mouseTracking` and the tick is forwarded to Claude as an SGR wheel button (#850). Clear `mouseTrackingMode` and `appOwnsScroll()` returns `false`, the wheel falls to a zero-length local viewport, and the surface is **dead to the wheel**.

The redraw that follows `select-window` does **not** reliably put the mode back. tmux emits mouse-mode changes to a client as **deltas**: switching between two agent windows that share the same mouse state (Claude → Claude, or the Manager, both `mouse_any=1 mouse_sgr=1`) repaints the frame but no mouse DECSET, because from tmux's view the client already has that mode — while the client just cleared it. An explicit **Reload** recovers because it is a fresh grouped attach, where tmux emits the full initial state (including `?1000h`/`?1006h`); the next in-place switch clears it again. This was the CROW-1043 "unscrollable after switching, Reload fixes it, switch away and back and it's dead again" report, reproduced live: `mouseTrackingMode` `any → none` and `appOwnsScroll()` `true → false` across one round-trip switch between two Claude sessions.

**Fix: the daemon re-arms the pane's actual mouse mode on every `select-window`.** `TerminalWebSocket` reads `#{mouse_standard_flag}#{mouse_button_flag}#{mouse_any_flag}#{mouse_utf8_flag}#{mouse_sgr_flag}` for the pane and yields the matching DECSET enables (`TerminalCockpit.mouseModeReArmSequence` → e.g. `?1003h?1006h` for a Claude pane) into the same stream as the replay, so the client's mode matches the pane deterministically, independent of tmux's per-client delta. It is:

- **inert where it isn't needed** — a plain shell (or an agent idling without tracking) reports no mouse flag, so nothing is emitted; and on a non-agent surface `swallowMouseMode` drops DECSET 1000–1016 anyway, so a shell running a mouse app is unaffected;
- **idempotent** — re-emitted on the connect select and on the CROW-934/1027 hydrate/heal re-selects with no effect beyond re-asserting the same mode;
- **visually inert** — it sets an input mode only and paints nothing, so unlike a scrollback replay it cannot race the live frame or blank the pane. This is deliberately **orthogonal** to the CROW-606 replay: the replay stays skipped for an alt-buffer pane (`shouldReplayScrollback` unchanged — an alt-buffer Claude has `history_size=0`, so there is no unified scrollback to restore), and the mouse re-arm is what actually rescues that surface's wheel.

Inline/agent surfaces that keep the unified scrollback are unaffected in the case that matters to them: they are `alternate_on=0`, so the replay already runs, and their wheel scrolls the local viewport regardless of mouse mode. The re-arm simply keeps `mouseTrackingMode` truthful for any agent that *is* tracking.

### Amendment — #1048: mid-session hydrate is a shell feature, not an inline-agent one

#1010/#1014 restored the unified 50k on inline agents so the wheel works. #1023 then left Cursor (and an inline Claude) on the same CROW-934/CROW-1026 hydrate axis as a shell: "they CAN thin, so they stay eligible." That premise is the #1014 sediment.

Cursor never issues `smcup`. Its live bytes **are** the transcript — a few lines of chrome after each tool call, not `seq 1 20000`. After that output goes quiet, `hydrateWhenIdle` (400ms) fires `select-window` → `capture-pane` replay onto a TUI that already painted its tip / model line / cwd. The replay's tail is that same chrome; the live attach paints it again. Result: stacked idle chrome in the live view, not only when scrolling history. Arrival-at-top hydrate does the same thing to history. `switchAgentWindow` arming the CROW-1027 heal added a second replay 250ms later on every in-place switch (no PTY resize, so nothing to heal).

**Decision.** Mid-session re-capture is a *shell* feature.

1. **`fireScrollbackCapture` / `maybeHydrateScrollback` skip every `agent_surface`.** Alt-buffer was already out (capture is the live frame). Inline is now out because the replay is harmful, not empty. Connect/reload still restore CROW-606 history; in-place agent switches pass `replay: false` (CROW-1035). xterm stays at `UNIFIED_SCROLLBACK` so the wheel still works. Do **not** re-introduce the #1008 `history-limit 0` / client cap.
2. **`switchAgentWindow` does not arm CROW-1027.** In-place switch has no new PTY and no SIGWINCH. Connect/reload still heal a one-screen attach — that path really does resize first.

Claude's alt-buffer path is unchanged: it already skipped hydrate, still caps xterm to 0, still forwards the wheel while mouse-tracking.

### Amendment — #1047: alt-buffer cap and SGR wheel must not yank mid-scroll

Two paths made wheel-up in Claude Code land on line 1 of the transcript instead of moving a few lines.

1. **Defer the cap-to-0 while mid-history.** CROW-1023's alt latch can flip `uses_alternate_screen` several seconds after launch, while xterm still holds the transitional 50k. Wheel-up through that buffer, then an immediate cap, truncates scrollback and leaves `ydisp` at 0 on the oldest surviving lines — session start. `applySurfaceScrollback` now waits until `viewportY >= baseY` before capping; `maybePollAltScreenLatch` re-calls it on every `refreshTerminals` pass until the cap lands.
2. **One DOM wheel event → one forwarded notch.** Line/page `deltaMode` could emit many notches per event; repeated SGR wheel reports made Claude's mouse-tracking scroll jump to the top. `wheelNotches` magnitude-snaps those modes like pixel mode (CROW-835). `hydrateWhenIdle` also skips every `agent_surface` beside CROW-1048's capture gate.

Inline agents and shells are unchanged except shells inherit the idle-hydrate defense-in-depth. Cursor's local wheel path is untouched.

### Amendment — #1319: launch Codex inline (`--no-alt-screen`), because it won't mouse-scroll its alt screen under `mouse off`

The surface-class table assumes an agent that enters the alt buffer also mouse-tracks, so its wheel can be forwarded as SGR (#850). Codex broke that assumption. Codex 0.157.0 made `tui.fullscreen_transcript` the default: the TUI owns the alternate screen and scrolls its transcript only with mouse-wheel events it captures. But Codex probes `tmux display-message -p '#{mouse}'` and declines mouse capture when the session reports `off`. It falls back to DECSET 1007 alternate scroll, which tmux does not pass to the client. Crow sets `mouse off` deliberately (above), so every Codex window landed in a fourth state:

| Codex 0.160.1 under `crow-tmux.conf` | `alternate_on` | `mouse_any` | Web wheel |
|---|:---:|:---:|---|
| default launch | 1 | 0 | **dead**: the CROW-1023 latch caps xterm to 0, and #850 never forwards a non-tracking wheel |
| `TMUX`/`TMUX_PANE` unset | 1 | 1 | forwarded as SGR (the Claude Code row) |
| `--no-alt-screen` | 0 | 0 | local 50k viewport (the Cursor row) |

That is the #1319 report: a long Codex transcript was unreachable by wheel or trackpad, and Reload re-attached to the same state. Codex 0.141.0 (CROW-1001) rendered inline, so this regression came from the Codex upgrade, not from Crow.

**Decision: every Crow launch of Codex passes `--no-alt-screen`.** That covers `setup.sh`, `autoLaunchCommand` for work, job, and review (first launch and resume), both Manager forms, and the handoff `launchCommand`; the flag lives in `OpenAICodexAgent.inlineRenderingFlag`. Inline, Codex writes each finished history cell into the pane's scrollback. Measured under the bundled config, that scrollback stays clean: one banner, one copy of each cell, one composer, and one footer, including after four window resizes. Codex re-flows its history on resize rather than stacking it. Codex therefore joins the inline-agent row with no client change: unified 50k, CROW-606 replay on connect/reload, local wheel, Shift+PageUp, and native selection. The static `usesAlternateScreen` prior for Codex was already `false`, so the pre-window value now matches the runtime detection. The flag dates back to at least Codex 0.110, below Crow's Codex floor, so it needs no version gate. It also outranks a user's `tui.alternate_screen` setting.

Rejected alternatives:

- **Unset `TMUX` for Codex** so it captures the mouse (the middle row). This keeps Codex's fullscreen transcript, but it hides tmux from Codex's keyboard negotiation (extended keys / modifyOtherKeys are gated on detecting tmux) and from every command Codex spawns. Codex's wheel would also move one row per event, which is slow for reading long recommendations.
- **Forward a non-tracking alt-buffer wheel as keys** (arrows, or PageUp/PageDown) in `terminal.js`. That is the #850 history-navigation bug in another form, and it would make the client guess at one harness's key bindings.
- **`mouse on` in tmux.** Rejected above (#445/#452): tmux takes the wheel into copy-mode for every pane.

Consequences: a Codex window started before this change keeps its alt screen until it relaunches. **Recreate** fixes it: the new window clears the CROW-1023 latch for its index, and the relaunch runs `codex resume … --no-alt-screen`, so the thread survives. Codex sessions in Crow lose Codex's own fullscreen transcript features (in-app search, selection, and jump keys); Crow's ⌘F search over the xterm buffer covers the reading use case. When this amendment landed, an in-place agent switch cleared xterm's buffer and skipped the replay (CROW-1035), so an inline agent, including Cursor, showed only its current screen after a switch until Reload. #1403 closed that gap: the switch replays again.

### Amendment — #1404: classify the row as persisted, not a launch-time copy

The `command != nil` half of the classifier only works if the window is classified from the Manager terminal row that is persisted. A seeded extra Manager broke that. Scratch Explore / ticket Managers (#1240), every workspace-tagged extra Manager (#1385, so every new one since #1388), and extra-Manager handoff all defer their launch to `pendingLaunchCommands` (#408). `createManagerTerminal` cleared `command` on the copy it registered so the bare command wouldn't be pasted, then restored it on the row it persisted. The register-time classification saw `command == nil`, so the window was born without `alternate-screen`. Claude Code painted into the main buffer, `list-terminals` reported `agent_surface: false`, and earlier conversation was unreachable. The adopt path fixed the option after a `crowd` restart, because it reads the persisted row. That is why only Managers created since the last restart showed the bug.

**Decision:** a caller passes `prepareTerminal` the row as it will be persisted. A deferred launch keeps `command` and passes `pasteCommand: false`, which skips only the paste. The classification and the persisted row now come from one value. Tests swap `SessionService.terminalRegistrar` to see what each launch path asked for, and `ManagerTerminalScrollModelTests` pins seeded creation and seeded handoff to `agentSurface: true`.

Consequences: an affected window that is already running keeps the main buffer until its agent relaunches. A `crowd` restart sets the window option on adopt but leaves the running agent where it is. **Recreate** registers a fresh window from the persisted row, which carries `command`, and relaunches the Manager into it, resuming its conversation (CROW-1281).

### Amendment — #1403: the replay frame was one row off, so the fixes built on skipping it go

#1403 reported three symptoms: earlier Claude conversation unreachable even after Reload, Codex scrolling that jumps to the top, and a caret or selection offset after returning to an idle session. Each traced to a measured mechanism, not to the scroll model itself.

1. **The replay frame painted the screen one row low.** `replayFrame` stripped every trailing newline, but `capture-pane` prints every screen row, including the blank rows under the last output. Every live Claude Code pane measured had one (64 rows, last non-blank row 62, cursor at row 55 in the input box). Fed to xterm, the old frame put tmux row 0 on xterm row 1, left the caret at the end of the last row instead of in the input box, and lost a history line. The frame now drops only the final terminator and ends with `ESC[0m`, a CUP to tmux's `#{cursor_x}`/`#{cursor_y}`, and `#{cursor_flag}`. History plus the full screen is `history_size + pane_height` rows, so the replayed screen and the live redraw agree whichever lands last. This one-row offset is the "one-line stack" CROW-1035 and CROW-1048 saw. It is also the caret parked below the input box.
2. **In-place agent switches replay again.** CROW-1035 and CROW-1048 stopped the in-place switch from replaying because of that stack. The cost was the gap the #1319 amendment recorded: after any session or tab switch, an inline agent showed only its current screen until Reload. With the frame fixed, `switchAgentWindow` sends a plain `select-window`. crowd still skips the capture for a pane at `alternate_on=1`. The CROW-1048 skip of *mid-session* hydrate on agent surfaces stays.
3. **`uses_alternate_screen` follows the live state, not a sticky union.** The CROW-1023 latch kept a window forever once any `list-terminals` read saw it at `alternate_on=1`. An inline Claude Code enters the alt buffer for its Ctrl+G prompt editor (measured: `alternate_on` 1 while open, 0 after), and so does any pager. One read during that moment capped the client's xterm to 0 lines for the window's life. Reload could not help: it replayed into a 0-line buffer. `updatedAltBufferLatch` now returns the windows in the alt buffer as of the read. When the cap comes off for the attached window, `refreshTerminals` asks for a replay, because xterm discarded what the cap cut. Reload re-reads `list-terminals` first when the surface is capped. The flip-flop the sticky union guarded against needs a read during an alt-buffer agent's brief drop to the main buffer, and reads only happen on binds, switches and the bounded startup poll.
4. **A view's PTY starts at its window's size.** `openpty` was called with no winsize. The resulting 0×0 PTY reads as 80×24 to tmux, and under `window-size latest` a new client counts as latest the moment it attaches. Measured on an isolated server, an unsized client joining a group shrank a 200×59 window to 80×23. Every reconnect and Reload squeezed the shared agent window to 80 columns on every surface until the browser sent its size. A reconnect while the tab was unfocused never sent one (`applyTermFit` is gated on focus, #667), so the window stayed squeezed until the user came back. The socket now carries `?window=<index>`. crowd selects that window in the view before attaching and starts the PTY at its current size (`PTYProcess.start(initialSize:)`), so attaching resizes nothing.
5. **A replay keeps a scrolled-up reader's place.** Every replay opens with `ESC[3J`. xterm's ED3 sets `ydisp` to 0, and while the user is scrolled up the rebuilt history streams in under a viewport pinned there, so a mid-read reconnect, CROW-1027 heal or CROW-934 hydrate left them on line 1 (headless xterm: a reader at line 437 of 500 landed on line 1). tmux never forwards an app's ED3 to its client. It clears the pane's history instead (measured), so an ED3 on the socket is always a crowd replay or the client's own `clearTermBuffer`. A CSI `J` handler records the reader's distance from the live edge when one is parsed, and the write callback of the message that carried it restores that distance. `clearTermBuffer` and `reloadTerminal` drop the anchor, because both are meant to land at the live edge. A reader on line 1 is not anchored. That is the CROW-934 arrival-at-top hydrate asking for older lines, and the rebuild leaves them on the oldest ones. Anchoring there would keep the height of a thinned local buffer as the distance from the live edge and park them near the bottom of the real history. (Line 1 is anchored too since the 2027-01-01 amendment, by its text.)

Not established: whether the selection offset in #1403 has a cause beyond items 1 and 4. Xterm-native selection maps the pointer against xterm's own buffer, so a row offset between xterm and tmux shows up in selection only when an app does its own selection over mouse tracking. Verify on the reporter's surface.

### Amendment — #1678: an in-place switch to the window the socket is already on must still repaint

The in-place switch relied on tmux's redraw to paint the window it selects, but tmux redraws a client only when its window changes. Measured on an isolated tmux 3.6a server, with an idle alt-buffer pane in a grouped view, a `select-window` of the current window sent 0 bytes. `refresh-client` repainted it, opening with an absolute `ESC[H`. An alt-buffer pane gets no replay either (#1035), so nothing repaints it.

The switch reaches that case whenever the socket is already on the target window. An SDK session has no terminal, so `showNoTerminalPane` clears xterm and detaches without a select, and the socket stays on the window you left. Coming back to it, `attachWindow` sees `attachedWindow` null, `switchAgentWindow` clears xterm and selects the same window, and an idle Claude Code Manager stays blank until Reload.

**Decision:** `switchAgentWindow` sends `select-window` with `repaint: true`, since it has just cleared the buffer. With that flag, crowd reads `#{window_index}` in the same tmux call as the select (`display-message … ; select-window …`). When the view was already on the window, it runs `refresh-client` for the view's client, which is the redraw a window change does. `refresh-client` without flags resizes nothing, so no SIGWINCH (#637). A real switch gets only tmux's own redraw. The connect select, the CROW-1027 heal and the CROW-934 hydrate don't send the flag: the attach or the replay already paints those, and a redraw on top would paint twice. That is also why the server can't decide this alone: the first select after a connect names the window the attach just painted, and it looks the same as a return from an SDK session.

### Amendment — 2027-01-01: a shell's first replay is short, and history is fetched when someone looks at it

Every attach replayed the pane's whole history, up to 50,000 lines (3.4 MB for a plain build log), as one WebSocket message. Typed characters echo on the same socket, so they waited behind it. `/terminal` doesn't compress what it sends (`WebSocketDeflate`). Three things multiplied that on a slow link:

1. The CROW-1026 idle heal had no check that anyone was scrolled up. `onScroll` fires for output too, and tmux's own attach paint scrolls. So a shell asked for the whole history again about half a second after it attached, and after a command whose output scrolled. A short first replay alone would have lasted until the first command.
2. A hydrate flight ended after at most 3 seconds, replay or not. So when the first copy landed on a slow link, the heal asked for a third.
3. The CROW-1027 check ran 250 ms after open and read `baseY === 0` as a one-screen replay, also while the first replay was still on its way. tmux's attach paint usually hides this, because it leaves a few lines of scrollback. Without that paint the check asked again. This is the only one of the three that reaches an inline agent.

**Decision: shells only.**

1. **`select-window` takes `lines`.** A shell's attach asks for the newest 2,000, counted from the reader when they are scrolled up. Without the field crowd replays everything, so an older page keeps today's behavior, and an older crowd ignores it.
2. **The top fetches everything.** When the last replay was cut off, or live output may have lines missing, arriving at the top asks for all of it. For missing lines that happens once per arrival, and it waits out the 5 seconds between heals. xterm can't prepend, so this is the same rebuild as before. "Loading earlier output…" shows while it is on its way.
3. **A heal happens when the reader scrolls up, not at the live edge**, and asks for the newest 2,000 lines, or as far up as the reader is. Rows down to `scrollbackSyncMark` came from a replay and have no holes, so reading them asks for nothing. A heal can drop older lines that were fetched earlier; the top fetches them again.
4. **One replay at a time.** `replayWait` is set until the replay is drawn. It recognizes one by the `ESC[H ESC[2J ESC[3J` it starts with. The CROW-1027 check judges only a replay that has been drawn.
5. **⌘F and Select all fetch the whole history first**, when lines may be missing. (Until the follow-up below, ⌘F fetched only after a miss when just live output was in doubt, and could pass over a match in a hole.)
   Lines may be missing once output has left the cursor's row: a line feed, a scroll, or a redraw of other rows. Typing sends none of those. So the page checks each message against the few sequences that are sure to stay on the row, and anything else counts. A wrong guess costs one fetch too many, never lines missing without a word. Three other signs don't work. The screen can end up the same after thousands of lines (Ctrl-L at a two-line prompt). And tmux repaints instead of scrolling, so a burst of 2,000 lines added 0 to 6 rows to xterm's buffer, and lines went missing in bursts of 606 bytes, which is less than a few typed commands (both measured).
   After the menu's Clear neither fetches anything, until a replay fills the buffer again. The pane still holds what was cleared, and Select all would copy it. The price is that output with holes after a Clear is copied as it is.
6. **Every reader keeps their line, also at the top.** This replaces the line-1 exception in item 5 of the #1403 amendment. That exception existed because distance from the live edge is wrong when live output was thinned. The anchor now also holds the 10 rows at the top of the view and looks for those first. It falls back to the distance when they are gone. A selection moves with its text. The rebuild runs under synchronized output (DEC 2026), so the oldest lines don't flash past.

**Agent surfaces keep the full replay.** They never re-capture mid-session (#1048), so a short first replay would lose the older lines for good. On a slow link they wait as long as before. The one-replay rule only saves them the repeat in 3.

Rejected:

- **Compressing the replay.** It would shrink the wait, not remove it, and `/terminal` stays uncompressed on purpose: terminal output can hold secrets next to text an outsider chose.
- **Fetching the rest in the background after the attach.** It is one message, so typing would freeze a moment later instead.

Consequences: on a slow link the wait for a long history moves to the moment someone goes to its top, searches or selects all, and typing waits behind it then. After a large burst of output, the first look up shows the thinned lines until the heal lands, one round trip later. crowd closes a socket whose ping goes unanswered for 30 seconds, and a ping waits behind a replay too. So a replay that takes over about a minute (a full history at 50 KB/s) ends in a reconnect. Every attach used to ask for one, so such a link looped for as long as the page was open. Now the reconnect asks for a short one, and the loop ends there. The exception is a reader tens of thousands of lines up.

### Amendment — 2027-01-01: Ctrl-C in a shell skips output a slow link hasn't carried

crowd reads the PTY as fast as it can and queues all of it for the browser's socket. On a slow link a flood of output piles up there, and Ctrl-C only shows once everything queued before it has arrived. At 50 KB/s, Ctrl-C after five seconds of a fast build log took 23 seconds to show.

**Decision: on Ctrl-C, crowd drops what it still holds and has tmux draw the screen again. Shells only.**

1. **The page acks output.** After every 4 KB that arrives it sends `{type: "ack", bytes: <total on this socket>}`. It acks on arrival, not once drawn, because a hidden tab draws late. It sends a total of 0 when it connects: a replay is one message, so a flood behind the first one would otherwise go out without a limit for as long as the replay takes.
2. **For a shell, crowd hands over only what the link carries soon**: its measured speed times the round trip plus 0.2 s, and at least 16 KB. The rest waits in `TerminalOutbox`. Every 2 s of a flood it lets a little of what is in flight drain and measures the round trip again, as BBR does. A link that got slower to answer otherwise looks like one with a long queue, and the window shrinks to its minimum for as long as output keeps coming. Without this most of the backlog would sit in the kernel and on the network path, where nothing can take it back. Holding back loses nothing. Reads are often only some 20 bytes, so queued ones are joined into frames of up to 4 KB, for agents too: the bytes are the same. The PTY is still read at full speed, so tmux thins output no more than before.
3. **Ctrl-C alone in a message drops the held output**, if there is more than 16 KB of it. crowd then sends CAN (0x18), which ends a half-sent escape sequence, and signals SIGWINCH to its tmux client (`PTYProcess.redraw`). tmux answers that with what a resize gets: attributes, modes, scroll region and a full repaint (measured). `refresh-client` repaints but doesn't send the modes, so a cursor hidden by a dropped sequence would stay wrong. The program in the pane gets no SIGWINCH (measured). crowd's own frames, a replay above all, are never dropped.
4. **The skipped lines come back the way thinned ones do.** tmux has them. CAN is no sequence that stays on the cursor's row, so the page marks the buffer `scrollbackDirty`. Scrolling up, the top, ⌘F and Select all then fetch again. CAN follows any replay that was queued, so a skip during a fetch counts as well. One case had no trigger at all, also before this. tmux scrolls several lines with one `CSI n S`, and xterm.js doesn't save those to its scrollback. So after a fast command xterm can have nothing to scroll, and no scroll is ever reported. Wheel, touch and Shift+PageUp now fetch then as well.

**A terminal's child now starts with no signal blocked.** SIGWINCH didn't reach tmux's client at first. `posix_spawn` passes on the calling thread's signal mask, and the threads Swift tasks run on block most signals. So a real resize that came after the attach was ignored too, until the next reconnect (measured over `/terminal`: 80×24 stayed 80×24). `PTYProcess` now starts its child with an empty mask, as `AgentRunnerHost` does.

**Agent surfaces are left as they were**: no limit and no skip. They never fetch again mid-session (#1048), so a skipped line would be gone for good. crowd reads the window's `alternate-screen` option on every `select-window`, in the call that already reads the mouse modes. That is the option `agent_surface` comes from, and one socket shows many windows. A failed read counts as an agent. A recorded view (CROW-1255) has no limit and no joined frames, so the recorder's tee gets what it always got.

If acks stop coming, the limit lifts after 10 seconds, until the next one. While a replay is in flight it waits longer, by the replay's length at 25 KB/s. An older page never acks, and an older crowd ignores the message. Both pairs behave as before.

Rejected:

- **Pausing the PTY when too much is queued.** It bounds memory as well, and Ctrl-C is as quick. But tmux then drops output for the whole flood, whether or not anyone presses Ctrl-C: of a steady build log on a 50 KB/s link, about three quarters of the lines never reached the browser (measured with a prototype).
- **A fixed limit on what is in flight.** Small enough for a slow link, it would cap a fast link with a long round trip.

Consequences: after Ctrl-C the browser is missing the skipped lines until someone looks for them. The look up fetches the newest 2,000, and the top fetches everything. While part of the live screen is in view, the fetch keeps that part in place (`liveRows`): the rows above it may be from before the gap. A Ctrl-C while a replay is in flight still waits for that replay. Only Ctrl-C skips (since the follow-up below, also a backlog of 8 MB): output that ends by itself still arrives in full before the prompt does. A program that keeps printing after Ctrl-C builds a new backlog, and a second Ctrl-C skips that one. crowd's memory grew with the backlog until the output was skipped or the socket closed; the follow-up below ends that.

### Amendment — 2027-01-02: every queue has an end, and missing lines are never passed over silently

A review of the two changes above for what could still go wrong.

1. **The backlog has a limit.** Holding output back had a side effect: little is in flight, so crowd's pings now get through a slow link, and the ping timeout no longer ends a queue that only grows. A shell that prints faster than the link carries grew crowd's memory for as long as it ran, and the page fell further behind. A shell more than 8 MB behind (`maxBacklog`, about 100,000 log lines, twice what tmux keeps) is now skipped forward like a Ctrl-C does it. Checked on each ack, so it runs in order with `select-window`. A queue that can't be skipped (an agent, a page that doesn't ack, a silent link) is given up at 64 MB (`hardLimit`): crowd drops it, stops that view's tmux client and closes the socket, and the page connects again and gets what tmux has. On a link that went silent the close can't arrive, so there the socket lasts until the network gives up, as before, but holds no output. An agent's page asks for its whole history when it connects, and a ping timeout already ended such connections the same way.
2. **crowd asks tmux what is on screen at the moment it drops output**, not only at the last `select-window`. The window can have become an agent's since, or tmux can have moved the view.
3. **⌘F fetches first whenever lines may be missing**, as Select all does. It costs a fetch per search after new output. That is a fraction of a second on a fast link, and on a slow one it is the wait Select all has.
4. **The page says so when it can't get the lines**: when no replay comes, when the connection drops while a search or Select all waits, and when lines printed after the menu's Clear may be missing. A fetch that fails no longer counts as done.

Considered and left as it is: **how the in-flight limit is measured.** A fixed half second of output plus a round trip read only at the smallest window needs fewer states. In a simulation of 18 links it made Ctrl-C 0.1 to 0.6 s slower on links of 20 to 200 KB/s, and a link whose delay went from 20 to 800 ms kept 39% of its speed, against 71% now. Without any round trip, a link with 600 ms of delay kept 16%.

Tried and dropped: **sending a replay in 64 KB WebSocket frames**, so a ping fits between them. At 50 KB/s the full history still ended in a ping timeout, and earlier than before: as one frame it arrives in 74 seconds and the socket closes right after, in frames the socket closed first. The ping waits behind what the kernel already holds, and its 30 seconds start sooner.

## Consequences

**Easier / better**
- Agent TUIs behave like a naked terminal: the input box stays pinned, the wheel scrolls the agent's own transcript, and the duplicate-frame sediment is gone.
- Shells, review diffs, and build logs keep the unified 50k scrollback and CROW-606 replay unchanged.
- The scroll model now has a single documented home (this ADR + a scroll-model comment block), instead of being reverse-engineered from three interacting settings.

**Harder / to live with**
- **Two code paths.** The wheel/mouse handling is now conditional; both branches must be kept correct and tested. The `swallowMouseMode` and `enableWheelScroll` conditionals are the crux.
- **Agent-window classification.** The daemon must know which windows are agent TUIs to set `alternate-screen on` at creation (it already names them, e.g. "Claude Code", and launches a known command — a reliable signal).
- **The client cannot detect the alt buffer itself** — resolved above by signalling `agent_surface` out of band. The cost is that the two layers must stay in sync: if the daemon ever stops setting the window option, the client silently falls back to the shell path.
- **Agent-window scrollback boundary.** Inside an agent window, "scroll behind the app" into pre-launch shell history is no longer available (the alt buffer has no scrollback) — same trade a naked terminal makes. Settled during #824:
  - **CROW-606 replay is skipped for alt-buffer panes (CROW-1035).** `capture-pane -pe -S -50000` on an alt-buffer pane returns just the current frame, and injecting that line-oriented dump after `select-window` races the live attach redraw: the caret lands below the TUI input box (Claude) and footer chrome stacks (Cursor, from the reload's 24×80→real-size SIGWINCH). `replayData` now returns `nil` when `#{alternate_on}=1`; the live attach already has the frame. Shells, inline agents, connect/reload and in-place agent switches get the capture + `ESC[H ESC[2J ESC[3J]` rebuild (in-place switches skipped it from CROW-1035 until #1403 fixed the frame's one-row offset). Tab/session switch to an agent surface is in-place (`clearTermBuffer` + `select-window` on the live socket) rather than the #673 full reload — that reload is what introduced the 24×80 SIGWINCH. Explicit Reload and plain-shell tab switches keep the reload.
  - **Jump-to-bottom pill** keys off `viewportY >= baseY`. On an agent surface tmux repaints in place, the client's scrollback never grows, both stay 0, and the pill correctly stays hidden — there is nothing to jump back to. No change needed.
  - **Copy/paste** is the one real regression: native drag-select and the right-click menu are eaten inside agent windows, because they worked *because* of the mouse-mode swallow. Mitigated by enabling `macOptionClickForcesSelection` so ⌥-drag forces selection (xterm.js defaults that option to `false`, so it must be set explicitly), surfaced as a hint in the terminal context menu. Plain shells are unaffected.
- **A degraded-window blind spot.** `isScrollbackDegraded` now takes `alternateScreenEnabled`, so an agent surface in the alt buffer is healthy rather than badged ⚠ Recreate. The consequence is that an agent window *genuinely* wedged in the alt buffer at the full 50000 limit is no longer distinguishable from the normal state. The `history_limit` floor still catches the real #804/#821 casualties, which measured `history_limit=5000`.
- **The window option is frozen at creation.** tmux applies `alternate-screen` per window, and a `source-file` reload does not retrofit it. Windows adopted from a previous crowd are re-applied on adopt, but a *live* agent keeps its current buffer until it restarts; the ⚠ Recreate affordance remains the immediate manual path. The same freeze applies to `history-limit`: an inline agent window born under the retracted CROW-1008 clamp (`history-limit 0`) stays at 0 until Recreate, and is now badged degraded so that heal is visible (CROW-1010).
- **Three surface classes, but Claude Code is no longer pinned to one.** A Claude Code *build that enters the alt buffer* owns a scrollback-less alt buffer (client xterm cap 0); an *inline-rendering* Claude build, Cursor, and any harness that never reaches `alternate_on=1` keep the unified 50k + CROW-606 replay and scroll like a shell via the local viewport. Which class a Claude tab lands in is now decided per-window from the runtime `alternate_on` (CROW-1023), not the per-kind capability. The CROW-1008 `history-limit 0` clamp + blanket client cap remain retracted. Leftover 0-limit windows Recreate.
- **Runtime detection re-reads without a restart — unlike the frozen window option.** The `agent_surface` option is frozen at window birth (above), but `uses_alternate_screen` is re-derived from `alternate_on` on each `list-terminals` read (CROW-1023; the sticky latch was dropped in #1403), so a build that enters or never enters the alt buffer is classified correctly without a Recreate. Because `list-terminals` is not otherwise polled, the client drives a bounded re-read (`maybePollAltScreenLatch`) while an attached agent surface is still unlatched, so the alt-buffer cap isn't stranded behind the first snapshot. The one transient: an alt-buffer build shows a scrollbar gutter for the first second or two before it latches (history is empty then, so cosmetic only).

## Alternatives considered

- **Option A — honor the alt screen everywhere** (`alternate-screen on` globally, drop the smcup strip, stop swallowing mouse modes, forward the wheel to the app). Simplest and fully fixes the sediment (spike-proven: `history_size` 1641→0, 42 copies→1). Rejected because it deletes the unified scrollback for *all* surfaces — plain shells lose native wheel scrollback and CROW-606 replay has nothing to restore (`history_size=0`) — regressing CROW-606/#776/#777 to fix a problem only agent TUIs have. Kept on throwaway branch `spike/822-option-a`.
- **Option C — dedupe repaints in the unified buffer.** Rejected up front: there is no reliable way to recognize and collapse full-frame TUI repaints in a linear text buffer.

## References

- Spike: [#822](https://github.com/corveil/crow/issues/822); findings + prototype details in [`docs/spikes/822-terminal-scroll.md`](../spikes/822-terminal-scroll.md).
- Prototype branches (not merged): `spike/822-option-a`, `spike/822-option-b`.
- Related ADRs: [0001 — tmux as the sole terminal backend](./0001-tmux-only-terminal-backend.md) (this ADR carves the scroll model out of ADR-0001's terminal-backend scope; ADR-0001 is otherwise unchanged).
- Prior art: CROW-606 (replay, #609/#612), #776/#789 (mouse-mode swallow), #777/#786 (iOS touch-scroll ownership), #804/#821 (scrollback heal), epic #783 (replay reflow fidelity).
- Implementation: [#824](https://github.com/corveil/crow/issues/824); wheel/touch routing [#850](https://github.com/corveil/crow/issues/850); inline-agent sediment [#1008](https://github.com/corveil/crow/issues/1008); Cursor wheel regression [#1010](https://github.com/corveil/crow/issues/1010); per-window alt-buffer detection [#1023](https://github.com/corveil/crow/issues/1023); session-switch cursor jump [#1035](https://github.com/corveil/crow/issues/1035); session-switch dead wheel [#1043](https://github.com/corveil/crow/issues/1043); inline-agent hydrate sediment [#1048](https://github.com/corveil/crow/issues/1048); Codex launched inline [#1319](https://github.com/corveil/crow/issues/1319); seeded extra-Manager windows [#1404](https://github.com/corveil/crow/issues/1404); replay frame offset, sticky latch, unsized reconnect, replay scroll anchor [#1403](https://github.com/corveil/crow/issues/1403).
- Code: `crow-tmux.conf` (alt-screen default, smcup/rmcup, mouse, history-limit); `TmuxController.setWindowOption` / `setSessionOption` / `listWindowScrollback` (per-window option + the `#{alternate-screen}` and `#{alternate_on}` read-back); `TmuxBackend.registerTerminal(agentSurface:usesAlternateScreen:)`, `enableAlternateScreen`, `isScrollbackDegraded(alternateScreenEnabled:)`, `agentSurfaceWindowIndices`, `updatedAltBufferLatch` / `altBufferWindowIndices` / `observedAltBufferWindows` (CROW-1023 sticky detection); `CodingAgent.usesAlternateScreen` (now the pre-window prior); `EngineRouter` `list-terminals` (`agent_surface`, `uses_alternate_screen` from the detected `altBuffer` set); `web/terminal.js` (`activeSurfaceIsAgent`, `activeSurfaceUsesAltScreen`, `applySurfaceScrollback`, `maybePollAltScreenLatch`, `appOwnsScroll`, `swallowMouseMode`, `enableWheelScroll`, `enableTouchScroll`, `sendScrollToPTY`, `verifyScrollbackAfterAttach`); `TerminalCockpit.swift` (CROW-606 replay + `mouseModeReArmSequence` / `selectedPane` CROW-1043) / `TerminalOutbox.swift` (what a slow link is still owed) / `TerminalWebSocket.swift` (select-window emits the mouse re-arm then the replay).
- Tests: `ScrollbackHealthTests` (kind-aware policy truth table; leftover inline `history-limit 0` is degraded; CROW-1023 `updatedAltBufferLatch` sticky/prune/inline-never-latches truth table); `TmuxControllerTests.agentWindowOptsIntoAlternateScreenWithoutAffectingSiblings` / `sessionHistoryLimitSandwichClampsOnlyTheNewWindow` (real-tmux freeze); `TmuxBackendTests.inlineAgentSurfaceKeepsUnifiedHistoryWithoutAffectingSiblings`; `WebTerminalAssetTests` (client routing shape + alt-buffer-only scrollback cap + CROW-1035 in-place agent switch + CROW-1048 mid-session hydrate skip); `TerminalReplayTests.altBufferPaneSkipsScrollbackReplay` + `.mouseModeReArm*` (CROW-1043 DECSET builder truth table); `web-tests/wheel-scroll.test.js` (jsdom wheel + inline agent keeps `UNIFIED_SCROLLBACK`); `web-tests/terminal-reload.test.js` (CROW-1027/1023 post-attach heal: alt-buffer skips, inline heals on connect/reload); `web-tests/alt-latch-poll.test.js` (CROW-1023 bounded re-read: arms only for an unlatched agent surface, latches then stops, bounded budget for inline builds); `web-tests/session-switch-attach.test.js` (CROW-1035: agent switch is in-place, no CROW-1027 recapture); `web-tests/scrollback-hydrate.test.js` (CROW-1048: inline agent never mid-session re-syncs).
