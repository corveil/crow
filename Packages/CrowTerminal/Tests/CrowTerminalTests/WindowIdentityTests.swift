import Foundation
import Testing
@testable import CrowCore
@testable import CrowTerminal

/// CROW-1539: terminals are bound to a stable window identity (`#{window_id}`
/// plus the `@crow_terminal_id` tag), never to a reusable tmux index.
@Suite("Window identity policy (CROW-1539)")
struct WindowIdentityPolicyTests {
    private let a = UUID()
    private let b = UUID()

    private func binding(index: Int, windowID: String?) -> TmuxBinding {
        TmuxBinding(socketPath: "/s", sessionName: TmuxBackend.cockpitSessionName,
                    windowIndex: index, windowID: windowID)
    }

    // MARK: resolve

    @Test func resolveLiveRefreshesIndex() {
        let windows = [TmuxLiveWindow(index: 4, windowID: "@7", tag: a.uuidString)]
        #expect(TmuxBackend.resolve(terminalID: a, windowID: "@7", in: windows)
            == .live(TmuxWindowRef(windowID: "@7", index: 4)))
    }

    @Test func resolveTagIsCaseInsensitive() {
        let windows = [TmuxLiveWindow(index: 1, windowID: "@1", tag: a.uuidString.lowercased())]
        #expect(TmuxBackend.resolve(terminalID: a, windowID: "@1", in: windows)
            == .live(TmuxWindowRef(windowID: "@1", index: 1)))
    }

    @Test func resolveGoneWhenIdAbsentEvenIfIndexReused() {
        // A's window @3 at index 2 died; B's new window took index 2 as @5.
        let windows = [TmuxLiveWindow(index: 2, windowID: "@5", tag: b.uuidString)]
        #expect(TmuxBackend.resolve(terminalID: a, windowID: "@3", in: windows) == .gone)
    }

    @Test func resolveMismatchWhenIdReissuedToAnotherTerminal() {
        // After a server restart `@3` is someone else's window.
        let windows = [TmuxLiveWindow(index: 3, windowID: "@3", tag: b.uuidString)]
        #expect(TmuxBackend.resolve(terminalID: a, windowID: "@3", in: windows)
            == .mismatch(tag: b.uuidString))
    }

    @Test func resolveMismatchWhenUntagged() {
        let windows = [TmuxLiveWindow(index: 3, windowID: "@3", tag: "")]
        #expect(TmuxBackend.resolve(terminalID: a, windowID: "@3", in: windows) == .mismatch(tag: ""))
    }

    // MARK: windows(ownedBy:) (crow#1348)

    @Test func ownedWindowsAreTheTaggedOnesOnlyWhateverTheirIndex() {
        let windows = [
            TmuxLiveWindow(index: 0, windowID: "@0", tag: ""),
            TmuxLiveWindow(index: 1, windowID: "@1", tag: a.uuidString.lowercased()),
            TmuxLiveWindow(index: 2, windowID: "@5", tag: b.uuidString),
            TmuxLiveWindow(index: 3, windowID: "@6", tag: a.uuidString),
            TmuxLiveWindow(index: 4, windowID: "@7", tag: ""),
        ]
        // A recreate that crashed mid-way can leave two windows tagged for A;
        // both go. Untagged windows and B's never do.
        #expect(TmuxBackend.windows(ownedBy: a, in: windows).map(\.windowID) == ["@1", "@6"])
        #expect(TmuxBackend.windows(ownedBy: UUID(), in: windows).isEmpty)
    }

    // MARK: adopt

    @Test func adoptFollowsTagNotIndex() {
        let windows = [
            TmuxLiveWindow(index: 2, windowID: "@9", tag: b.uuidString),
            TmuxLiveWindow(index: 6, windowID: "@4", tag: a.uuidString),
        ]
        #expect(TmuxBackend.adoptDecision(terminalID: a, binding: binding(index: 2, windowID: "@4"), in: windows)
            == .adopt(TmuxWindowRef(windowID: "@4", index: 6)))
    }

    @Test func adoptPrefersPersistedIdThenNewestAmongDuplicates() {
        let windows = [
            TmuxLiveWindow(index: 1, windowID: "@2", tag: a.uuidString),
            TmuxLiveWindow(index: 5, windowID: "@10", tag: a.uuidString),
        ]
        #expect(TmuxBackend.adoptDecision(terminalID: a, binding: binding(index: 1, windowID: "@2"), in: windows)
            == .adopt(TmuxWindowRef(windowID: "@2", index: 1)))
        #expect(TmuxBackend.adoptDecision(terminalID: a, binding: binding(index: 1, windowID: "@99"), in: windows)
            == .adopt(TmuxWindowRef(windowID: "@10", index: 5)))
    }

    @Test func adoptRefusesAnotherTerminalsWindowAtSavedIndex() {
        let windows = [TmuxLiveWindow(index: 7, windowID: "@7", tag: b.uuidString)]
        #expect(TmuxBackend.adoptDecision(terminalID: a, binding: binding(index: 7, windowID: "@7"), in: windows)
            == .occupied(index: 7, tag: b.uuidString))
    }

    /// Migration: an old binding (no `windowID`) whose index holds an untagged
    /// window is stale, never adopted.
    @Test func adoptRefusesUntaggedWindowForLegacyBinding() {
        let windows = [TmuxLiveWindow(index: 3, windowID: "@3", tag: "")]
        #expect(TmuxBackend.adoptDecision(terminalID: a, binding: binding(index: 3, windowID: nil), in: windows)
            == .occupied(index: 3, tag: ""))
    }

    @Test func adoptMissingWhenNothingAtIndex() {
        let windows = [TmuxLiveWindow(index: 0, windowID: "@0", tag: "")]
        #expect(TmuxBackend.adoptDecision(terminalID: a, binding: binding(index: 4, windowID: "@4"), in: windows)
            == .missing)
    }

    // MARK: record liveness (reconcile prune)

    @Test func recordAliveOnlyWithItsTag() {
        let reused = [TmuxLiveWindow(index: 2, windowID: "@8", tag: b.uuidString)]
        #expect(!TmuxBackend.terminalRecordIsAlive(
            terminalID: a, binding: binding(index: 2, windowID: "@2"), in: reused))
        let own = [TmuxLiveWindow(index: 5, windowID: "@2", tag: a.uuidString)]
        #expect(TmuxBackend.terminalRecordIsAlive(
            terminalID: a, binding: binding(index: 2, windowID: "@2"), in: own))
    }

    @Test func legacyRecordKeptOnlyWhileItsIndexIsUntagged() {
        let legacy = binding(index: 3, windowID: nil)
        #expect(TmuxBackend.terminalRecordIsAlive(
            terminalID: a, binding: legacy,
            in: [TmuxLiveWindow(index: 3, windowID: "@3", tag: "")]))
        #expect(!TmuxBackend.terminalRecordIsAlive(
            terminalID: a, binding: legacy,
            in: [TmuxLiveWindow(index: 3, windowID: "@3", tag: b.uuidString)]))
        #expect(!TmuxBackend.terminalRecordIsAlive(
            terminalID: a, binding: legacy,
            in: [TmuxLiveWindow(index: 0, windowID: "@0", tag: "")]))
    }

    // MARK: parsing

    @Test func parseWindowIdentities() {
        let out = "0\t@0\t\ttail\n3\t@12\t\(a.uuidString)\tzsh\nbogus\n4\tnot-an-id\tx\ty\n"
        #expect(TmuxController.parseWindowIdentities(out) == [
            TmuxLiveWindow(index: 0, windowID: "@0", tag: "", command: "tail"),
            TmuxLiveWindow(index: 3, windowID: "@12", tag: a.uuidString, command: "zsh"),
        ])
    }

    @Test func exitMonitorSampleRequiresIdAndTag() {
        #expect(TmuxBackend.exitMonitorSample("@4\t\(a.uuidString)\tclaude\n", windowID: "@4", terminalID: a) == "claude")
        // display-message on a dead id exits 0 with empty fields.
        #expect(TmuxBackend.exitMonitorSample("\t\t\n", windowID: "@4", terminalID: a) == nil)
        #expect(TmuxBackend.exitMonitorSample("@4\t\(b.uuidString)\tzsh\n", windowID: "@4", terminalID: a) == nil)
        #expect(TmuxBackend.exitMonitorSample(nil, windowID: "@4", terminalID: a) == nil)
    }
}

/// Real-tmux acceptance tests for CROW-1539. Every test runs its own tmux
/// server on a private socket and kills it on exit; nothing touches the live
/// Crow server.
@MainActor
@Suite("Window identity on a real tmux server (CROW-1539)",
       .enabled(if: discoveredTmuxBinary != nil), .serialized)
struct WindowIdentityIntegrationTests {
    private func socketPath() -> String {
        (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-test-1539-\(UUID().uuidString.prefix(8).lowercased()).sock")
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

    private func register(_ backend: TmuxBackend, _ id: UUID, _ name: String) throws -> TmuxBinding {
        try backend.registerTerminal(id: id, name: name, cwd: NSHomeDirectory(),
                                     command: nil, trackReadiness: false)
    }

    /// Poll a pane until `marker` shows up (or not), for the positive control.
    private func paneContains(_ ctrl: TmuxController, windowID: String, _ marker: String,
                              within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if let text = try? ctrl.capturePane(target: ctrl.windowTarget(windowID: windowID), linesBack: 50),
               text.contains(marker) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        } while Date() < deadline
        return false
    }

    @Test func registerTagsWindowAndPersistsWindowID() throws {
        let socket = socketPath()
        let backend = makeBackend(socket: socket)
        defer { backend.shutdown() }
        let id = UUID()
        let binding = try register(backend, id, "tagged")
        let windowID = try #require(binding.windowID)
        #expect(windowID.hasPrefix("@"))
        let live = try controller(socket: socket).listWindowIdentities()
        let window = try #require(live.first(where: { $0.windowID == windowID }))
        #expect(window.index == binding.windowIndex)
        #expect(window.isOwned(by: id))
        #expect(backend.windowScrollbackClassification()?.terminalWindows[id] == binding.windowIndex)
    }

    /// Acceptance 1: A is bound to index N, A's window dies, B's new window
    /// takes index N. Adopt does not adopt A, a send to A does not reach B, and
    /// closing A leaves B's window alive.
    @Test func reusedIndexIsNeverAddressedThroughStaleBinding() async throws {
        let socket = socketPath()
        let backend = makeBackend(socket: socket)
        defer { backend.shutdown() }
        let ctrl = controller(socket: socket)

        let a = UUID(), b = UUID()
        let bindingA = try register(backend, a, "A")
        let windowA = try #require(bindingA.windowID)

        // A's window dies behind Crow's back (agent exit, manual kill, ...).
        ctrl.killWindow(target: ctrl.windowTarget(windowID: windowA))
        let bindingB = try register(backend, b, "B")
        let windowB = try #require(bindingB.windowID)
        #expect(bindingB.windowIndex == bindingA.windowIndex, "tmux reuses the freed index")
        #expect(windowB != windowA, "but never the window id")

        // Positive control: text sent to B does land in B's pane.
        let controlMarker = "B-OWN-\(UUID().uuidString.prefix(8))"
        try backend.sendText(id: b, text: controlMarker)
        #expect(await paneContains(ctrl, windowID: windowB, controlMarker, within: 5))

        // A send to A is refused and never reaches B.
        let marker = "MISROUTED-\(UUID().uuidString.prefix(8))"
        do {
            try backend.sendText(id: a, text: marker + "\n")
            Issue.record("send to a stale binding must throw")
        } catch let error as TmuxBackendError {
            guard case let .staleBinding(id, reason) = error, id == a, reason == "gone" else {
                Issue.record("expected staleBinding(gone), got \(error)")
                return
            }
        }
        #expect(!backend.isRegistered(id: a), "the stale binding is dropped")
        #expect(!(await paneContains(ctrl, windowID: windowB, marker, within: 1)))
        #expect(throws: TmuxBackendError.self) { try backend.makeActive(id: a) }

        // Adopt with A's persisted binding refuses B's window at index N.
        do {
            try backend.adoptTerminal(id: a, binding: bindingA, trackReadiness: false)
            Issue.record("adopt must not take another terminal's window")
        } catch let error as TmuxBackendError {
            guard case let .windowMismatch(index, owner) = error else {
                Issue.record("expected windowMismatch, got \(error)")
                return
            }
            #expect(index == bindingA.windowIndex)
            #expect(UUID(uuidString: owner) == b)
        }

        // Closing A kills nothing: B's window survives.
        backend.destroyTerminal(id: a)
        #expect(try ctrl.listWindowIdentities().contains(where: { $0.windowID == windowB && $0.isOwned(by: b) }))
        #expect(backend.isRegistered(id: b))
    }

    /// Close while the binding is still held in memory (the window died but
    /// nothing has resolved it yet): destroy verifies first and kills nothing.
    @Test func destroyOnStaleBindingKillsNoWindow() throws {
        let socket = socketPath()
        let backend = makeBackend(socket: socket)
        defer { backend.shutdown() }
        let ctrl = controller(socket: socket)

        let a = UUID(), b = UUID()
        let bindingA = try register(backend, a, "A")
        ctrl.killWindow(target: ctrl.windowTarget(windowID: try #require(bindingA.windowID)))
        let bindingB = try register(backend, b, "B")
        #expect(backend.isRegistered(id: a))

        backend.destroyTerminal(id: a)
        #expect(!backend.isRegistered(id: a))
        let windows = try ctrl.listWindowIdentities()
        #expect(windows.contains(where: { $0.windowID == bindingB.windowID && $0.isOwned(by: b) }))
    }

    /// Recreate's kill: only the old window carrying the terminal's tag dies;
    /// another terminal's window is refused, and so is the replacement.
    @Test func killWindowIfOwnedRefusesOtherWindows() throws {
        let socket = socketPath()
        let backend = makeBackend(socket: socket)
        defer { backend.shutdown() }
        let ctrl = controller(socket: socket)

        let a = UUID(), b = UUID()
        let oldA = try register(backend, a, "A-old")
        let bindingB = try register(backend, b, "B")
        let newA = try register(backend, a, "A-new")  // recreate re-registers the same id
        let oldID = try #require(oldA.windowID)
        let windowB = try #require(bindingB.windowID)

        #expect(!backend.killWindow(windowID: windowB, ifOwnedBy: a))
        #expect(backend.killWindow(windowID: oldID, ifOwnedBy: a))
        let ids = Set(try ctrl.listWindowIdentities().map(\.windowID))
        #expect(!ids.contains(oldID))
        #expect(ids.contains(windowB))
        #expect(ids.contains(try #require(newA.windowID)))
        #expect(backend.verifiedWindowID(for: a) == newA.windowID)
    }

    /// Migration: a binding saved before CROW-1539 (no `windowID`) whose index
    /// holds an untagged live window is stale and is not adopted.
    @Test func legacyBindingIsNotAdoptedIntoUntaggedWindow() throws {
        let socket = socketPath()
        let backend = makeBackend(socket: socket)
        defer { backend.shutdown() }
        _ = try register(backend, UUID(), "warm-up")  // starts the cockpit
        let ctrl = controller(socket: socket)
        let legacyIndex = try ctrl.newWindow(name: "pre-1539", command: "/bin/sh -c 'sleep 60'")

        let legacy = TmuxBinding(socketPath: socket, sessionName: TmuxBackend.cockpitSessionName,
                                 windowIndex: legacyIndex)
        #expect(legacy.windowID == nil)
        let id = UUID()
        do {
            try backend.adoptTerminal(id: id, binding: legacy, trackReadiness: false)
            Issue.record("an untagged window must never be adopted")
        } catch let error as TmuxBackendError {
            guard case let .windowMismatch(index, owner) = error else {
                Issue.record("expected windowMismatch, got \(error)")
                return
            }
            #expect(index == legacyIndex)
            #expect(owner.isEmpty)
        }
        #expect(!backend.isRegistered(id: id))
    }

    /// Acceptance 2: cold start where the server was already up, so takeover
    /// took the adopt path. Saved bindings at 2, 3 and 7 overlap the indices
    /// newly registered windows 1–9 just took. Each stale terminal is
    /// recreated (adopt refuses, a fresh register follows), never adopted, and
    /// the new windows are untouched.
    @Test func coldStartCollisionRecreatesStaleTerminals() async throws {
        let socket = socketPath()

        // Before the reboot: terminals at indices 1...7; keep the bindings
        // saved for those at 2, 3 and 7.
        let before = makeBackend(socket: socket)
        var saved: [UUID: TmuxBinding] = [:]
        for i in 1...7 {
            let id = UUID()
            let binding = try register(before, id, "old-\(i)")
            if [2, 3, 7].contains(binding.windowIndex) { saved[id] = binding }
        }
        #expect(Set(saved.values.map(\.windowIndex)) == [2, 3, 7])
        // Reboot: the server and every window die.
        before.shutdown(killServer: true)

        // Cold start. Something brought the server back first, then nine new
        // windows registered and took indices 1–9 in order.
        let after = makeBackend(socket: socket)
        defer { after.shutdown() }
        var fresh: [UUID: TmuxBinding] = [:]
        for i in 1...9 {
            let id = UUID()
            fresh[id] = try register(after, id, "new-\(i)")
        }
        #expect(Set(fresh.values.map(\.windowIndex)) == Set(1...9))

        let ctrl = controller(socket: socket)
        var recreated: [UUID: TmuxBinding] = [:]
        for (id, binding) in saved {
            do {
                try after.adoptTerminal(id: id, binding: binding, trackReadiness: false)
                Issue.record("saved binding at index \(binding.windowIndex) was adopted")
            } catch let error as TmuxBackendError {
                guard case .windowMismatch = error else {
                    Issue.record("expected windowMismatch, got \(error)")
                    continue
                }
                // What `rehydrateTerminalSurface` does next: register fresh.
                recreated[id] = try register(after, id, "recreated")
            }
        }

        // Every new window is still there and still its owner's.
        let windows = try ctrl.listWindowIdentities()
        for (id, binding) in fresh {
            #expect(windows.contains(where: { $0.windowID == binding.windowID && $0.isOwned(by: id) }))
            #expect(after.isRegistered(id: id))
        }
        // Each stale terminal got its own new window, outside 1–9.
        #expect(recreated.count == 3)
        for (id, binding) in recreated {
            #expect(binding.windowIndex > 9)
            #expect(windows.contains(where: { $0.windowID == binding.windowID && $0.isOwned(by: id) }))
        }

        // And a send to a recreated terminal lands in its own window, not in
        // the new window that took its old index.
        let (staleID, oldBinding) = try #require(saved.first)
        let newBinding = try #require(recreated[staleID])
        let squatter = try #require(fresh.first(where: { $0.value.windowIndex == oldBinding.windowIndex }))
        let marker = "ROUTED-\(UUID().uuidString.prefix(8))"
        try after.sendText(id: staleID, text: marker)
        #expect(await paneContains(ctrl, windowID: try #require(newBinding.windowID), marker, within: 5))
        #expect(!(await paneContains(ctrl, windowID: try #require(squatter.value.windowID), marker, within: 1)))
    }
}
