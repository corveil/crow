import CrowCore
import Foundation

/// One-time migration of windows created before CROW-1539 (CROW-1565).
///
/// CROW-1539 made adoption tag-only: a window is adopted only when its
/// `@crow_terminal_id` option names the terminal. Windows created by an older
/// `crowd` carry no tag, so the first warm restart after upgrading refused
/// every one of them, registered a fresh window per terminal, and left the old
/// windows running. Every agent then ran twice on the same conversation.
///
/// This pass runs once per warm takeover, before any terminal is adopted or
/// registered. For each persisted binding without a `windowID` (a pre-1539
/// store), it looks at the untagged window at the binding's saved index and
/// tags it for the terminal **only when it can prove the window is that
/// terminal's**. The ordinary tag-only adoption then picks it up, the binding
/// gains its `windowID`, and the next restart never comes here again.
///
/// The proof, all required:
///
///   - the window is untagged and sits at the binding's saved index;
///   - its pane was started by Crow's shell wrapper (`pane_start_command`);
///   - it was started in one of the directories the terminal could have been
///     started in (`pane_start_path`; see `TmuxLegacyCandidate`);
///   - its `pane_pid` is the pid the wrapper wrote to this terminal's own log
///     (`crow-wrapper-<terminal UUID>.log`, line `start pid=N`). The wrapper
///     `exec`s the user's shell, so that pid is the pane's process for the
///     window's lifetime. This is the per-terminal fact; the others only say
///     "a Crow window started in this directory".
///   - no other terminal proves the same window.
///
/// The terminal's stored `command` is deliberately not compared: Crow starts
/// every window with the wrapper and types the command into the shell
/// afterwards, so `pane_start_command` is the wrapper for every terminal and
/// never equals `command`. Nor is `pane_current_path` compared: it follows the
/// foreground process, so a `cd` inside a live session would make a proven
/// window fail, and a skip is permanent (the fallback register persists a
/// `windowID`, which takes the row out of the migration for good).
///
/// Nothing here kills, respawns or moves a window. A window that fails any
/// check is left exactly as it is and the terminal gets a new window, which is
/// what happened before this pass existed. Killing by index is the collision
/// CROW-1539 guards against.

/// A persisted terminal whose binding predates window tagging.
public struct TmuxLegacyCandidate: Sendable, Equatable {
    public let terminalID: UUID
    public let binding: TmuxBinding
    /// Every directory the terminal's window may have been started in: its
    /// `cwd`, plus any earlier cwd the caller knows of. An extra Manager's cwd
    /// is moved out of the shared dev root on a later launch (CROW-1281), while
    /// its pre-tag window keeps running where it started.
    public let startDirectories: [String]

    public init(terminalID: UUID, binding: TmuxBinding, cwd: String, alsoStartedIn: [String] = []) {
        self.terminalID = terminalID
        self.binding = binding
        var seen = Set<String>()
        self.startDirectories = ([cwd] + alsoStartedIn).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// One live cockpit window with the facts the migration checks, as
/// `TmuxController.listWindowOrigins` reads them.
struct TmuxWindowOrigin: Sendable, Equatable {
    let index: Int
    let windowID: String
    /// `@crow_terminal_id`, or "" when untagged.
    let tag: String
    /// `#{pane_pid}` of the active pane.
    let panePID: Int32?
    /// `#{pane_start_command}`, as tmux reports it (may be quoted).
    let startCommand: String
    /// `#{pane_start_path}`: the directory the window was created in. Fixed
    /// for the window's life; this is what the proof compares.
    let startPath: String
    /// `#{pane_current_path}`: follows the foreground process. Logged only.
    let currentPath: String
}

/// What the migration knows about one candidate, filesystem reads done.
struct TmuxLegacyProbe: Sendable, Equatable {
    let terminalID: UUID
    let windowIndex: Int
    /// Candidate start directories, already resolved.
    let directories: [String]
    /// The `start pid=` the wrapper logged for this terminal, if its log
    /// survives.
    let wrapperPID: Int32?
}

enum TmuxLegacyMigrationDecision: Equatable {
    /// Tag window `windowID` for the terminal, then adopt it.
    case migrate(windowID: String, index: Int)
    /// Leave everything alone; the terminal gets a new window as before.
    case skip(reason: String)
}

extension TmuxBackend {
    /// File name of the bundled shell wrapper. Matched against the window's
    /// start command by name, not full path: the bundle path can differ
    /// between the build that made the window and this one.
    nonisolated static let shellWrapperFileName = "crow-shell-wrapper.sh"

    // MARK: - Pure policy (unit-tested without tmux)

    /// Decide every candidate at once, so a window two terminals both prove is
    /// given to neither.
    nonisolated static func legacyMigrationDecisions(
        probes: [TmuxLegacyProbe], windows: [TmuxWindowOrigin]
    ) -> [UUID: TmuxLegacyMigrationDecision] {
        var decisions: [UUID: TmuxLegacyMigrationDecision] = [:]
        var claims: [String: [UUID]] = [:]
        var claimedIndex: [String: Int] = [:]
        for probe in probes {
            let id = probe.terminalID
            guard let window = windows.first(where: { $0.index == probe.windowIndex }) else {
                decisions[id] = .skip(reason: "no_window")
                continue
            }
            // A tagged window is either this terminal's (adoption handles it)
            // or someone else's (adoption refuses it). Never re-tag one.
            guard window.tag.isEmpty else {
                let ours = UUID(uuidString: window.tag) == id
                decisions[id] = .skip(reason: ours ? "already_tagged" : "tagged")
                continue
            }
            guard isShellWrapperStartCommand(window.startCommand) else {
                decisions[id] = .skip(reason: "not_crow_window")
                continue
            }
            let startPath = lexicalPath(window.startPath)
            let directories = Set(probe.directories.map(lexicalPath).filter { !$0.isEmpty })
            guard !startPath.isEmpty, directories.contains(startPath) else {
                decisions[id] = .skip(reason: "start_path_mismatch")
                continue
            }
            guard let loggedPID = probe.wrapperPID else {
                decisions[id] = .skip(reason: "no_wrapper_log")
                continue
            }
            guard loggedPID == window.panePID else {
                decisions[id] = .skip(reason: "pid_mismatch")
                continue
            }
            claims[window.windowID, default: []].append(id)
            claimedIndex[window.windowID] = window.index
        }
        for (windowID, ids) in claims {
            if ids.count == 1, let index = claimedIndex[windowID] {
                decisions[ids[0]] = .migrate(windowID: windowID, index: index)
            } else {
                for id in ids { decisions[id] = .skip(reason: "contested") }
            }
        }
        return decisions
    }

    /// Whether `#{pane_start_command}` launched Crow's shell wrapper. tmux may
    /// quote the command (`"/path/crow-shell-wrapper.sh"`), so quotes and
    /// surrounding whitespace are stripped before the file name is compared.
    nonisolated static func isShellWrapperStartCommand(_ startCommand: String) -> Bool {
        var command = startCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = command.first, first == "\"" || first == "'" { command.removeFirst() }
        while let last = command.last, last == "\"" || last == "'" { command.removeLast() }
        guard !command.isEmpty else { return false }
        return command == shellWrapperFileName || command.hasSuffix("/" + shellWrapperFileName)
    }

    /// The pid from the last `start pid=N` line of a wrapper log. The wrapper
    /// writes that line once per window start, and a register deletes the log
    /// first, so the last one belongs to the window currently running.
    nonisolated static func wrapperStartPID(fromLog log: String) -> Int32? {
        for line in log.split(separator: "\n").reversed() {
            guard let range = line.range(of: " start pid=") else { continue }
            let digits = line[range.upperBound...].prefix(while: \.isNumber)
            return Int32(digits)
        }
        return nil
    }

    /// Lexical normal form for comparing directories: standardized, no
    /// trailing slash. Symlinks are resolved separately (`resolvedPath`).
    nonisolated static func lexicalPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var standardized = (trimmed as NSString).standardizingPath
        while standardized.count > 1, standardized.hasSuffix("/") { standardized.removeLast() }
        return standardized
    }

    /// `lexicalPath` with symlinks resolved, so `/var/…` and `/private/var/…`
    /// (or a symlinked dev root) compare equal. Reads the filesystem.
    nonisolated static func resolvedPath(_ path: String) -> String {
        let lexical = lexicalPath(path)
        guard !lexical.isEmpty else { return "" }
        return lexicalPath(URL(fileURLWithPath: lexical).resolvingSymlinksInPath().path)
    }

    // MARK: - The pass

    /// Tag each legacy window that provably belongs to its candidate, so the
    /// tag-only adoption that follows adopts it in place (no new window, no
    /// relaunch). Returns the migrated terminals and their window ids.
    ///
    /// Only reads a cockpit that is already running; never starts a server
    /// and never caches a controller, so a later `adoptTerminal` still tells a
    /// resurrected server from a live one. Candidates with a `windowID`, or on
    /// another socket or session, are ignored. Kills nothing.
    @discardableResult
    public func migrateLegacyWindows(_ candidates: [TmuxLegacyCandidate]) -> [UUID: String] {
        let legacy = candidates.filter { $0.binding.windowID == nil }
        guard !legacy.isEmpty, let ctrl = liveCockpitController() else { return [:] }
        let windows: [TmuxWindowOrigin]
        do { windows = try ctrl.listWindowOrigins() }
        catch {
            reportIfTimeout(error)
            CrowLog.info("[CrowTelemetry tmux:legacy_migration_failed error=\"\(error)\"] (CROW-1565)")
            return [:]
        }

        var probes: [TmuxLegacyProbe] = []
        for candidate in legacy {
            let binding = candidate.binding
            guard binding.socketPath == ctrl.socketPath, binding.sessionName == ctrl.sessionName else {
                logLegacySkip(candidate.terminalID, index: binding.windowIndex, window: nil, reason: "other_socket")
                continue
            }
            let log = try? String(contentsOfFile: wrapperLogPath(for: candidate.terminalID), encoding: .utf8)
            probes.append(TmuxLegacyProbe(
                terminalID: candidate.terminalID,
                windowIndex: binding.windowIndex,
                directories: candidate.startDirectories.map(Self.resolvedPath),
                wrapperPID: log.flatMap(Self.wrapperStartPID(fromLog:))))
        }
        let resolvedWindows = windows.map {
            TmuxWindowOrigin(index: $0.index, windowID: $0.windowID, tag: $0.tag, panePID: $0.panePID,
                             startCommand: $0.startCommand, startPath: Self.resolvedPath($0.startPath),
                             currentPath: $0.currentPath)
        }

        var migrated: [UUID: String] = [:]
        let decisions = Self.legacyMigrationDecisions(probes: probes, windows: resolvedWindows)
        for probe in probes {
            let id = probe.terminalID
            let window = windows.first(where: { $0.index == probe.windowIndex })
            switch decisions[id] ?? .skip(reason: "undecided") {
            case let .migrate(windowID, index):
                do {
                    try ctrl.tagWindow(windowID: windowID, terminalID: id)
                    migrated[id] = windowID
                    CrowLog.info(
                        "[CrowTelemetry tmux:legacy_window_migrated terminal=\(id) window=\(windowID) index=\(index)] "
                            + "tagged a pre-CROW-1539 window for in-place adoption (CROW-1565)")
                } catch {
                    reportIfTimeout(error)
                    logLegacySkip(id, index: index, window: windowID, reason: "tag_failed")
                }
            case let .skip(reason):
                logLegacySkip(id, index: probe.windowIndex, window: window?.windowID, reason: reason)
            }
        }
        return migrated
    }

    /// Log every untagged cockpit window other than window 0 (the session
    /// anchor). After the migration and the adopt/register pass that follows,
    /// nothing Crow tracks is untagged, so these are windows Crow will never
    /// route to or close: legacy windows the migration could not prove, or
    /// windows of sessions since deleted. The operator closes them by hand.
    /// Log only; kills nothing. Returns what it reported.
    @discardableResult
    public func reportUntaggedCockpitWindows() -> Int {
        guard let ctrl = liveCockpitController(),
              let windows = try? ctrl.listWindowOrigins() else { return 0 }
        let leftovers = windows.filter { $0.tag.isEmpty && $0.index != 0 }
        for window in leftovers {
            CrowLog.info(
                "[CrowTelemetry tmux:untagged_window_leftover window=\(window.windowID) index=\(window.index) "
                    + "path=\"\(window.currentPath)\"] no Crow terminal owns this window; "
                    + "close it by hand if it is a duplicate (CROW-1565)")
        }
        if !leftovers.isEmpty {
            CrowLog.info("[CrowTelemetry tmux:untagged_window_leftovers count=\(leftovers.count)] (CROW-1565)")
        }
        return leftovers.count
    }

    /// The cached controller, or a throwaway for the configured socket, when
    /// the cockpit session is live. Not cached (see `cockpitSessionIsLive`).
    private func liveCockpitController() -> TmuxController? {
        guard !tmuxBinary.isEmpty, !socketPath.isEmpty else { return nil }
        let ctrl = controller ?? TmuxController(
            tmuxBinary: tmuxBinary, socketPath: socketPath, sessionName: TmuxBackend.cockpitSessionName)
        return ctrl.hasSession() ? ctrl : nil
    }

    private func logLegacySkip(_ id: UUID, index: Int, window: String?, reason: String) {
        CrowLog.info(
            "[CrowTelemetry tmux:legacy_window_skipped terminal=\(id) index=\(index) "
                + "window=\(window ?? "none") reason=\(reason)] left as is; the terminal gets a new window (CROW-1565)")
    }
}
