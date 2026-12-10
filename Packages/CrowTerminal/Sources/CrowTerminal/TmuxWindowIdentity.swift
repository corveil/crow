import CrowCore
import Foundation

/// Stable window identity for tmux-backed terminals (CROW-1539).
///
/// tmux reuses window **indices**: once a window dies, the next `new-window`
/// can take its index. A terminal bound by index alone can therefore end up
/// pointing at another session's live window, and every send, select and kill
/// then lands there. That happened in production twice: a window died and its
/// index was handed to another session (#1337), and a cold start adopted saved
/// indices that newly registered windows had just taken.
///
/// Identity is now two facts, checked together:
///
///   - `#{window_id}` (`@N`): tmux never reuses one while the server lives,
///     so a command aimed at `crow-cockpit:@N` can only reach that window or
///     fail. It is *not* unique across server restarts (ids restart at `@0`).
///   - the `@crow_terminal_id` window option: the owning terminal's UUID, set
///     when Crow creates the window. It survives anything short of the window
///     dying and is what proves ownership across a restart.
///
/// Every operation on a bound terminal goes through `resolveBoundWindow`,
/// which lists the cockpit windows, checks both facts, and returns a
/// `session:@N` target. A window that is gone or tagged for someone else is
/// never addressed: the binding is dropped (the terminal is dead to this
/// process) and the caller gets `TmuxBackendError.staleBinding`.

/// The window a terminal is bound to in this process.
struct TmuxWindowRef: Sendable, Hashable {
    /// tmux `#{window_id}`, e.g. `@12`.
    let windowID: String
    /// Last index seen for that window. Display and keep-sets only; never a
    /// target.
    var index: Int
}

/// One live cockpit window, as `TmuxController.listWindowIdentities` reports it.
public struct TmuxLiveWindow: Sendable, Equatable {
    public let index: Int
    /// `#{window_id}`, e.g. `@12`.
    public let windowID: String
    /// `@crow_terminal_id`: the owning terminal's UUID, or "" when untagged
    /// (the session anchor, or a window created before CROW-1539).
    public let tag: String
    /// `#{pane_current_command}` of the window's active pane.
    public let command: String

    public init(index: Int, windowID: String, tag: String, command: String = "") {
        self.index = index
        self.windowID = windowID
        self.tag = tag
        self.command = command
    }

    /// Whether this window is tagged as owned by `terminalID`.
    public func isOwned(by terminalID: UUID) -> Bool {
        UUID(uuidString: tag) == terminalID
    }
}

/// Outcome of checking a bound window against the live server.
enum TmuxWindowResolution: Equatable {
    /// The window exists and carries this terminal's tag. `index` is fresh.
    case live(TmuxWindowRef)
    /// No window with that id is alive.
    case gone
    /// A window with that id is alive but tagged for someone else (or not at
    /// all): the server restarted and the id was reissued. `tag` is what it
    /// carries.
    case mismatch(tag: String)

    var reason: String {
        switch self {
        case .live: return "live"
        case .gone: return "gone"
        case .mismatch: return "mismatch"
        }
    }
}

/// What `adoptTerminal` should do with a persisted binding.
enum TmuxAdoptDecision: Equatable {
    /// A live window carries this terminal's tag: adopt it.
    case adopt(TmuxWindowRef)
    /// Nothing carries the tag, but the binding's old index is alive with a
    /// window that is not provably ours (another terminal's tag, or none).
    /// Exactly the case that must never be adopted.
    case occupied(index: Int, tag: String)
    /// Nothing carries the tag and the old index is free.
    case missing
}

extension TmuxBackend {
    // MARK: - Pure policy (unit-tested without tmux)

    /// Check one bound window against a `list-windows` read.
    nonisolated static func resolve(
        terminalID: UUID, windowID: String, in windows: [TmuxLiveWindow]
    ) -> TmuxWindowResolution {
        guard let window = windows.first(where: { $0.windowID == windowID }) else { return .gone }
        guard window.isOwned(by: terminalID) else { return .mismatch(tag: window.tag) }
        return .live(TmuxWindowRef(windowID: window.windowID, index: window.index))
    }

    /// Decide adoption for a persisted binding. Only a window tagged with this
    /// terminal's UUID is ever adopted, wherever it sits: the persisted index
    /// and id are hints, not proof.
    ///
    /// An **untagged** window is never adopted here, even at the binding's
    /// exact index: an untagged window at a saved index is exactly what a cold
    /// start or an index reuse produces, and the index alone can't tell those
    /// from the terminal's own pre-CROW-1539 window. Takeover runs
    /// `migrateLegacyWindows` first, which tags a pre-1539 window only when the
    /// wrapper's logged pid, the start command and the cwd prove it is this
    /// terminal's (CROW-1565); this decision then adopts it by tag like any
    /// other. An untagged window that couldn't be proven is `.occupied`.
    ///
    /// When several windows carry the tag (a recreate that crashed between
    /// registering the new window and killing the old one), the persisted
    /// `windowID` wins, then the newest window (highest `@N`).
    nonisolated static func adoptDecision(
        terminalID: UUID, binding: TmuxBinding, in windows: [TmuxLiveWindow]
    ) -> TmuxAdoptDecision {
        let owned = windows.filter { $0.isOwned(by: terminalID) }
        if let pick = owned.first(where: { $0.windowID == binding.windowID })
            ?? owned.max(by: { windowNumber($0.windowID) < windowNumber($1.windowID) }) {
            return .adopt(TmuxWindowRef(windowID: pick.windowID, index: pick.index))
        }
        if let occupant = windows.first(where: { $0.index == binding.windowIndex }) {
            return .occupied(index: occupant.index, tag: occupant.tag)
        }
        return .missing
    }

    /// Whether a persisted terminal record still has a window (CROW-581 prune,
    /// made tag-aware by CROW-1539). A record is alive when a live window
    /// carries its tag. A record from before tagging (`windowID == nil`) is
    /// also kept while its old index holds an *untagged* window: that may
    /// still be its window, waiting for takeover to migrate (CROW-1565) or
    /// recreate it, and pruning it then would drop a terminal that is about to
    /// come back. A legacy record whose index holds another terminal's tagged
    /// window is dead.
    nonisolated public static func terminalRecordIsAlive(
        terminalID: UUID, binding: TmuxBinding, in windows: [TmuxLiveWindow]
    ) -> Bool {
        if windows.contains(where: { $0.isOwned(by: terminalID) }) { return true }
        guard binding.windowID == nil,
              let occupant = windows.first(where: { $0.index == binding.windowIndex }) else { return false }
        return occupant.tag.isEmpty
    }

    /// Numeric part of `@N`, for ordering. Unparseable ids sort first.
    nonisolated static func windowNumber(_ windowID: String) -> Int {
        Int(windowID.dropFirst()) ?? -1
    }

    // MARK: - The resolver

    /// Resolve `id`'s bound window to a `session:@N` target, verifying on the
    /// live server that the window still exists and is tagged for `id`. Every
    /// send, select, capture and kill goes through this (CROW-1539).
    ///
    /// - Throws `unknownTerminal` when `id` has no binding in this process.
    /// - Throws `staleBinding` when the window is gone or belongs to someone
    ///   else. The binding is dropped first, so the terminal stays dead
    ///   (`isRegistered` is false) and later calls fail fast without asking
    ///   tmux again.
    /// - Rethrows tmux failures (timeouts, a dead server) **without** dropping
    ///   the binding: a slow server is not proof the window is gone.
    ///
    /// Targeting `@N` rather than an index also closes the race between this
    /// check and the command that follows: a window id is never reissued
    /// while the server lives, so if the window dies in between, the command
    /// fails instead of reaching a newcomer.
    func resolveBoundWindow(id: UUID, operation: String) throws -> (ctrl: TmuxController, target: String) {
        guard let ref = bindings[id] else {
            throw TmuxBackendError.unknownTerminal(id)
        }
        let ctrl: TmuxController
        let windows: [TmuxLiveWindow]
        do {
            ctrl = try ensureRunningServer()
            windows = try ctrl.listWindowIdentities()
        } catch {
            reportIfTimeout(error)
            throw error
        }
        switch Self.resolve(terminalID: id, windowID: ref.windowID, in: windows) {
        case let .live(fresh):
            bindings[id] = fresh
            return (ctrl, ctrl.windowTarget(windowID: fresh.windowID))
        case let resolution:
            markBindingStale(id: id, ref: ref, resolution: resolution, operation: operation)
            throw TmuxBackendError.staleBinding(id, reason: resolution.reason)
        }
    }

    /// `resolveBoundWindow` for best-effort reads: nil instead of throwing.
    func resolvedTargetIfLive(id: UUID, operation: String) -> (ctrl: TmuxController, target: String)? {
        try? resolveBoundWindow(id: id, operation: operation)
    }

    /// Drop a binding whose window is gone or not ours, and say so in the log.
    /// The terminal row is left to `SessionService.reconcileTerminalSurfaces`,
    /// which prunes it on its next pass; close and recreate on it already
    /// work without a window (`destroyTerminal` kills nothing it can't verify).
    func markBindingStale(id: UUID, ref: TmuxWindowRef, resolution: TmuxWindowResolution, operation: String) {
        var owner = ""
        if case let .mismatch(tag) = resolution { owner = tag.isEmpty ? "untagged" : tag }
        CrowLog.info(
            "[CrowTelemetry tmux:binding_stale terminal=\(id) window=\(ref.windowID) index=\(ref.index) "
                + "reason=\(resolution.reason) owner=\(owner) op=\(operation)] "
                + "refusing to address a window this terminal does not own (CROW-1539)")
        forgetBinding(id: id)
    }

    /// In-memory teardown shared by `destroyTerminal` and a stale binding:
    /// drop the binding, the active marker, and any readiness watch. Kills
    /// nothing.
    func forgetBinding(id: UUID) {
        bindings.removeValue(forKey: id)
        if activeTerminalID == id { activeTerminalID = nil }
        readinessTasks.removeValue(forKey: id)?.forEach { $0.cancel() }
    }

    // MARK: - Public helpers built on the resolver

    /// Every live cockpit window with its id and owner tag, or nil when tmux
    /// isn't running or the read failed. Never starts a server.
    public func liveCockpitWindowIdentities() -> [TmuxLiveWindow]? {
        guard let ctrl = controller else { return nil }
        do { return try ctrl.listWindowIdentities() }
        catch { reportIfTimeout(error); return nil }
    }

    /// The verified `#{window_id}` of `id`'s window, or nil when `id` is
    /// unbound or its binding is stale. Recreate reads this *before* binding a
    /// replacement, so it can later kill exactly the old window and nothing
    /// else.
    public func verifiedWindowID(for id: UUID) -> String? {
        guard resolvedTargetIfLive(id: id, operation: "verify") != nil else { return nil }
        return bindings[id]?.windowID
    }

    /// Kill window `windowID` only if it is alive and tagged for `terminalID`.
    /// Returns whether it killed anything. Used by recreate to drop the
    /// replaced window; the replacement carries the same tag but a different
    /// id, so it is never the one killed.
    @discardableResult
    public func killWindow(windowID: String, ifOwnedBy terminalID: UUID) -> Bool {
        guard let ctrl = controller else { return false }
        let windows: [TmuxLiveWindow]
        do { windows = try ctrl.listWindowIdentities() }
        catch { reportIfTimeout(error); return false }
        guard case let .live(ref) = Self.resolve(terminalID: terminalID, windowID: windowID, in: windows) else {
            CrowLog.info("[CrowTelemetry tmux:kill_skipped terminal=\(terminalID) window=\(windowID) reason=not_owned] (CROW-1539)")
            return false
        }
        ctrl.killWindow(target: ctrl.windowTarget(windowID: ref.windowID))
        observedAltBufferWindows.remove(ref.index)
        return true
    }

    /// Kill every live cockpit window tagged for `terminalID`, before or
    /// without a binding in this process, and return how many. Never starts a
    /// server: with the cockpit gone there is nothing to kill. Untagged windows
    /// are never touched, since nothing proves whose they are (CROW-1539).
    ///
    /// For a terminal whose saved window must not be adopted: the primary
    /// Manager moving to the development root at takeover (crow#1348) is
    /// relaunched in a new window, and the old one, still running its agent
    /// in the wrong folder after a warm `crowd` restart, must go first.
    @discardableResult
    public func killWindows(ownedBy terminalID: UUID) -> Int {
        guard let ctrl = liveCockpitController() else { return 0 }
        let windows: [TmuxLiveWindow]
        do { windows = try ctrl.listWindowIdentities() }
        catch { reportIfTimeout(error); return 0 }
        let owned = Self.windows(ownedBy: terminalID, in: windows)
        for window in owned {
            ctrl.killWindow(target: ctrl.windowTarget(windowID: window.windowID))
            observedAltBufferWindows.remove(window.index)
        }
        return owned.count
    }

    /// The windows tagged for `terminalID`. Pure, for `killWindows(ownedBy:)`.
    nonisolated static func windows(ownedBy terminalID: UUID, in windows: [TmuxLiveWindow]) -> [TmuxLiveWindow] {
        windows.filter { $0.isOwned(by: terminalID) }
    }

    /// Verified current index of `id`'s window, or nil when unbound or stale.
    /// For callers that hand an index to something outside this type (the
    /// web view's `select-window`).
    public func verifiedWindowIndex(for id: UUID) -> Int? {
        guard resolvedTargetIfLive(id: id, operation: "index") != nil else { return nil }
        return bindings[id]?.index
    }
}
