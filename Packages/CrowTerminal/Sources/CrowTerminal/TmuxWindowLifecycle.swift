import CrowCore
import Foundation

/// Window register / adopt / destroy / kill / list, plus `makeActive`.
///
/// Extracted from `TmuxBackend` (CROW-1222). Public methods stay on
/// `TmuxBackend` via this extension so callers keep `TmuxBackend.shared.*`
/// and shared state stays on the facade — no second singleton.

extension TmuxBackend {
    // MARK: - Per-terminal API

    /// Create a new tmux window for `id`. If the cockpit session doesn't
    /// exist yet, starts it. Returns the binding so callers can persist
    /// it on the `SessionTerminal` row.
    ///
    /// `agentSurface` selects this window's scroll model (ADR-0013): a
    /// repainting agent TUI gets `alternate-screen on`, while a plain shell
    /// keeps the global `off` and the unified 50k scrollback. Callers should
    /// pass `SessionTerminal.isAgentSurface(session:)` rather than a hand-rolled
    /// test — in particular `isManaged` ALONE is wrong, because the Manager's
    /// terminal is built without that flag yet still runs an agent.
    ///
    /// `usesAlternateScreen` is the per-agent capability (CROW-1008 / CROW-1010).
    /// `true` (Claude Code) relies on the alt buffer to kill sediment. `false`
    /// (Cursor, and any inline renderer) still gets `alternate-screen on` so
    /// `list-terminals` classifies the window as an agent surface, but keeps
    /// the unified 50k history — its transcript is legitimate native scrollback
    /// and the wheel at a non-mouse-tracking prompt scrolls it (#850). The
    /// CROW-1008 `history-limit 0` clamp is retracted: it deleted Cursor's only
    /// scroll path. The flag is forwarded to the client as
    /// `uses_alternate_screen` so `applySurfaceScrollback` caps xterm only for
    /// true alt-buffer agents.
    @discardableResult
    public func registerTerminal(
        id: UUID,
        name: String,
        cwd: String,
        command: String?,
        trackReadiness: Bool,
        agentKind: AgentKind? = nil,
        agentSurface: Bool = false,
        usesAlternateScreen _: Bool = true,
        extraEnv: [String: String] = [:],
        newWindowTimeout: TimeInterval = TmuxController.defaultTimeout
    ) throws -> TmuxBinding {
        precondition(!tmuxBinary.isEmpty, "TmuxBackend.configure(...) must be called first")
        let ctrl: TmuxController
        do {
            ctrl = try ensureRunningServer()
        } catch {
            reportIfTimeout(error)
            throw error
        }

        // Each window gets its own sentinel path so concurrent terminals
        // don't race on the same file.
        let sentinelPath = sentinelPath(for: id)
        try? FileManager.default.removeItem(atPath: sentinelPath)
        sentinels[id] = sentinelPath

        // Per-terminal wrapper log. The bundled shell wrapper writes stage
        // breadcrumbs here so `captureDiagnostics(id:)` can include them in
        // the .timedOut bundle (issue #256).
        let wrapperLog = wrapperLogPath(for: id)
        try? FileManager.default.removeItem(atPath: wrapperLog)
        wrapperLogs[id] = wrapperLog

        // Shell wrapper does the readiness markers + sources user's shell
        // config. Each tmux window's child process *is* the wrapper.
        guard let wrapperURL = BundledResources.shellWrapperScriptURL else {
            throw TmuxBackendError.bundledResourceMissing("crow-shell-wrapper.sh")
        }
        let wrapperPath = wrapperURL.path

        var env = [
            "CROW_SENTINEL": sentinelPath,
            "CROW_WRAPPER_LOG": wrapperLog,
        ]
        // Caller-supplied vars (e.g. CROW_ARTIFACTS_DIR / CROW_SESSION_ID).
        // Merged first so the built-ins below always win on any collision.
        for (key, value) in extraEnv { env[key] = value }
        if let agentKind {
            for (key, value) in CrowAttribution.environmentEntries(for: agentKind) {
                env[key] = value
            }
        }
        if !cwd.isEmpty { env["PWD"] = cwd }

        // CROW-487: hand the per-devroot bin dir to the wrapper so it can
        // prepend it to PATH *after* user rc sourcing — that's the only
        // insertion point that survives `export PATH=…` in `.zshrc`. We also
        // seed the window's PATH directly so non-rc shells (fish, the
        // unknown-shell fallback branch of the wrapper, processes that
        // bypass the wrapper entirely) still find the symlink farm.
        if !crowBinDir.isEmpty {
            env["CROW_BIN_DIR"] = crowBinDir
            env["PATH"] = "\(crowBinDir):\(ShellEnvironment.shared.resolvedPATH)"
        }

        // CROW-1010: do not clamp `history-limit` for inline agents. Cursor's
        // history is a clean transcript and the local-viewport wheel (#850) is
        // its only scroll path; `history-limit 0` made that wheel a no-op.
        // Alt-buffer agents (Claude Code) don't need a clamp either — the alt
        // buffer has no history. `usesAlternateScreen` is still accepted so
        // callers keep passing the capability; list-terminals reads it from
        // AgentRegistry and forwards `uses_alternate_screen` to the client.

        let created = try ctrl.newWindowIdentified(
            name: name,
            cwd: cwd.isEmpty ? nil : cwd,
            env: env,
            command: wrapperPath,
            timeout: newWindowTimeout
        )
        let windowIndex = created.index
        let target = ctrl.windowTarget(windowID: created.windowID)
        // CROW-1539: tag the window with its owner before anything can bind to
        // it. The tag is what adopt and every later send/select/kill verify,
        // so an untagged window is useless to us: if tagging fails, kill the
        // window we just made (addressed by its id, so it can only be ours)
        // and fail the register rather than leave an unverifiable binding.
        do {
            try ctrl.tagWindow(windowID: created.windowID, terminalID: id)
        } catch {
            ctrl.killWindow(target: target)
            reportIfTimeout(error)
            throw error
        }
        bindings[id] = TmuxWindowRef(windowID: created.windowID, index: windowIndex)
        // CROW-1023: a freshly created window has not entered the alt buffer
        // yet, so forget any observation a prior tenant of this index left
        // behind (tmux reuses freed indices). Detection re-latches on the next
        // `list-windows` read once this window actually enters the alt screen.
        observedAltBufferWindows.remove(windowIndex)

        // Hand agent-TUI windows their own viewport BEFORE the launch command
        // below is pasted, so an agent that *does* request smcup enters the alt
        // buffer on its very first repaint and never deposits a frame into the
        // shared history (#822). For inline renderers the option is inert but
        // still the source of truth for `agent_surface` on list-terminals.
        if agentSurface {
            enableAlternateScreen(target: target)
        }

        if trackReadiness {
            startReadinessWatch(id: id, sentinelPath: sentinelPath)
        }

        // If the caller supplied an initial command (e.g. `claude --continue`),
        // route it through the buffer-paste path — same as PROD #3.
        if let command, !command.isEmpty {
            try sendText(id: id, text: command + "\n")
        }

        return TmuxBinding(
            socketPath: ctrl.socketPath,
            sessionName: ctrl.sessionName,
            windowIndex: windowIndex,
            windowID: created.windowID
        )
    }

    /// Re-bind a terminal to a window that already exists in the live tmux
    /// server (e.g. on app restart with a long-lived session). No new
    /// window is created.
    ///
    /// Adopts only a window tagged with this terminal's UUID (CROW-1539). A
    /// window merely sitting at the saved index is not enough: tmux reuses
    /// indices, and on a cold start newly registered windows take the low
    /// indices in order, so a saved index often names another session's
    /// window. Untagged windows (from before tagging) are never adopted, for
    /// the same reason; see `adoptDecision`. Takeover's `migrateLegacyWindows`
    /// tags the ones it can prove first (CROW-1565). Returns the binding as verified,
    /// with the live index and `windowID` filled in, so the caller can persist
    /// it when it differs.
    @discardableResult
    public func adoptTerminal(id: UUID, binding: TmuxBinding, trackReadiness: Bool) throws -> TmuxBinding {
        let (ctrl, serverWasResurrected) = try ensureRunningServerReportingResurrection()
        guard ctrl.socketPath == binding.socketPath, ctrl.sessionName == binding.sessionName else {
            throw TmuxBackendError.bindingMismatch(
                expected: binding.socketPath + ":" + binding.sessionName,
                actual: ctrl.socketPath + ":" + ctrl.sessionName
            )
        }
        let windows = try ctrl.listWindowIdentities()
        let ref: TmuxWindowRef
        switch Self.adoptDecision(terminalID: id, binding: binding, in: windows) {
        case let .adopt(found):
            ref = found
        case _ where serverWasResurrected:
            // A binding exists but the server had to be respawned from
            // scratch: every window is gone, not just this one — the server
            // crashed (or the machine rebooted) since the binding was made.
            // Distinguish that from a single closed window (#588).
            throw TmuxBackendError.serverCrashed
        case let .occupied(index, tag):
            CrowLog.info(
                "[CrowTelemetry tmux:adopt_refused terminal=\(id) index=\(index) "
                    + "owner=\(tag.isEmpty ? "untagged" : tag)] saved index holds a window this terminal does not own (CROW-1539)")
            throw TmuxBackendError.windowMismatch(index: index, owner: tag)
        case .missing:
            throw TmuxBackendError.windowNotFound(binding.windowIndex)
        }
        bindings[id] = ref
        // No sentinel re-fire on adoption — the wrapper's precmd already
        // touched the file when the original window was created.
        let sentinelPath = sentinelPath(for: id)
        sentinels[id] = sentinelPath
        wrapperLogs[id] = wrapperLogPath(for: id)
        if trackReadiness, FileManager.default.fileExists(atPath: sentinelPath) {
            onReadinessChanged?(id, .shellReady)
        } else if trackReadiness {
            startReadinessWatch(id: id, sentinelPath: sentinelPath)
        }
        var verified = binding
        verified.windowIndex = ref.index
        verified.windowID = ref.windowID
        return verified
    }

    /// Bring `id`'s window into focus. Called by the UI when the user
    /// switches tabs.
    ///
    /// The `select-window` shell-out runs synchronously on the main actor so tab
    /// switches stay strictly serialized — the dedup guard, the `select-window`,
    /// and the `activeTerminalID` update are atomic w.r.t. other switches, giving
    /// last-switch-wins. This is safe even mid-window-open-animation because
    /// `TmuxController.run` no longer pumps a nested run loop while waiting
    /// (#653): the main thread blocks on the child without re-entering the
    /// in-flight CoreAnimation commit that used to SIGSEGV. Deliberately NOT moved
    /// off the main actor — doing so let two in-flight switches race and could
    /// leave tmux focused on the wrong window until the next `makeActive`
    /// (PR #658 review).
    public func makeActive(id: UUID) throws {
        guard bindings[id] != nil else {
            throw TmuxBackendError.unknownTerminal(id)
        }
        // Already the selected window — skip the redundant `select-window`
        // subprocess (see `activeTerminalID`).
        if id == activeTerminalID { return }
        let start = Date()
        let (ctrl, target) = try resolveBoundWindow(id: id, operation: "select")
        do {
            try ctrl.selectWindow(target: target)
        } catch {
            reportIfTimeout(error)
            throw error
        }
        // Record only after a successful switch — a failed `select-window`
        // must not suppress the next attempt.
        activeTerminalID = id
        let elapsedMS = Int((Date().timeIntervalSince(start)) * 1000)
        // Operator-greppable: `[CrowTelemetry tmux:tab_switch_ms=…]`. Easy
        // to graph from logs today; trivially re-routed to a real metrics
        // pipeline once one exists.
        CrowLog.info("[CrowTelemetry tmux:tab_switch_ms=\(elapsedMS) terminal=\(id)]")
    }

    /// Destroy the tmux window backing `id` and forget the binding.
    ///
    /// Kills only a window the resolver verifies is `id`'s (CROW-1539). A
    /// binding whose window is gone, or whose index/id now names another
    /// terminal's window, is forgotten without killing anything — so closing
    /// or recreating a stale terminal can never take down a live session. A
    /// tmux failure during the check also kills nothing (the safe direction;
    /// the orphan reaper collects a genuinely leaked window later).
    public func destroyTerminal(id: UUID) {
        if let resolved = resolvedTargetIfLive(id: id, operation: "kill"),
           let ref = bindings[id] {
            resolved.ctrl.killWindow(target: resolved.target)
            // CROW-1023: drop the alt-buffer latch on this path too, so a
            // recycled index never inherits it (review).
            observedAltBufferWindows.remove(ref.index)
        }
        // Drop the binding and active marker, and cancel in-flight readiness
        // watch Tasks so a 30s waiter doesn't fire `onReadinessChanged`
        // against a stale id long after the tab is gone (issue #282).
        forgetBinding(id: id)
        if let sentinelPath = sentinels.removeValue(forKey: id) {
            try? FileManager.default.removeItem(atPath: sentinelPath)
        }
        if let logPath = wrapperLogs.removeValue(forKey: id) {
            try? FileManager.default.removeItem(atPath: logPath)
        }
    }

    /// Live cockpit windows as (index, pinned name, foreground command). `[]` if
    /// tmux is unavailable or the read fails.
    public func listCockpitWindows() -> [(index: Int, name: String, command: String)] {
        guard let ctrl = controller else { return [] }
        do { return try ctrl.listWindows() }
        catch { reportIfTimeout(error); return [] }
    }

    // `killWindow(index:)` is gone (CROW-1539): a stored index is not an
    // identity. Recreate drops the replaced window with
    // `killWindow(windowID:ifOwnedBy:)`, which verifies the tag first.
}
