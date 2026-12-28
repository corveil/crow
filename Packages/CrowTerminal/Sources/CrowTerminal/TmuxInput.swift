import CrowCore
import Foundation

/// Paste / search / prompt-nav / select-all / clear-history / cwd.
///
/// Extracted from `TmuxBackend` (CROW-1222). Paste-Enter settle delay and
/// copy-mode cancel stay exactly as they were — this is a structural split,
/// not a timing or tmux-option change.

extension TmuxBackend {
    /// Settle time between `paste-buffer` and the submitting `Enter`.
    ///
    /// Bracketed-paste TUIs (Claude Code, Cursor's `agent`) need the
    /// `\e[201~` bracket-end to finish before Enter arrives. 50ms was enough
    /// for short Claude auto-respond lines (#272) but large Cursor pastes
    /// (multi-KB Manager / job prompts) still race: the agent starts working
    /// while sticky text remains in the composer, looking like a double paste
    /// (#631). 200ms clears the composer for those payloads without a second
    /// Enter (which would re-submit leftover text).
    public static let pasteEnterSettleDelay: TimeInterval = 0.2

    /// Send text to `id`'s window via the buffer-paste path. Works for
    /// arbitrary-size payloads (Phase 3 §3 finding: send-keys -l fails
    /// on >10KB; load-buffer + paste-buffer scales to 50KB+ in 133ms).
    ///
    /// Bracketed paste: `TmuxController.pasteBuffer` runs `paste-buffer -p`,
    /// so tmux wraps the payload in `\e[200~…\e[201~` — but only when the
    /// pane's application has enabled bracketed-paste mode (agent TUIs do;
    /// a shell without it gets the bare text). The markers come from `-p`,
    /// not from tmux by default: without it, a multi-line payload reached
    /// Claude Code as typing with Enter keystrokes in it, and a large Chat
    /// view message was submitted as only its last few lines (#1437).
    ///
    /// A trailing `\n` inside the bracket is treated as literal text, not as
    /// Enter — so prompts that rely on `\n` to submit (quick actions,
    /// auto-respond) would be pasted but never submitted (#264). Strip the
    /// trailing newline before pasting and deliver a separate `Enter` via
    /// `send-keys` afterwards, outside the bracket.
    ///
    /// `pasteEnterSettleDelay` between the paste and the Enter keystroke
    /// gives the TUI time to process the bracket-end sequence (`\e[201~`).
    /// Without this, Enter can arrive early: Claude may drop it entirely
    /// (#272); Cursor may submit but leave the prompt sitting in the input
    /// box (#631).
    ///
    /// We also pre-cancel copy-mode on the pane before any delivery (#486).
    /// The bundled `crow-tmux.conf` keeps `mouse on` so wheel scrollback
    /// works (#452), but the default `WheelUpPane` puts the pane into
    /// copy-mode, where both `paste-buffer` and `send-keys Enter` are
    /// silently consumed by copy-mode key bindings instead of reaching the
    /// underlying shell. Without the cancel, every programmatic send into
    /// a pane the user has scrolled (Manager paste, auto-respond, quick
    /// actions, bare-Enter submits) is dropped.
    public func sendText(id: UUID, text: String) throws {
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "sendText")
        do {
            let endsWithNewline = text.hasSuffix("\n")
            let payload = endsWithNewline ? String(text.dropLast()) : text

            // Cancel copy-mode if the user scrolled the pane into it before
            // we deliver anything. Covers both the paste-buffer path (which
            // is a no-op in copy-mode) and the bare-Enter path (where
            // `send-keys Enter` would otherwise hit the copy-mode key table
            // — default emacs `copy-selection-and-cancel`, vi `cancel` —
            // exiting copy-mode without delivering a CR to the shell (#486).
            try ctrl.cancelCopyModeIfActive(target: target)

            var didPaste = false
            if !payload.isEmpty {
                let bufferName = "crow-\(id.uuidString)"
                try ctrl.loadBufferFromStdin(name: bufferName, data: Data(payload.utf8))
                defer { ctrl.deleteBuffer(name: bufferName) }
                try ctrl.pasteBuffer(name: bufferName, target: target)
                didPaste = true
            }
            if endsWithNewline {
                // Give the TUI time to process the paste bracket-end before
                // the Enter key arrives. Only needed when we actually pasted
                // content — a bare "\n" (Enter-only) needs no delay.
                if didPaste {
                    Thread.sleep(forTimeInterval: Self.pasteEnterSettleDelay)
                }
                try ctrl.sendKeys(target: target, keys: ["Enter"])
            }
        } catch {
            reportIfTimeout(error)
            throw error
        }
    }

    /// Drop the scrollback buffer for terminal `id` via `tmux clear-history`.
    /// On-screen rows survive — only the off-screen history is wiped — matching
    /// what macOS Terminal "Clear" and iTerm2 "Clear Buffer" do. Surfaced from
    /// the terminal context menu.
    public func clearHistory(id: UUID) throws {
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "clearHistory")
        do {
            _ = try ctrl.run(["clear-history", "-t", target])
        } catch {
            reportIfTimeout(error)
            throw error
        }
    }

    /// Enter tmux copy-mode and select the entire scrollback for terminal
    /// `id` — the "Select All" equivalent for a terminal pane. Surfaced from
    /// the terminal context menu. After this, Copy
    /// (or Cmd+C) writes the captured text to the macOS pasteboard via the
    /// existing `copy-pipe-no-clear` binding.
    public func selectAll(id: UUID) throws {
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "selectAll")
        do {
            // -H makes copy-mode enter without scrolling the screen first.
            _ = try ctrl.run(["copy-mode", "-H", "-t", target])
            try ctrl.sendKeys(target: target, keys: ["-X", "history-top"])
            try ctrl.sendKeys(target: target, keys: ["-X", "begin-selection"])
            try ctrl.sendKeys(target: target, keys: ["-X", "history-bottom"])
        } catch {
            reportIfTimeout(error)
            throw error
        }
    }

    /// Read the live working directory of terminal `id`'s pane via
    /// `tmux display-message -p -F '#{pane_current_path}'`. Used by
    /// smart-detect `path:line` resolution (#471 gap 5) to honour the
    /// pane's *current* cwd rather than the cockpit surface's static
    /// `workingDirectory` (which is fixed to `$HOME` at create time and
    /// never tracks the shell's `cd`s). Returns nil on any error so the
    /// caller can fall back without crashing.
    public func activePaneCwd(id: UUID) -> String? {
        guard let resolved = resolvedTargetIfLive(id: id, operation: "activePaneCwd") else { return nil }
        let (ctrl, target) = resolved
        do {
            let raw = try ctrl.displayMessage(target: target, format: "#{pane_current_path}")
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            reportIfTimeout(error)
            return nil
        }
    }

    /// Live `#{pane_current_command}` for terminal `id`'s pane. Used by
    /// Explore/Talk so a paste waits until the agent TUI owns stdin, not
    /// the wrapper/shell the window is born as (CROW-1237). Nil on any
    /// error so the caller can fall through to SessionStart.
    public func paneCurrentCommand(id: UUID) -> String? {
        guard let resolved = resolvedTargetIfLive(id: id, operation: "paneCurrentCommand") else { return nil }
        let (ctrl, target) = resolved
        do {
            let raw = try ctrl.displayMessage(target: target, format: "#{pane_current_command}")
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            reportIfTimeout(error)
            return nil
        }
    }

    /// `#{pane_pid}` of the terminal's pane: the shell tmux started in it, whose
    /// descendants are the agent and its tools. Nil when the window is not
    /// bound or tmux failed. A runtime switch (crow#1624) reads it before it
    /// closes the window, so it can wait for the agent to exit.
    public func panePID(id: UUID) -> Int32? {
        guard let resolved = resolvedTargetIfLive(id: id, operation: "panePID") else { return nil }
        let (ctrl, target) = resolved
        do {
            let raw = try ctrl.displayMessage(target: target, format: "#{pane_pid}")
            return Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            reportIfTimeout(error)
            return nil
        }
    }

    /// Live `#{pane_current_command}` for every bound terminal, from one
    /// `list-windows` call (CROW-1475: `agent_state` on `list-sessions` reads
    /// every session per poll). Nil when tmux isn't running or the read
    /// failed. Never starts a tmux server just to answer.
    ///
    /// With no terminal bound the answer is empty whatever tmux would say, so
    /// tmux isn't asked: the read blocks the main actor, and an install whose
    /// sessions all run on the SDK runtime asks about twice a second.
    public func paneCurrentCommands() -> [UUID: String]? {
        guard let ctrl = controller else { return nil }
        guard !bindings.isEmpty else { return [:] }
        do {
            // CROW-1539: match by window id AND owner tag, not index, so a
            // terminal whose window died never reports the command running in
            // whatever window took its index. A binding that no longer
            // resolves is dropped here, like on any other resolve.
            let windows = try ctrl.listWindowIdentities()
            var out: [UUID: String] = [:]
            for (id, ref) in bindings {
                switch Self.resolve(terminalID: id, windowID: ref.windowID, in: windows) {
                case let .live(fresh):
                    bindings[id] = fresh
                    if let command = windows.first(where: { $0.windowID == fresh.windowID })?.command,
                       !command.isEmpty {
                        out[id] = command
                    }
                case let resolution:
                    markBindingStale(id: id, ref: ref, resolution: resolution, operation: "paneCurrentCommands")
                }
            }
            return out
        } catch {
            reportIfTimeout(error)
            return nil
        }
    }

    /// Last `linesBack` lines of terminal `id`'s pane, without SGR escapes
    /// (`capture-pane -p`, no `-e`). Nil when the window is not bound, tmux
    /// fails, or the pane is blank. Extra-Manager handoff reads this before
    /// destroying the old agent pane (CROW-1314).
    public func captureScrollback(id: UUID, linesBack: Int = 200) -> String? {
        guard let resolved = resolvedTargetIfLive(id: id, operation: "captureScrollback") else { return nil }
        let (ctrl, target) = resolved
        let lines = max(1, linesBack)
        do {
            let raw = try ctrl.capturePane(target: target, linesBack: lines, escapes: false)
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            reportIfTimeout(error)
            return nil
        }
    }

    /// The visible rows of terminal `id`'s pane (`capture-pane -p`, no
    /// history), as plain text unless `escapes` keeps the SGR sequences. Nil
    /// when the window is not bound or tmux fails. The Codex startup-prompt
    /// watch reads this (CROW-1410); pre-expiry compaction reads it with
    /// escapes to tell typed text from placeholder styling (CROW-1493).
    public func captureVisibleText(id: UUID, escapes: Bool = false) -> String? {
        guard let resolved = resolvedTargetIfLive(id: id, operation: "captureVisibleText") else { return nil }
        let (ctrl, target) = resolved
        do {
            return try ctrl.captureVisiblePane(target: target, escapes: escapes)
        } catch {
            reportIfTimeout(error)
            return nil
        }
    }

    /// Press `keys` in terminal `id`'s pane, one `send-keys` call per key, in
    /// order, after cancelling copy-mode the way ``sendText(id:text:)`` does.
    /// Each entry is a tmux key name (`"Enter"`) or a literal character
    /// (`"2"`). For answering a TUI menu, where a paste would be wrong
    /// (CROW-1410).
    public func sendKeys(id: UUID, keys: [String]) throws {
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "sendKeys")
        do {
            try ctrl.cancelCopyModeIfActive(target: target)
            for key in keys {
                try ctrl.sendKeys(target: target, keys: [key])
            }
        } catch {
            reportIfTimeout(error)
            throw error
        }
    }

    /// Type `text` literally into terminal `id`'s pane (`send-keys -l`), after
    /// cancelling copy-mode. Keystrokes, not a paste: for a TUI text field
    /// that is answered key by key, like the `AskUserQuestion` picker's
    /// `Type something` row (CROW-1512).
    public func sendLiteral(id: UUID, text: String) throws {
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "sendLiteral")
        do {
            try ctrl.cancelCopyModeIfActive(target: target)
            try ctrl.sendLiteral(target: target, text: text)
        } catch {
            reportIfTimeout(error)
            throw error
        }
    }

    /// Direction for `searchInScrollback`. `backward` walks toward older
    /// output (the common case for Cmd+F on terminal history); `forward`
    /// walks toward newer output.
    public enum SearchDirection {
        case backward
        case forward
    }

    /// Enter tmux copy-mode and start a search for `query` in the
    /// scrollback of terminal `id` (#471 gap 2). Powers the Cmd+F search
    /// affordance. `tmux send-keys -X search-backward "<query>"` jumps the
    /// copy-mode cursor to the most recent match; subsequent calls to
    /// `searchAgain` step through additional matches without re-running
    /// the search. The pane stays in copy-mode until the caller invokes
    /// `exitCopyMode` (or the user hits ESC).
    public func searchInScrollback(
        id: UUID,
        query: String,
        direction: SearchDirection
    ) throws {
        guard !query.isEmpty else { return }
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "searchInScrollback")
        do {
            _ = try ctrl.run(["copy-mode", "-H", "-t", target])
            let command = direction == .backward ? "search-backward" : "search-forward"
            try ctrl.sendKeys(target: target, keys: ["-X", command, query])
        } catch {
            reportIfTimeout(error)
            throw error
        }
    }

    /// Step to the next/previous match for the active search in terminal
    /// `id`'s copy-mode (#471 gap 2). Maps to `search-again` /
    /// `search-reverse` per tmux's own conventions.
    public func searchAgain(id: UUID, reverse: Bool) throws {
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "searchAgain")
        do {
            let command = reverse ? "search-reverse" : "search-again"
            try ctrl.sendKeys(target: target, keys: ["-X", command])
        } catch {
            reportIfTimeout(error)
            throw error
        }
    }

    /// Leave copy-mode in terminal `id`, restoring normal shell input.
    /// Used by the search bar's Done button (#471 gap 2) and by callers
    /// that want to abandon a prompt-jump (#471 gap 6).
    public func exitCopyMode(id: UUID) throws {
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "exitCopyMode")
        do {
            try ctrl.sendKeys(target: target, keys: ["-X", "cancel"])
        } catch {
            reportIfTimeout(error)
            throw error
        }
    }

    /// Jump the copy-mode cursor to the previous OSC 133;A prompt-start
    /// marker in terminal `id` (#471 gap 6). Requires the shell wrapper
    /// to emit a non-passthrough OSC 133;A so tmux's emulator sees it.
    /// Enters copy-mode if not already there.
    public func previousPrompt(id: UUID) throws {
        try sendPromptNav(id: id, command: "previous-prompt")
    }

    /// Sibling of `previousPrompt`. Steps forward through OSC 133;A marks.
    public func nextPrompt(id: UUID) throws {
        try sendPromptNav(id: id, command: "next-prompt")
    }

    private func sendPromptNav(id: UUID, command: String) throws {
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "promptNav")
        do {
            _ = try ctrl.run(["copy-mode", "-H", "-t", target])
            try ctrl.sendKeys(target: target, keys: ["-X", command])
        } catch {
            reportIfTimeout(error)
            throw error
        }
    }
}
