import Foundation
import Testing
@testable import CrowCore
@testable import CrowTerminal

/// CROW-1565: the one-time migration that tags a pre-CROW-1539 window for its
/// terminal when, and only when, it can prove the window is that terminal's.
@Suite("Legacy window migration policy (CROW-1565)")
struct LegacyWindowMigrationPolicyTests {
    private let a = UUID()
    private let b = UUID()
    private let wrapper = "/Applications/Crow.app/Contents/Resources/CrowTerminal_CrowTerminal.bundle/crow-shell-wrapper.sh"

    private func window(
        _ index: Int, _ id: String, tag: String = "", pid: Int32? = 100,
        start: String? = nil, path: String = "/dev/wt-a", current: String? = nil
    ) -> TmuxWindowOrigin {
        TmuxWindowOrigin(index: index, windowID: id, tag: tag, panePID: pid,
                         startCommand: start ?? wrapper, startPath: path, currentPath: current ?? path)
    }

    private func probe(
        _ id: UUID, index: Int, cwd: String = "/dev/wt-a", also: [String] = [], pid: Int32? = 100
    ) -> TmuxLegacyProbe {
        TmuxLegacyProbe(terminalID: id, windowIndex: index, directories: [cwd] + also, wrapperPID: pid)
    }

    private func decide(_ probes: [TmuxLegacyProbe], _ windows: [TmuxWindowOrigin]) -> [UUID: TmuxLegacyMigrationDecision] {
        TmuxBackend.legacyMigrationDecisions(probes: probes, windows: windows)
    }

    // MARK: decisions

    @Test func provenWindowMigrates() {
        let d = decide([probe(a, index: 3)], [window(0, "@0", start: "/usr/bin/tail -f /dev/null"), window(3, "@5")])
        #expect(d[a] == .migrate(windowID: "@5", index: 3))
    }

    @Test func cwdComparedAfterNormalizing() {
        let d = decide([probe(a, index: 3, cwd: "/dev/wt-a/")], [window(3, "@5", path: "/dev/./wt-a")])
        #expect(d[a] == .migrate(windowID: "@5", index: 3))
    }

    @Test func startPathMismatchSkips() {
        let d = decide([probe(a, index: 3, cwd: "/dev/wt-b")], [window(3, "@5")])
        #expect(d[a] == .skip(reason: "start_path_mismatch"))
    }

    @Test func emptyStartPathSkips() {
        let d = decide([probe(a, index: 3, cwd: "")], [window(3, "@5", path: "")])
        #expect(d[a] == .skip(reason: "start_path_mismatch"))
    }

    /// Review: `pane_current_path` follows the foreground process, so a live
    /// `cd` must not turn a proven window into a permanent skip. Only the
    /// start directory is compared.
    @Test func currentPathDriftIsIgnored() {
        let d = decide([probe(a, index: 3)], [window(3, "@5", path: "/dev/wt-a", current: "/dev/wt-a/sub")])
        #expect(d[a] == .migrate(windowID: "@5", index: 3))
        let wrongStart = decide([probe(a, index: 3)], [window(3, "@5", path: "/elsewhere", current: "/dev/wt-a")])
        #expect(wrongStart[a] == .skip(reason: "start_path_mismatch"))
    }

    /// Review: an extra Manager relocated out of the dev root still has its
    /// pre-tag window running in the dev root. The caller passes that root as
    /// another start directory; the pid proof still decides.
    @Test func alternateStartDirectoryIsAccepted() {
        let d = decide([probe(a, index: 3, cwd: "/dev/.crow/managers/a", also: ["/dev"])],
                       [window(3, "@5", path: "/dev")])
        #expect(d[a] == .migrate(windowID: "@5", index: 3))
        let pidWrong = decide([probe(a, index: 3, cwd: "/dev/.crow/managers/a", also: ["/dev"], pid: 1)],
                              [window(3, "@5", path: "/dev")])
        #expect(pidWrong[a] == .skip(reason: "pid_mismatch"))
    }

    @Test func candidateStartDirectoriesDropEmptyAndDuplicates() {
        let binding = TmuxBinding(socketPath: "/s", sessionName: TmuxBackend.cockpitSessionName, windowIndex: 1)
        let c = TmuxLegacyCandidate(terminalID: a, binding: binding, cwd: "/x", alsoStartedIn: ["", "/x", "/y"])
        #expect(c.startDirectories == ["/x", "/y"])
    }

    @Test func pidMismatchSkips() {
        // Same directory, a Crow window, but the pane is not the process this
        // terminal's wrapper started: e.g. another terminal's window in the
        // same dev root took the index.
        let d = decide([probe(a, index: 3, pid: 100)], [window(3, "@5", pid: 200)])
        #expect(d[a] == .skip(reason: "pid_mismatch"))
    }

    @Test func missingWrapperLogSkips() {
        let d = decide([probe(a, index: 3, pid: nil)], [window(3, "@5")])
        #expect(d[a] == .skip(reason: "no_wrapper_log"))
    }

    @Test func unknownPanePIDSkips() {
        let d = decide([probe(a, index: 3, pid: 100)], [window(3, "@5", pid: nil)])
        #expect(d[a] == .skip(reason: "pid_mismatch"))
    }

    @Test func windowNotStartedByWrapperSkips() {
        let d = decide([probe(a, index: 0)], [window(0, "@0", start: "/usr/bin/tail -f /dev/null")])
        #expect(d[a] == .skip(reason: "not_crow_window"))
    }

    @Test func taggedWindowIsNeverRetagged() {
        let other = decide([probe(a, index: 3)], [window(3, "@5", tag: b.uuidString)])
        #expect(other[a] == .skip(reason: "tagged"))
        let ours = decide([probe(a, index: 3)], [window(3, "@5", tag: a.uuidString)])
        #expect(ours[a] == .skip(reason: "already_tagged"))
    }

    @Test func freeIndexSkips() {
        #expect(decide([probe(a, index: 3)], [window(2, "@5")])[a] == .skip(reason: "no_window"))
    }

    @Test func windowTwoTerminalsProveGoesToNeither() {
        // Both records name index 3 and both logs carry the pane's pid (a pid
        // reused by a later wrapper while an old log lingered).
        let d = decide([probe(a, index: 3), probe(b, index: 3)], [window(3, "@5")])
        #expect(d[a] == .skip(reason: "contested"))
        #expect(d[b] == .skip(reason: "contested"))
    }

    @Test func contestOnOneWindowLeavesOthersAlone() {
        let c = UUID()
        let d = decide(
            [probe(a, index: 3), probe(b, index: 3), probe(c, index: 4, cwd: "/dev/wt-c", pid: 300)],
            [window(3, "@5"), window(4, "@6", pid: 300, path: "/dev/wt-c")])
        #expect(d[c] == .migrate(windowID: "@6", index: 4))
        #expect(d[a] == .skip(reason: "contested"))
    }

    @Test func eachTerminalMigratesItsOwnWindow() {
        let d = decide(
            [probe(a, index: 1, cwd: "/dev/wt-a", pid: 11), probe(b, index: 2, cwd: "/dev/wt-b", pid: 22)],
            [window(1, "@1", pid: 11, path: "/dev/wt-a"), window(2, "@2", pid: 22, path: "/dev/wt-b")])
        #expect(d[a] == .migrate(windowID: "@1", index: 1))
        #expect(d[b] == .migrate(windowID: "@2", index: 2))
    }

    // MARK: helpers

    @Test func shellWrapperStartCommand() {
        #expect(TmuxBackend.isShellWrapperStartCommand(wrapper))
        #expect(TmuxBackend.isShellWrapperStartCommand("\"\(wrapper)\""))
        #expect(TmuxBackend.isShellWrapperStartCommand(" '\(wrapper)' "))
        #expect(TmuxBackend.isShellWrapperStartCommand("crow-shell-wrapper.sh"))
        #expect(!TmuxBackend.isShellWrapperStartCommand(""))
        #expect(!TmuxBackend.isShellWrapperStartCommand("/usr/bin/tail -f /dev/null"))
        #expect(!TmuxBackend.isShellWrapperStartCommand("/bin/sh -c 'sleep 60'"))
        #expect(!TmuxBackend.isShellWrapperStartCommand("/tmp/not-crow-shell-wrapper.sh"))
    }

    @Test func wrapperStartPIDTakesLastStartLine() {
        let log = """
            2026-12-01T01:00:00Z start pid=111 shell=/bin/zsh tmux=yes sentinel=/t/s log=/t/l
            2026-12-01T01:00:00Z zdotdir_temp_created path=/t/z
            2026-12-01T02:00:00Z start pid=222 shell=/bin/zsh tmux=yes sentinel=/t/s log=/t/l
            2026-12-01T02:00:01Z precmd_fired
            """
        #expect(TmuxBackend.wrapperStartPID(fromLog: log) == 222)
        #expect(TmuxBackend.wrapperStartPID(fromLog: "2026-12-01T01:00:00Z zdotdir_temp_created path=/t/z\n") == nil)
        #expect(TmuxBackend.wrapperStartPID(fromLog: "") == nil)
        #expect(TmuxBackend.wrapperStartPID(fromLog: "x start pid= shell=/bin/zsh") == nil)
    }

    @Test func lexicalPathNormalizes() {
        #expect(TmuxBackend.lexicalPath("/a/b/") == "/a/b")
        #expect(TmuxBackend.lexicalPath("/a/./b//") == "/a/b")
        #expect(TmuxBackend.lexicalPath("/") == "/")
        #expect(TmuxBackend.lexicalPath("  ") == "")
    }

    @Test func parseWindowOrigins() {
        let out = "0\t@0\t\t41\t/usr/bin/tail -f /dev/null\t/Users/x\t/Users/x\n"
            + "3\t@12\t\(a.uuidString)\t42\t\"\(wrapper)\"\t/dev/wt\t/dev/with\ttab\n"
            + "bogus\n4\tnot-an-id\tx\t1\ty\tz\tw\n5\t@9\t\t\tcmd\t/p\n"
        #expect(TmuxController.parseWindowOrigins(out) == [
            TmuxWindowOrigin(index: 0, windowID: "@0", tag: "", panePID: 41,
                             startCommand: "/usr/bin/tail -f /dev/null", startPath: "/Users/x", currentPath: "/Users/x"),
            TmuxWindowOrigin(index: 3, windowID: "@12", tag: a.uuidString, panePID: 42,
                             startCommand: "\"\(wrapper)\"", startPath: "/dev/wt", currentPath: "/dev/with\ttab"),
        ])
    }
}

/// Real-tmux acceptance tests for CROW-1565. Each test runs its own tmux
/// server on a private socket and kills it on exit; nothing touches the live
/// Crow server. A "pre-CROW-1539 window" is made the way the old build left
/// one: registered through the wrapper, then its `@crow_terminal_id` unset and
/// its binding saved without a `windowID`.
@MainActor
@Suite("Legacy window migration on a real tmux server (CROW-1565)",
       .enabled(if: discoveredTmuxBinary != nil), .serialized)
struct LegacyWindowMigrationIntegrationTests {
    private func socketPath() -> String {
        (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-test-1565-\(UUID().uuidString.prefix(8).lowercased()).sock")
    }

    private func makeBackend(socket: String) -> TmuxBackend {
        let backend = TmuxBackend()
        backend.configure(tmuxBinary: discoveredTmuxBinary!, socketPath: socket)
        return backend
    }

    private func controller(socket: String) -> TmuxController {
        TmuxController(tmuxBinary: discoveredTmuxBinary!, socketPath: socket,
                       sessionName: TmuxBackend.cockpitSessionName)
    }

    /// A fresh directory per terminal, so each has its own cwd like a worktree.
    private func makeDir() throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1565-wt-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// Register a terminal the way any build does, wait for the wrapper to log
    /// its start pid, then strip the tag: what a pre-1539 build left behind.
    private func makeLegacyWindow(
        _ backend: TmuxBackend, id: UUID, cwd: String
    ) async throws -> (binding: TmuxBinding, windowID: String) {
        let registered = try backend.registerTerminal(
            id: id, name: "legacy", cwd: cwd, command: nil, trackReadiness: false)
        let windowID = try #require(registered.windowID)
        // Wait for the first prompt (the sentinel) as well as the wrapper's
        // log line, so the window is fully started like a real legacy one.
        let logPath = backend.wrapperLogPath(for: id)
        let sentinel = backend.sentinelPath(for: id)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: sentinel),
               let log = try? String(contentsOfFile: logPath, encoding: .utf8),
               TmuxBackend.wrapperStartPID(fromLog: log) != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let ctrl = controller(socket: backend.socketPath)
        _ = try ctrl.run(["set-option", "-wu", "-t", ctrl.windowTarget(windowID: windowID),
                      TmuxController.terminalTagOption])
        let legacy = TmuxBinding(socketPath: registered.socketPath, sessionName: registered.sessionName,
                                 windowIndex: registered.windowIndex, windowID: nil)
        return (legacy, windowID)
    }

    /// Acceptance 1 and 4: every live legacy window at its saved index, running
    /// in its terminal's cwd, is tagged and adopted in place. No window is
    /// created and none is closed. A second restart adopts by tag with no
    /// migration work.
    @Test func provenLegacyWindowsAreTaggedAndAdoptedInPlace() async throws {
        let socket = socketPath()
        let before = makeBackend(socket: socket)
        var legacy: [UUID: (binding: TmuxBinding, windowID: String, cwd: String)] = [:]
        for _ in 0..<3 {
            let id = UUID(), cwd = try makeDir()
            let made = try await makeLegacyWindow(before, id: id, cwd: cwd)
            legacy[id] = (made.binding, made.windowID, cwd)
        }
        // The old crowd exits; tmux and its windows stay up.
        before.shutdown(killServer: false)

        let after = makeBackend(socket: socket)
        defer { after.shutdown() }
        let ctrl = controller(socket: socket)
        let windowsBefore = try ctrl.listWindowIdentities()
        #expect(windowsBefore.filter { !$0.tag.isEmpty }.isEmpty, "every window starts untagged")

        let candidates = legacy.map { TmuxLegacyCandidate(terminalID: $0.key, binding: $0.value.binding, cwd: $0.value.cwd) }
        let migrated = after.migrateLegacyWindows(candidates)
        #expect(migrated == legacy.mapValues(\.windowID))

        var persisted: [UUID: TmuxBinding] = [:]
        for (id, entry) in legacy {
            let verified = try after.adoptTerminal(id: id, binding: entry.binding, trackReadiness: false)
            #expect(verified.windowID == entry.windowID, "adopted the original window")
            #expect(verified.windowIndex == entry.binding.windowIndex)
            persisted[id] = verified
        }
        let windowsAfter = try ctrl.listWindowIdentities()
        #expect(Set(windowsAfter.map(\.windowID)) == Set(windowsBefore.map(\.windowID)),
                "no window created, none closed")
        for (id, entry) in legacy {
            #expect(windowsAfter.contains(where: { $0.windowID == entry.windowID && $0.isOwned(by: id) }))
        }

        // Acceptance 4: the next restart sees bindings with a windowID. The
        // migration has nothing to do and adoption goes by tag.
        after.shutdown(killServer: false)
        let third = makeBackend(socket: socket)
        defer { third.shutdown() }
        let again = persisted.map { TmuxLegacyCandidate(terminalID: $0.key, binding: $0.value, cwd: legacy[$0.key]!.cwd) }
        #expect(third.migrateLegacyWindows(again).isEmpty)
        for (id, binding) in persisted {
            let verified = try third.adoptTerminal(id: id, binding: binding, trackReadiness: false)
            #expect(verified == binding)
        }
        #expect(Set(try ctrl.listWindowIdentities().map(\.windowID)) == Set(windowsBefore.map(\.windowID)))
    }

    /// Review: a live session whose foreground command runs in another
    /// directory (`pane_current_path` moved) is still migrated, because the
    /// proof reads `pane_start_path`. An extra Manager relocated out of the dev
    /// root (stored cwd changed, window still in the root) is migrated through
    /// its alternate start directory.
    @Test func foregroundCwdDriftAndRelocatedCwdStillMigrate() async throws {
        let socket = socketPath()
        let before = makeBackend(socket: socket)
        let drifting = UUID(), relocated = UUID()
        let dirA = try makeDir(), devRoot = try makeDir(), identityDir = try makeDir()
        let sub = (dirA as NSString).appendingPathComponent("sub")
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        let madeA = try await makeLegacyWindow(before, id: drifting, cwd: dirA)
        let madeB = try await makeLegacyWindow(before, id: relocated, cwd: devRoot)
        // The shell does not exec: a foreground child runs in `sub`. Typed
        // with raw send-keys, since the untagged window refuses `sendText`.
        let ctrl = controller(socket: socket)
        _ = try ctrl.run(["send-keys", "-t", ctrl.windowTarget(windowID: madeA.windowID),
                          "cd sub && /bin/sleep 60", "Enter"])
        before.shutdown(killServer: false)

        let after = makeBackend(socket: socket)
        defer { after.shutdown() }
        let resolvedSub = TmuxBackend.resolvedPath(sub)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let origin = try ctrl.listWindowOrigins().first(where: { $0.windowID == madeA.windowID })
            if TmuxBackend.resolvedPath(origin?.currentPath ?? "") == resolvedSub { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let origin = try #require(try ctrl.listWindowOrigins().first(where: { $0.windowID == madeA.windowID }))
        #expect(TmuxBackend.resolvedPath(origin.currentPath) == resolvedSub, "the foreground moved")
        #expect(TmuxBackend.resolvedPath(origin.startPath) == TmuxBackend.resolvedPath(dirA), "the start path did not")

        let migrated = after.migrateLegacyWindows([
            TmuxLegacyCandidate(terminalID: drifting, binding: madeA.binding, cwd: dirA),
            // Stored cwd already relocated; the window still runs in the root.
            TmuxLegacyCandidate(terminalID: relocated, binding: madeB.binding, cwd: identityDir,
                                alsoStartedIn: [devRoot]),
        ])
        #expect(migrated == [drifting: madeA.windowID, relocated: madeB.windowID])
        #expect(try after.adoptTerminal(id: drifting, binding: madeA.binding, trackReadiness: false).windowID
            == madeA.windowID)
    }

    /// Acceptance 2: an untagged window at a saved index that doesn't match the
    /// terminal's cwd, or wasn't started by Crow's wrapper, is neither adopted
    /// nor killed. The terminal gets a new window.
    @Test func unprovenUntaggedWindowIsLeftAlone() async throws {
        let socket = socketPath()
        let before = makeBackend(socket: socket)
        let a = UUID(), b = UUID()
        let dirA = try makeDir(), elsewhere = try makeDir()
        let madeA = try await makeLegacyWindow(before, id: a, cwd: dirA)
        let ctrl = controller(socket: socket)
        // A window that isn't Crow's at all, at a saved index.
        let foreignIndex = try ctrl.newWindow(name: "pre-1539", command: "/bin/sh -c 'sleep 60'")
        before.shutdown(killServer: false)

        let after = makeBackend(socket: socket)
        defer { after.shutdown() }
        let windowsBefore = Set(try ctrl.listWindowIdentities().map(\.windowID))
        let candidates = [
            // A's record says a different directory than its window runs in.
            TmuxLegacyCandidate(terminalID: a, binding: madeA.binding, cwd: elsewhere),
            TmuxLegacyCandidate(
                terminalID: b,
                binding: TmuxBinding(socketPath: socket, sessionName: TmuxBackend.cockpitSessionName,
                                     windowIndex: foreignIndex),
                cwd: NSHomeDirectory()),
        ]
        #expect(after.migrateLegacyWindows(candidates).isEmpty)
        #expect(try ctrl.listWindowIdentities().allSatisfy { $0.tag.isEmpty }, "nothing was tagged")

        for candidate in candidates {
            do {
                try after.adoptTerminal(id: candidate.terminalID, binding: candidate.binding, trackReadiness: false)
                Issue.record("an unproven untagged window must not be adopted")
            } catch let error as TmuxBackendError {
                guard case let .windowMismatch(_, owner) = error else {
                    Issue.record("expected windowMismatch, got \(error)")
                    continue
                }
                #expect(owner.isEmpty)
            }
            // What rehydrate does next: a fresh window.
            let fresh = try after.registerTerminal(id: candidate.terminalID, name: "recreated",
                                                   cwd: NSHomeDirectory(), command: nil, trackReadiness: false)
            #expect(!windowsBefore.contains(try #require(fresh.windowID)))
        }
        // Both old windows are still running.
        let ids = Set(try ctrl.listWindowIdentities().map(\.windowID))
        #expect(windowsBefore.isSubset(of: ids))
        #expect(after.reportUntaggedCockpitWindows() == 2)
    }

    /// Acceptance 3: a tagged window at the saved index that belongs to another
    /// terminal behaves as before: not migrated, `windowMismatch`, new window.
    @Test func otherTerminalsTaggedWindowIsNotMigrated() async throws {
        let socket = socketPath()
        let backend = makeBackend(socket: socket)
        defer { backend.shutdown() }
        let a = UUID(), b = UUID()
        let dir = try makeDir()
        let bindingB = try backend.registerTerminal(id: b, name: "B", cwd: dir, command: nil, trackReadiness: false)
        // A's legacy record names B's index, in the same directory.
        let legacyA = TmuxBinding(socketPath: socket, sessionName: TmuxBackend.cockpitSessionName,
                                  windowIndex: bindingB.windowIndex)
        #expect(backend.migrateLegacyWindows([TmuxLegacyCandidate(terminalID: a, binding: legacyA, cwd: dir)]).isEmpty)
        do {
            try backend.adoptTerminal(id: a, binding: legacyA, trackReadiness: false)
            Issue.record("another terminal's window must not be adopted")
        } catch let error as TmuxBackendError {
            guard case let .windowMismatch(index, owner) = error else {
                Issue.record("expected windowMismatch, got \(error)")
                return
            }
            #expect(index == bindingB.windowIndex)
            #expect(UUID(uuidString: owner) == b)
        }
        let windows = try controller(socket: socket).listWindowIdentities()
        #expect(windows.contains(where: { $0.windowID == bindingB.windowID && $0.isOwned(by: b) }))
        #expect(!windows.contains(where: { $0.isOwned(by: a) }))
    }
}
