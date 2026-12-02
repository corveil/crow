# 0034 — Terminals are bound to a tagged tmux window, not a window index

- **Status:** Accepted
- **Date:** 2026-12-01
- **Deciders:** @dgershman

## Context

Each tmux-backed `SessionTerminal` stored only `tmuxBinding.windowIndex`, and every send, select and kill addressed `crow-cockpit:<index>`. tmux reuses a freed index for the next new window, so a binding could end up naming another session's live window, and Crow had no way to notice. It happened twice in production (#1539):

1. A terminal's window died and tmux gave the index to a new window (#1337). Seven terminals were bound to other sessions' windows. A misrouted auto-respond prompt led another session's agent to push to, and merge, the wrong PR.
2. A cold start after a reboot took the adopt path because the tmux server was already up. Newly registered windows took indices 1–9, three saved bindings matched them, and those sessions' agents never launched while a CI-failure prompt went to a different Manager.

`adoptTerminal` only checked that *some* window existed at the saved index.

## Decision

Crow identifies a terminal's window by two facts, checked together on adopt and on every resolve:

- **`#{window_id}` (`@N`)**, persisted as `TmuxBinding.windowID`. tmux never reissues one while the server lives, so a command aimed at `crow-cockpit:@N` reaches that window or fails. Ids restart at `@0` with a new server, so this alone is not enough.
- **The `@crow_terminal_id` window option**, set to the terminal's UUID right after `new-window`. If tagging fails, the window is killed and the register fails.

All per-terminal tmux operations go through one resolver (`TmuxBackend.resolveBoundWindow`). It lists the cockpit windows and returns a `crow-cockpit:@N` target only when that window is alive and tagged for the terminal. Otherwise it drops the in-memory binding, logs `tmux:binding_stale`, and throws `TmuxBackendError.staleBinding`, having sent nothing.

- **Adopt** takes only a window tagged with the terminal's UUID, wherever it sits. A saved index holding another terminal's window, or an untagged one, throws `windowMismatch`, and takeover registers a fresh window.
- **Close and recreate** kill only a window the resolver verifies. On a stale binding they drop or replace the record and kill nothing.
- **`crow send`** returns an error on a stale binding. **Auto-respond and quick actions** log the refusal and skip. With the binding dropped, a cooldown re-fire stops at the `canSend` gate.
- **`list-terminals`** reports as `window` the index of the window tagged for the terminal, so the browser never selects (and a human never types into) a window that merely sits at a saved index.
- **Reconcile** prunes a record when no live window carries its tag.

**Untagged windows are never adopted**, including a pre-tagging (`windowID == nil`) binding whose index holds an untagged window. That is exactly what both failure modes above look like, and without the tag nothing distinguishes "my old window" from "someone else's window at my old index".

## Consequences

- A stale binding can no longer deliver input to, select, or kill another session's window. The worst case is now a refused send and a recreated terminal.
- **First restart after upgrading:** every existing window is untagged, so takeover recreates every terminal (a fresh window, with the agent relaunched via its resume path) instead of adopting it. The old windows are left running untouched. The orphan reaper collects bare shells, and agent-named windows after its one-pass grace. Manager windows are never reaped, so an old Manager window stays in the tmux server until it is closed by hand. This is a one-time cost.
- Each per-terminal operation now runs one extra `list-windows` (a few ms). Bulk reads (`paneCurrentCommands`, the `list-terminals` classification) read the tag in their existing single call.
- Read-only index users that never deliver input still read the persisted index: the session-switcher preview, the session-grid snapshot and TUI recording. Between a window dying and the next reconcile pass, they can show another session's pane. They cannot send to it.

## Alternatives considered

- **`#{window_id}` alone.** Ids are reissued after a server restart (the reboot case), so the persisted id would match a new window.
- **Tag alone, still addressing by index.** Leaves a race between the check and the command. Targeting `@N` makes that race fail closed.
- **Adopt legacy untagged windows once, then tag them.** Nothing proves an untagged window is ours. That proof is exactly what both incidents lacked. (Reading the pane process's environment for `CROW_SENTINEL` could prove ownership, and is a possible follow-up if the one-time recreate proves too costly.)

## References

- Issue: #1539 (supersedes #1337)
- Code: `Packages/CrowTerminal/Sources/CrowTerminal/TmuxWindowIdentity.swift`, `TmuxWindowLifecycle.swift`, `TmuxInput.swift`; `Packages/CrowEngine/Sources/CrowEngine/SessionSurfaceController.swift`
- Related ADRs: [0001](./0001-tmux-only-terminal-backend.md), [0013](./0013-terminal-scroll-model.md)
