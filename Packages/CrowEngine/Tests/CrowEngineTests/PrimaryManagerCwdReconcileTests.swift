import Foundation
import Testing
import CrowAntigravity
import CrowClaude
import CrowCodex
import CrowCore
import CrowCursor
import CrowGrok
import CrowMuse
import CrowOpenCode
import CrowPersistence
import CrowTerminal
@testable import CrowEngine

/// crow#1348: the primary Manager kept the folder its terminal was first saved
/// in. A `crowd` without a configured development root (its process CWD: the
/// crow checkout the desktop app spawns it from, or wherever it ran before the
/// setup wizard) saved the Manager there, and every later boot rebuilt it
/// there, where the `/crow-*` skills don't exist.
///
/// These tests boot the way `crowd`'s first poll tick does: a fresh
/// `AppState` seeded verbatim from the store (`CrowDaemon.reseed`), then
/// `takeOverTerminalSurfaces`, whose refresh moves the primary
/// (`relocateManagerCwd`), and `ensureManagerSession`. `managerDevRoot` is
/// what `crowd` sets it to: its configured root, or nil on the process-CWD
/// fallback. No tmux backend is configured in this process, so the takeover
/// opens no window. Launch writes are recorded instead of run, and window kills
/// and the pre-tag window migration are recorded instead of sent, so nothing
/// reaches tmux, the user's trust stores or the live Manager gateway (ADR 0012).
@MainActor
@Suite("Primary Manager cwd reconciled with the dev root (crow#1348)", .serialized)
struct PrimaryManagerCwdReconcileTests {
    @MainActor
    final class Recorder {
        var prepared: [(sessionID: UUID, cwd: String)] = []
        var killed: [UUID] = []
        var registered: [TerminalRegistration] = []
        /// The CROW-1565 migration's candidates, on a warm rebuild.
        var migrated: [TmuxLegacyCandidate] = []
        /// Migrations and kills, in the order they ran.
        var events: [String] = []
    }

    struct Tree {
        let root: URL
        let storeDir: URL
        let devRoot: String
        /// Where an unconfigured `crowd` saved the primary: its process CWD.
        let elsewhere: String
    }

    struct Boot {
        let service: SessionService
        let appState: AppState
        let store: JSONStore
        let recorder: Recorder
        /// The primary's terminals as the store held them before this boot.
        let before: [SessionTerminal]

        /// Whether this boot moved the primary's agent pane: its cwd changed.
        @MainActor var moved: Bool {
            primaryTerminals.contains { t in before.contains { $0.id == t.id && $0.cwd != t.cwd } }
        }

        @MainActor var primaryTerminals: [SessionTerminal] {
            appState.terminals(for: AppState.managerSessionID)
        }
        @MainActor func stored(_ id: UUID) -> SessionTerminal? {
            store.data.terminals.first { $0.id == id }
        }
    }

    private static let conversation = "0b4c5a8b-1348-4c2e-9d1a-5f0e6a7b8c9d"

    private func tree() -> Tree {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1348-\(UUID().uuidString)")
        let devRoot = root.appendingPathComponent("devroot").path
        let elsewhere = root.appendingPathComponent("crow-checkout").path
        for dir in [devRoot, elsewhere] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        return Tree(root: root, storeDir: root.appendingPathComponent("store"), devRoot: devRoot, elsewhere: elsewhere)
    }

    private func cleanUp(_ t: Tree) {
        TmuxBackend.shared.stopManagerExitMonitor()
        try? FileManager.default.removeItem(at: t.root)
    }

    private func primarySession(agent: AgentKind = .claudeCode) -> Session {
        Session(
            id: AppState.managerSessionID, name: "Manager", kind: .manager, agentKind: agent,
            harnessConversationID: Self.conversation)
    }

    /// The primary's agent pane as a previous `crowd` saved it, with the
    /// window binding it left behind.
    private func savedPane(cwd: String) -> SessionTerminal {
        var pane = SessionTerminal(
            sessionID: AppState.managerSessionID, name: "Manager", cwd: cwd,
            command: "claude --resume '\(Self.conversation)' --rc --name 'Manager'")
        pane.tmuxBinding = TmuxBinding(
            socketPath: "/tmp/crow-1348-test.sock", sessionName: "crow-cockpit", windowIndex: 1, windowID: "@7")
        return pane
    }

    /// One `crowd` start against `t`'s store, as its first poll tick runs it.
    /// `configured` is `DaemonOptions.devRootConfigured`: `crowd` sets
    /// `managerDevRoot` to `devRoot` when it is true and to nil when it isn't
    /// (`CrowDaemon.run`). `liveWindows` is how many windows the kill finds per
    /// terminal: 1 for a warm restart, 0 cold. No cockpit is live in this
    /// process, so the takeover rebuilds cold; `warm` rebuilds as the takeover
    /// does when the cockpit survived (`rebuildAllSurfaces(forceRegister: false)`),
    /// which runs the CROW-1565 migration.
    private func boot(
        _ t: Tree, devRoot: String, configured: Bool, managerKind: AgentKind? = nil, liveWindows: Int = 0,
        warm: Bool = false
    ) -> Boot {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        AgentRegistry.shared.register(OpenCodeAgent())
        AgentRegistry.shared.register(GrokAgent())
        let store = JSONStore(directory: t.storeDir)
        let appState = AppState()
        appState.remoteControlEnabled = true
        if let managerKind { appState.agentsByKind[SessionKind.manager.rawValue] = managerKind }
        let data = store.data
        let before = data.terminals.filter { $0.sessionID == AppState.managerSessionID }
        appState.sessions = data.sessions
        for session in data.sessions {
            appState.terminals[session.id] = data.terminals.filter { $0.sessionID == session.id }
        }
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let recorder = Recorder()
        service.managerDevRoot = { configured ? devRoot : nil }
        let crow = t.root.appendingPathComponent("bin/crow").path
        service.managerCrowBinary = { crow }
        service.managerLaunchPreparer = { session, cwd in recorder.prepared.append((session.id, cwd)) }
        service.ownedWindowKiller = { terminal in
            recorder.killed.append(terminal.id)
            recorder.events.append("kill \(terminal.id)")
            return liveWindows
        }
        service.legacyWindowMigrator = { candidates in
            recorder.migrated += candidates
            recorder.events.append("migrate")
        }
        service.terminalRegistrar = { registration in
            recorder.registered.append(registration)
            return nil
        }

        if warm {
            service.rebuildAllSurfaces(forceRegister: false)
        } else {
            service.takeOverTerminalSurfaces()
        }
        service.ensureManagerSession(devRoot: devRoot)
        return Boot(service: service, appState: appState, store: store, recorder: recorder, before: before)
    }

    // MARK: - Configured: the primary moves to the development root

    @Test func aConfiguredBootMovesTheSavedPrimaryToTheDevRoot() throws {
        let t = tree()
        defer { cleanUp(t) }
        let pane = savedPane(cwd: t.elsewhere)
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession()]
            data.terminals = [pane]
        }

        let b = boot(t, devRoot: t.devRoot, configured: true)

        #expect(b.moved)
        // Exactly one primary Manager terminal, the same row, now at the root.
        #expect(b.primaryTerminals.count == 1)
        let terminal = try #require(b.primaryTerminals.first)
        #expect(terminal.id == pane.id)
        #expect(terminal.cwd == t.devRoot)
        // No binding: the takeover opens a new window instead of adopting the
        // one running in the old folder, which was killed first.
        #expect(terminal.tmuxBinding == nil)
        #expect(b.recorder.killed == [pane.id])
        // Persisted, so the next boot finds it already at the root.
        #expect(b.stored(pane.id)?.cwd == t.devRoot)
        #expect(b.stored(pane.id)?.tmuxBinding == nil)
        // Hooks, folder trust and gateway env go to the root, never the old folder.
        #expect(b.recorder.prepared.map(\.cwd) == [t.devRoot])
        // ensureManagerSession created no second terminal.
        #expect(b.recorder.registered.isEmpty)
        // The relaunch resumes the same conversation by id.
        #expect(terminal.command?.contains("--resume '\(Self.conversation)'") == true)
        #expect(b.store.data.sessions.first { $0.id == AppState.managerSessionID }?.harnessConversationID
            == Self.conversation)
    }

    @Test func theNextBootFindsItAtTheRootAndChangesNothing() throws {
        let t = tree()
        defer { cleanUp(t) }
        let pane = savedPane(cwd: t.elsewhere)
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession()]
            data.terminals = [pane]
        }
        _ = boot(t, devRoot: t.devRoot, configured: true)

        let second = boot(t, devRoot: t.devRoot, configured: true, liveWindows: 1)

        #expect(!second.moved)
        #expect(second.recorder.killed.isEmpty, "a Manager already at its root is never relaunched")
        #expect(second.primaryTerminals.map(\.cwd) == [t.devRoot])
    }

    @Test func aPrimaryAlreadyAtTheRootIsLeftAloneWhateverTheSpelling() throws {
        let t = tree()
        defer { cleanUp(t) }
        // A trailing slash and a `.` component name the same folder.
        let pane = savedPane(cwd: t.devRoot + "/./")
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession()]
            data.terminals = [pane]
        }

        let b = boot(t, devRoot: t.devRoot, configured: true, liveWindows: 1)

        #expect(!b.moved)
        #expect(b.recorder.killed.isEmpty)
        #expect(b.primaryTerminals.first?.cwd == pane.cwd)
        #expect(b.stored(pane.id)?.tmuxBinding == pane.tmuxBinding)
    }

    @Test func sameDirectoryIgnoresSpellingAndSymlinks() throws {
        let t = tree()
        defer { cleanUp(t) }
        let link = t.root.appendingPathComponent("devroot-link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: t.devRoot)

        #expect(ManagerSessionController.isSameDirectory(t.devRoot, t.devRoot + "/"))
        #expect(ManagerSessionController.isSameDirectory(t.devRoot, t.root.path + "/x/../devroot"))
        #expect(ManagerSessionController.isSameDirectory(link, t.devRoot))
        #expect(!ManagerSessionController.isSameDirectory(t.elsewhere, t.devRoot))
    }

    // MARK: - Not configured: nothing moves

    @Test func anUnconfiguredBootLeavesTheSavedCwdUnchanged() throws {
        let t = tree()
        defer { cleanUp(t) }
        let pane = savedPane(cwd: t.elsewhere)
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession()]
            data.terminals = [pane]
        }

        // crowd on its process CWD: moving the Manager there would only swap
        // one wrong folder for another.
        let b = boot(t, devRoot: t.devRoot, configured: false, liveWindows: 1)

        #expect(!b.moved)
        #expect(b.recorder.killed.isEmpty)
        #expect(b.primaryTerminals.map(\.cwd) == [t.elsewhere])
        #expect(b.stored(pane.id)?.cwd == t.elsewhere)
        #expect(b.stored(pane.id)?.tmuxBinding == pane.tmuxBinding)
    }

    @Test func aBlankDevRootIsNeverAPlaceToMoveTo() throws {
        let t = tree()
        defer { cleanUp(t) }
        let pane = savedPane(cwd: t.elsewhere)
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession()]
            data.terminals = [pane]
        }

        let b = boot(t, devRoot: "  ", configured: true, liveWindows: 1)

        #expect(!b.moved)
        #expect(b.recorder.killed.isEmpty)
        #expect(b.stored(pane.id)?.cwd == t.elsewhere)
    }

    // MARK: - The conversation: kept where the harness can follow

    /// Only a documented, folder-independent resume-by-id keeps a moved
    /// primary's conversation (crow#1348 review). Claude Code 2.1.223+ finds an
    /// id in any project. Grok `-c` and `muse resume` reopen the last session
    /// in the current folder, Antigravity ignores the id, and Codex, Cursor and
    /// OpenCode resume by id but are unverified from another folder.
    @Test func onlyClaudeCodeResumesAConversationFromAnyFolder() {
        #expect(ClaudeCodeAgent().resumesConversationFromAnyFolder)
        let others: [any CodingAgent] = [
            GrokAgent(), MuseAgent(), AntigravityAgent(), CursorAgent(), OpenCodeAgent(),
            OpenAICodexAgent(threadProviders: .init(recorded: { _ in "openai" }, configured: { "openai" })),
        ]
        for agent in others {
            #expect(!agent.resumesConversationFromAnyFolder, "\(agent.kind.rawValue)")
        }
    }

    /// Grok's `-c` continues the last session in the *current* folder. From
    /// the root that is someone else's session or none, never the Manager's,
    /// whose session is stored under the old folder. So a moved Grok primary
    /// starts a new conversation in the root on purpose. The old one stays in
    /// its history and on disk (crow#1348 review).
    @Test func aMovedGrokPrimaryStartsANewConversationInTheRoot() throws {
        let t = tree()
        defer { cleanUp(t) }
        var pane = savedPane(cwd: t.elsewhere)
        pane.command = "grok -c"
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession(agent: .grok)]
            data.terminals = [pane]
        }

        let b = boot(t, devRoot: t.devRoot, configured: true, managerKind: .grok, liveWindows: 1)

        #expect(b.moved)
        #expect(b.primaryTerminals.map(\.cwd) == [t.devRoot])
        let session = try #require(b.appState.sessions.first { $0.id == AppState.managerSessionID })
        #expect(session.agentKind == .grok)
        #expect(session.harnessConversationID == nil)
        #expect(session.agentConversations.map(\.id) == [Self.conversation], "the old one is still listed")
        let stored = try #require(b.store.data.sessions.first { $0.id == AppState.managerSessionID })
        #expect(stored.harnessConversationID == nil)
        #expect(stored.agentConversations.map(\.id) == [Self.conversation])
        // A bare launch: never `-c` in the root.
        let command = try #require(b.primaryTerminals.first?.command)
        #expect(command.contains("grok"))
        #expect(!command.hasSuffix(" -c"))
        #expect(b.recorder.killed == [pane.id])
    }

    @Test func aGrokPrimaryAlreadyAtTheRootKeepsItsConversation() throws {
        let t = tree()
        defer { cleanUp(t) }
        var pane = savedPane(cwd: t.devRoot)
        pane.command = "grok -c"
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession(agent: .grok)]
            data.terminals = [pane]
        }

        let b = boot(t, devRoot: t.devRoot, configured: true, managerKind: .grok, liveWindows: 1)

        #expect(!b.moved)
        #expect(b.store.data.sessions.first { $0.id == AppState.managerSessionID }?.harnessConversationID
            == Self.conversation)
        #expect(b.primaryTerminals.first?.command?.hasSuffix(" -c") == true)
    }

    // MARK: - What it leaves alone

    @Test func anExtraManagerInItsIdentityFolderIsNotTouched() throws {
        let t = tree()
        defer { cleanUp(t) }
        let extra = Session(name: "ios-keyboard-cursor", kind: .manager, agentKind: .claudeCode,
                            harnessConversationID: "ses-extra")
        let extraCwd = ManagerIdentity.directory(devRoot: t.devRoot, sessionID: extra.id)
        var extraPane = SessionTerminal(
            sessionID: extra.id, name: "ios-keyboard-cursor", cwd: extraCwd,
            command: "claude --resume 'ses-extra' --rc --name 'ios-keyboard-cursor'")
        extraPane.tmuxBinding = TmuxBinding(
            socketPath: "/tmp/crow-1348-test.sock", sessionName: "crow-cockpit", windowIndex: 2, windowID: "@8")
        let pane = savedPane(cwd: t.elsewhere)
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession(), extra]
            data.terminals = [pane, extraPane]
        }

        let b = boot(t, devRoot: t.devRoot, configured: true, liveWindows: 1)

        #expect(b.moved)
        #expect(b.recorder.killed == [pane.id], "only the primary's pane is relaunched")
        #expect(b.appState.terminals(for: extra.id).map(\.cwd) == [extraCwd])
        #expect(b.stored(extraPane.id)?.cwd == extraCwd)
        #expect(b.stored(extraPane.id)?.tmuxBinding == extraPane.tmuxBinding)
        #expect(b.primaryTerminals.map(\.cwd) == [t.devRoot])
    }

    @Test func thePrimarysShellTabsStayWhereTheyAre() throws {
        let t = tree()
        defer { cleanUp(t) }
        let pane = savedPane(cwd: t.elsewhere)
        var shell = SessionTerminal(sessionID: AppState.managerSessionID, name: "Shell", cwd: t.elsewhere)
        shell.tmuxBinding = TmuxBinding(
            socketPath: "/tmp/crow-1348-test.sock", sessionName: "crow-cockpit", windowIndex: 3, windowID: "@9")
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession()]
            data.terminals = [pane, shell]
        }

        let b = boot(t, devRoot: t.devRoot, configured: true, liveWindows: 1)

        #expect(b.moved)
        #expect(b.recorder.killed == [pane.id], "a Shell tab is the operator's, not the agent's")
        let byID = Dictionary(uniqueKeysWithValues: b.primaryTerminals.map { ($0.id, $0) })
        #expect(byID[pane.id]?.cwd == t.devRoot)
        #expect(byID[shell.id]?.cwd == t.elsewhere)
        #expect(b.stored(shell.id)?.tmuxBinding == shell.tmuxBinding)
        #expect(b.primaryTerminals.count == 2)
    }

    // MARK: - First run: the setup wizard sets the root after the Manager exists

    /// A new install: `crowd` starts before the setup wizard has written the
    /// dev-root pointer, so it runs on its process CWD, and its first tick
    /// creates the primary Manager there. The wizard then writes the pointer
    /// and re-execs `crowd` (`run-setup`). Before crow#1348 that configured
    /// boot rebuilt the Manager in the CWD again, on every new install.
    @Test func theFirstConfiguredBootAfterTheSetupWizardMovesTheManagerToTheRoot() throws {
        let t = tree()
        defer { cleanUp(t) }
        // OpenCode as the Manager agent: its launch seeds no global folder
        // trust, so the real first-boot terminal creation runs in the temp tree.
        let first = boot(t, devRoot: t.elsewhere, configured: false, managerKind: .openCode)

        #expect(!first.moved)
        #expect(first.recorder.registered.map(\.cwd) == [t.elsewhere], "the unconfigured boot saves the CWD")
        let created = try #require(first.store.data.terminals.first { $0.sessionID == AppState.managerSessionID })
        #expect(created.cwd == t.elsewhere)

        // `run-setup` wrote the pointer and re-exec'd: same store, configured root.
        let second = boot(t, devRoot: t.devRoot, configured: true, managerKind: .openCode)

        #expect(second.moved)
        #expect(second.primaryTerminals.map(\.id) == [created.id])
        #expect(second.primaryTerminals.map(\.cwd) == [t.devRoot])
        #expect(second.stored(created.id)?.cwd == t.devRoot)
        #expect(second.recorder.prepared.map(\.cwd) == [t.devRoot])
        #expect(second.recorder.registered.isEmpty)
    }

    // MARK: - Every rebuild entry point

    /// The move is part of the rebuild's refresh, so the app's `hydrateState`
    /// (and `restartTmuxServer`, which rebuilds the same way) get it too, not
    /// only `crowd`'s takeover (crow#1348 review).
    @Test func hydrateStateMovesTheSavedPrimaryToo() throws {
        let t = tree()
        defer { cleanUp(t) }
        let pane = savedPane(cwd: t.elsewhere)
        let store = JSONStore(directory: t.storeDir)
        store.mutate { data in
            data.sessions = [primarySession()]
            data.terminals = [pane]
        }
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let appState = AppState()
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let recorder = Recorder()
        service.managerDevRoot = { t.devRoot }
        service.managerLaunchPreparer = { session, cwd in recorder.prepared.append((session.id, cwd)) }
        service.ownedWindowKiller = { terminal in
            recorder.killed.append(terminal.id)
            return 0
        }
        service.legacyWindowMigrator = { recorder.migrated += $0 }

        service.hydrateState()

        #expect(appState.terminals(for: AppState.managerSessionID).map(\.cwd) == [t.devRoot])
        #expect(store.data.terminals.first { $0.id == pane.id }?.cwd == t.devRoot)
        #expect(store.data.terminals.first { $0.id == pane.id }?.tmuxBinding == nil)
        #expect(recorder.killed == [pane.id])
        #expect(recorder.prepared.map(\.cwd) == [t.devRoot])
    }

    /// A warm upgrade from a build before window tags (CROW-1539, in no
    /// release yet): the primary's old window has no owner tag, so a kill by
    /// tag alone would leave the old agent running beside the new window on
    /// the same conversation. The moved pane offers its old binding and folder
    /// to the CROW-1565 migration, which can prove and tag that window, and the
    /// kill runs after it (crow#1348 review).
    @Test func aMovedPrimarysPreTagWindowIsOfferedToTheMigrationBeforeTheKill() throws {
        let t = tree()
        defer { cleanUp(t) }
        var pane = savedPane(cwd: t.elsewhere)
        let preTag = TmuxBinding(socketPath: "/tmp/crow-1348-test.sock", sessionName: "crow-cockpit", windowIndex: 1)
        pane.tmuxBinding = preTag
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession()]
            data.terminals = [pane]
        }

        let b = boot(t, devRoot: t.devRoot, configured: true, liveWindows: 1, warm: true)

        #expect(b.moved)
        let candidate = try #require(b.recorder.migrated.first { $0.terminalID == pane.id })
        #expect(candidate.binding == preTag)
        #expect(candidate.startDirectories.contains(t.elsewhere), "its window started in the old folder")
        #expect(b.recorder.events == ["migrate", "kill \(pane.id)"])
        #expect(b.stored(pane.id)?.cwd == t.devRoot)
        #expect(b.stored(pane.id)?.tmuxBinding == nil)
    }

    @Test func aPrimaryThatDidntMoveOffersNothingExtraAndIsNotKilled() throws {
        let t = tree()
        defer { cleanUp(t) }
        var pane = savedPane(cwd: t.devRoot)
        let preTag = TmuxBinding(socketPath: "/tmp/crow-1348-test.sock", sessionName: "crow-cockpit", windowIndex: 1)
        pane.tmuxBinding = preTag
        JSONStore(directory: t.storeDir).mutate { data in
            data.sessions = [primarySession()]
            data.terminals = [pane]
        }

        let b = boot(t, devRoot: t.devRoot, configured: true, liveWindows: 1, warm: true)

        #expect(!b.moved)
        // Offered as before CROW-1565, to be adopted in place, never killed.
        #expect(b.recorder.migrated.map(\.terminalID) == [pane.id])
        #expect(b.recorder.migrated.first?.startDirectories == [t.devRoot])
        #expect(b.recorder.events == ["migrate"])
        #expect(b.stored(pane.id)?.tmuxBinding == preTag)
    }

    // MARK: - SDK primary Manager

    @Test func anSDKPrimaryRunsAtTheDevRootNotItsPanesFolder() throws {
        let t = tree()
        defer { cleanUp(t) }
        let store = JSONStore(directory: t.storeDir)
        let appState = AppState()
        var primary = primarySession()
        primary.agentRuntime = .sdk
        appState.sessions = [primary]
        // A pane still open from its terminal, saved in the wrong folder.
        appState.terminals[primary.id] = [savedPane(cwd: t.elsewhere)]
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let recorder = Recorder()
        service.managerLaunchPreparer = { session, cwd in recorder.prepared.append((session.id, cwd)) }

        service.managerDevRoot = { t.devRoot }
        #expect(service.managerRuntimeCwd(primary) == t.devRoot)
        #expect(service.prepareAgentRuntimeLaunch(sessionID: primary.id) == t.devRoot)
        #expect(recorder.prepared.map(\.cwd) == [t.devRoot])
        #expect(service.agentRuntimeAdditionalDirectories(sessionID: primary.id) == [])

        // No root configured: the pane's folder is all there is.
        service.managerDevRoot = { nil }
        #expect(service.managerRuntimeCwd(primary) == t.elsewhere)

        // With no pane, the root.
        service.managerDevRoot = { t.devRoot }
        appState.terminals[primary.id] = []
        #expect(service.managerRuntimeCwd(primary) == t.devRoot)
    }
}
