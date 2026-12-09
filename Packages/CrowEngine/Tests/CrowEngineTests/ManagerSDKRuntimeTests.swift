import Foundation
import Testing
import CrowClaude
import CrowCore
import CrowPersistence
@testable import CrowEngine

/// crow#1634: Managers on the SDK runtime. A fake runtime stands in for the
/// runner supervisor and a fake record store for the event store, the
/// development root is a temp folder (`managerDevRoot`), and launch
/// preparation is recorded instead of run, so nothing here starts a runner,
/// opens tmux or writes the user's trust stores (ADR 0012). No test opens a
/// Manager terminal: a Claude Code Manager's terminal seeds folder trust.
@Suite("Managers on the SDK runtime (crow#1634)", .serialized)
@MainActor
struct ManagerSDKRuntimeTests {

    /// The event store's receipts and conversation, as a Manager reads them.
    final class FakeRecords: AgentRuntimeRecords, @unchecked Sendable {
        private let lock = NSLock()
        private var accepted: [String: String] = [:]
        private var conversations: [UUID: String] = [:]

        var receipts: [String: String] { lock.withLock { accepted } }
        func setConversation(_ session: UUID, _ text: String) { lock.withLock { conversations[session] = text } }

        func isAccepted(commandID: String) async -> Bool { lock.withLock { accepted[commandID] != nil } }
        func recordAccepted(commandID: String, type: String, sessionID: UUID) async throws {
            lock.withLock { accepted[commandID] = type }
        }
        func recentConversation(session: UUID, itemLimit: Int) async -> String? {
            lock.withLock { conversations[session] }
        }
    }

    struct Fixture {
        let service: SessionService
        let appState: AppState
        let store: JSONStore
        let runtime: FakeAgentRuntime
        let records: FakeRecords
        let devRoot: String
        let root: URL
        /// Terminals the service tried to open.
        let opened: Opened
        /// Launch preparations, recorded instead of run.
        let prepared: Prepared

        @MainActor func session(_ id: UUID) -> Session? { appState.sessions.first { $0.id == id } }
    }

    final class Opened { var ids: [UUID] = [] }
    final class Prepared { var calls: [(UUID, String)] = [] }

    private func fixture(
        enabled: Bool = true, byKind: [String: AgentRuntime] = ["manager": .sdk], withRuntime: Bool = true
    ) -> Fixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1634-\(UUID().uuidString)")
        let devRoot = root.appendingPathComponent("devroot").path
        try? FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        let appState = AppState()
        appState.managerAutoPermissionMode = true
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let runtime = FakeAgentRuntime()
        runtime.attachOnStart = true
        let records = FakeRecords()
        let opened = Opened()
        let prepared = Prepared()
        if withRuntime { service.agentRuntime = runtime }
        service.agentRecords = records
        service.managerDevRoot = { devRoot }
        // A path in the temp tree: no launch creates or retargets the live `crow` link.
        let crow = root.appendingPathComponent("bin/crow").path
        service.managerCrowBinary = { crow }
        service.managerLaunchPreparer = { session, cwd in prepared.calls.append((session.id, cwd)) }
        service.terminalRegistrar = { registration in
            opened.ids.append(registration.id)
            return nil
        }
        let settings = SDKRuntimeSettings(enabled: enabled, byKind: byKind)
        service.manager.sdkSettings = { settings }
        service.manager.sdkTiming = ManagerSDKTiming(
            attachWait: 1, poll: .milliseconds(1), launchWait: 5, holdRetry: .zero)
        return Fixture(
            service: service, appState: appState, store: store, runtime: runtime, records: records,
            devRoot: devRoot, root: root, opened: opened, prepared: prepared)
    }

    private func cleanUp(_ f: Fixture) { try? FileManager.default.removeItem(at: f.root) }

    private func seedMessageID(_ id: UUID) -> UUID {
        AgentRuntimeRecoveryPolicy.messageUUID(for: ManagerSessionController.seedCommandID(id))
    }

    // MARK: - Which runtime a new Manager gets

    @Test func aNewManagerTakesTheManagerRuntimeForClaudeCodeOnly() {
        let f = fixture()
        defer { cleanUp(f) }
        #expect(f.service.manager.newManagerRuntime(agentKind: .claudeCode) == .sdk)
        #expect(f.service.manager.newManagerRuntime(agentKind: .codex) == .terminal)
        #expect(f.service.manager.newManagerRuntime(agentKind: .codex, requested: .sdk) == .terminal)
        #expect(f.service.manager.newManagerRuntime(agentKind: .claudeCode, requested: .terminal) == .terminal)

        let off = fixture(enabled: false)
        defer { cleanUp(off) }
        #expect(off.service.manager.newManagerRuntime(agentKind: .claudeCode) == .terminal)

        let workOnly = fixture(byKind: ["work": .sdk])
        defer { cleanUp(workOnly) }
        #expect(workOnly.service.manager.newManagerRuntime(agentKind: .claudeCode) == .terminal)
        #expect(workOnly.service.manager.newManagerRuntime(agentKind: .claudeCode, requested: .sdk) == .sdk)

        // No supervisor in this process: nothing could start a runner.
        let none = fixture(withRuntime: false)
        defer { cleanUp(none) }
        #expect(none.service.manager.newManagerRuntime(agentKind: .claudeCode, requested: .sdk) == .terminal)
    }

    // MARK: - Startup

    @Test func anSDKManagerStartsItsRunnerAndGetsNoTerminal() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let id = f.service.createManagerSession(name: "triage", cwd: f.devRoot, agentKind: .claudeCode)
        let outcome = await f.service.awaitManagerLaunch(sessionID: id)

        #expect(outcome == .running(seeded: nil))
        #expect(f.runtime.starts == [id])
        // No tmux: no terminal row, no window registered.
        #expect(f.appState.terminals(for: id).isEmpty)
        #expect(f.opened.ids.isEmpty)
        let session = try #require(f.session(id))
        #expect(session.agentRuntime == .sdk)
        #expect(session.resumeByID, "every later terminal launch resumes it by id")
        #expect(f.store.data.sessions.first { $0.id == id }?.agentRuntime == .sdk)
        #expect(f.store.data.terminals.filter { $0.sessionID == id }.isEmpty)
    }

    @Test func anExplicitTerminalRuntimeStillOpensATerminalRow() {
        // Control for the test above, with an agent that seeds no folder
        // trust: the terminal path is unchanged.
        let f = fixture()
        defer { cleanUp(f) }
        let id = f.service.createManagerSession(
            name: "terminal one", cwd: f.devRoot, agentKind: .cursor, runtime: .terminal)
        #expect(f.session(id)?.agentRuntime == .terminal)
        #expect(f.runtime.starts.isEmpty)
        #expect(f.appState.terminals(for: id).count == 1)
    }

    @Test func aNewPrimaryManagerOnTheSDKStartsItsRunnerWithoutATerminal() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        f.service.ensureManagerSession(devRoot: f.devRoot)
        let id = AppState.managerSessionID
        _ = await f.service.awaitManagerLaunch(sessionID: id)

        let primary = try #require(f.session(id))
        #expect(primary.agentRuntime == .sdk)
        #expect(f.appState.terminals(for: id).isEmpty)
        #expect(f.opened.ids.isEmpty)
        #expect(f.runtime.starts == [id])
        #expect(f.appState.managerProcessExited == false)
    }

    @Test func crowdStartStartsEverySDKManagerOnce() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        var extra = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk)
        extra.harnessConversationID = "conv-extra"
        var done = Session(name: "Manager 3", status: .completed, kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk)
        done.harnessConversationID = "conv-done"
        f.appState.sessions = [extra, done]

        f.service.ensureManagerSession(devRoot: f.devRoot)
        f.service.ensureManagerSession(devRoot: f.devRoot)  // a second pass starts nothing twice
        _ = await f.service.awaitManagerLaunch(sessionID: AppState.managerSessionID)
        _ = await f.service.awaitManagerLaunch(sessionID: extra.id)

        #expect(f.runtime.starts.count == 2)
        #expect(Set(f.runtime.starts) == [AppState.managerSessionID, extra.id])
        #expect(!f.runtime.starts.contains(done.id))
    }

    // MARK: - Folders, permission mode

    @Test func onlyAnExtraManagerGetsTheDevelopmentRootAsAnExtraFolder() throws {
        let f = fixture()
        defer { cleanUp(f) }
        let extra = f.service.createManagerSession(name: "extra", cwd: f.devRoot, agentKind: .claudeCode)
        f.service.ensureManagerSession(devRoot: f.devRoot)

        #expect(f.service.agentRuntimeAdditionalDirectories(sessionID: extra) == [f.devRoot])
        #expect(f.service.agentRuntimeAdditionalDirectories(sessionID: AppState.managerSessionID) == [])

        // Each runs where its terminal would: the primary at the development
        // root, an extra in its own identity folder.
        #expect(f.service.prepareAgentRuntimeLaunch(sessionID: AppState.managerSessionID) == f.devRoot)
        let folder = try #require(f.service.prepareAgentRuntimeLaunch(sessionID: extra))
        #expect(folder == ManagerIdentity.directory(devRoot: f.devRoot, sessionID: extra))
        #expect(FileManager.default.fileExists(atPath: folder))
        #expect(f.prepared.calls.map(\.1) == [f.devRoot, folder])

        // A work session never gets one.
        let work = Session(name: "work", kind: .work, agentKind: .claudeCode, agentRuntime: .sdk)
        f.appState.sessions.append(work)
        #expect(f.service.agentRuntimeAdditionalDirectories(sessionID: work.id) == [])
    }

    @Test func aManagerStartsInAutoModeOrDefaultNeverBypass() {
        for coder in [false, true] {
            #expect(AgentRuntimePermissionMode.initial(
                for: .manager, coderViewAutoPermissionMode: coder, managerAutoPermissionMode: true) == "auto")
            #expect(AgentRuntimePermissionMode.initial(
                for: .manager, coderViewAutoPermissionMode: coder, managerAutoPermissionMode: false) == "default")
        }
        #expect(!AgentRuntimePermissionMode.all.contains("bypassPermissions"))
        // A work session's mode is unchanged by the Manager setting.
        #expect(AgentRuntimePermissionMode.initial(
            for: .work, coderViewAutoPermissionMode: false, managerAutoPermissionMode: true) == "plan")
    }

    // MARK: - Seeding

    @Test func theBriefIsTheFirstMessageAndSeededComesFromItsReceipt() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let id = f.service.createManagerSession(
            name: "explore", cwd: f.devRoot, agentKind: .claudeCode, initialPrompt: "Explore the flaky test.")
        let outcome = await f.service.awaitManagerLaunch(sessionID: id)

        #expect(outcome == .running(seeded: true))
        let sent = try #require(f.runtime.sent.only)
        #expect(sent.session == id)
        #expect(sent.text == "Explore the flaky test.")
        #expect(sent.mode == .queue)
        #expect(sent.commandID == seedMessageID(id))
        #expect(f.records.receipts[ManagerSessionController.seedCommandID(id)] == "seed")
        #expect(await f.service.sdkManagerSeeded(sessionID: id) == true)
    }

    @Test func aRelaunchNeverSendsTheBriefTwice() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let id = f.service.createManagerSession(
            name: "explore", cwd: f.devRoot, agentKind: .claudeCode, initialPrompt: "Explore it.")
        _ = await f.service.awaitManagerLaunch(sessionID: id)
        // The same launch again (a retry): the receipt says it was taken.
        let again = await f.service.manager.launchSDKManager(id, brief: "Explore it.").value
        #expect(again == .running(seeded: true))
        #expect(f.runtime.sent.count == 1)
        #expect(f.runtime.starts == [id, id])
    }

    @Test func aBriefTheRunnerRefusesIsNotSeeded() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        f.runtime.sendError = AgentRuntimeError.runnerFailed("the sidecar is stopping")
        let id = f.service.createManagerSession(
            name: "explore", cwd: f.devRoot, agentKind: .claudeCode, initialPrompt: "Explore it.")
        let outcome = await f.service.awaitManagerLaunch(sessionID: id)

        #expect(outcome == .running(seeded: false))
        #expect(f.records.receipts.isEmpty)
        #expect(await f.service.sdkManagerSeeded(sessionID: id) == false)
        // The warning points at the session view and `crow send`, not a pane.
        let warning = ManagerSDKLaunchOutcome.unseededWarning(outcome, sessionID: id)
        #expect(warning.contains("session view"))
        #expect(warning.contains("crow send --session \(id.uuidString)"))
        #expect(!warning.lowercased().contains("terminal"))
    }

    @Test func aRunnerThatNeverAttachesIsNotSeeded() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        f.runtime.attachOnStart = false
        let id = UUID()
        f.runtime.detach(id, state: .starting)
        var session = Session(id: id, name: "slow", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk)
        session.resumeByID = true
        f.appState.sessions.append(session)
        let outcome = await f.service.manager.launchSDKManager(id, brief: "Hello").value
        #expect(outcome == .running(seeded: false))
        #expect(f.runtime.sent.isEmpty)
    }

    @Test func aRunnerThatFailsToStartLeavesTheManagerOnTheSDKAndSaysWhy() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        f.runtime.startError = AgentRuntimeError.unavailable("The runner didn't answer in time.")
        let id = f.service.createManagerSession(
            name: "explore", cwd: f.devRoot, agentKind: .claudeCode, initialPrompt: "Explore it.")
        let outcome = await f.service.awaitManagerLaunch(sessionID: id)
        guard case .failed(let why) = outcome else {
            Issue.record("expected .failed, got \(String(describing: outcome))")
            return
        }
        #expect(why.contains("didn't answer"))
        #expect(f.session(id)?.agentRuntime == .sdk)
        #expect(f.opened.ids.isEmpty)
        #expect(await f.service.sdkManagerSeeded(sessionID: id) == false)
    }

    // MARK: - Restart and exit

    @Test func restartManagerStopsTheRunnerAndStartsItAgainWithoutATerminal() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        f.service.ensureManagerSession(devRoot: f.devRoot)
        let id = AppState.managerSessionID
        _ = await f.service.awaitManagerLaunch(sessionID: id)

        f.service.restartManager(devRoot: f.devRoot)
        #expect(f.appState.managerProcessExited == false)
        for _ in 0..<200 where f.runtime.starts.count < 2 { await Task.yield() }
        _ = await f.service.awaitManagerLaunch(sessionID: id)

        #expect(f.runtime.stops.map(\.session) == [id])
        #expect(f.runtime.starts == [id, id], "the new runner resumes the same conversation by id")
        #expect(f.appState.terminals(for: id).isEmpty)
        #expect(f.opened.ids.isEmpty)
    }

    @Test func theExitedFlagFollowsThePrimarysRunner() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        f.service.ensureManagerSession(devRoot: f.devRoot)
        let id = AppState.managerSessionID
        _ = await f.service.awaitManagerLaunch(sessionID: id)
        #expect(f.appState.managerProcessExited == false)

        f.runtime.detach(id, state: .stopped)
        await f.service.agentRunnerStatusChanged(sessionID: id)
        #expect(f.appState.managerProcessExited == true)

        // A launch in flight is not an exit.
        f.runtime.attachOnStart = false
        let launch = f.service.manager.launchSDKManager(id, brief: nil)
        #expect(f.appState.managerProcessExited == false)
        await f.service.agentRunnerStatusChanged(sessionID: id)
        #expect(f.appState.managerProcessExited == false)
        _ = await launch.value

        f.runtime.attach(id)
        await f.service.agentRunnerStatusChanged(sessionID: id)
        #expect(f.appState.managerProcessExited == false)
    }

    // MARK: - Input

    @Test func crowInputReachesTheManagerAsAQueuedTurnWithACommandID() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        f.service.ensureManagerSession(devRoot: f.devRoot)
        let id = AppState.managerSessionID
        _ = await f.service.awaitManagerLaunch(sessionID: id)

        let commandID = UUID()
        let receipt = try await f.service.deliverToSDKManager(
            sessionID: id, text: "/crow-workspace https://github.com/o/r/issues/1\n",
            origin: .workOnIssue, commandID: commandID)
        #expect(receipt.route == "sdk")
        #expect(receipt.mode == .queue)
        #expect(receipt.commandID == commandID)
        let sent = try #require(f.runtime.sent.last)
        #expect(sent.session == id)
        #expect(sent.mode == .queue)
        #expect(sent.commandID == commandID)
        #expect(sent.text.hasPrefix("/crow-workspace https://github.com/o/r/issues/1"))
        #expect(f.opened.ids.isEmpty)
    }

    @Test func aStoppedRunnerIsStartedBeforeTheInputGoesIn() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let id = f.service.createManagerSession(name: "idle", cwd: f.devRoot, agentKind: .claudeCode)
        _ = await f.service.awaitManagerLaunch(sessionID: id)
        f.runtime.detach(id, state: .stopped)

        _ = try await f.service.deliverToSDKManager(sessionID: id, text: "Talk about todo 3", origin: .scratch)
        #expect(f.runtime.starts == [id, id])
        #expect(f.runtime.sent.map(\.text) == ["Talk about todo 3"])
    }

    @Test func anOpenApprovalRefusesTheInputInsteadOfAnsweringIt() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let id = f.service.createManagerSession(name: "busy", cwd: f.devRoot, agentKind: .claudeCode)
        _ = await f.service.awaitManagerLaunch(sessionID: id)
        f.runtime.attach(id, turn: "running", pending: ["request:claude:toolu_1"])

        await #expect(throws: AgentInputError.self) {
            try await f.service.deliverToSDKManager(sessionID: id, text: "/crow-workspace x", origin: .autoDispatch)
        }
        #expect(f.runtime.sent.isEmpty)
        #expect(f.runtime.responded.isEmpty)
    }

    @Test func aTerminalManagerHasNoRuntimeRoute() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let session = Session(name: "term", kind: .manager, agentKind: .claudeCode, agentRuntime: .terminal)
        f.appState.sessions.append(session)
        await #expect(throws: AgentInputError.self) {
            try await f.service.deliverToSDKManager(sessionID: session.id, text: "hi", origin: .scratch)
        }
        #expect(f.service.isSDKManager(session.id) == false)
    }

    // MARK: - Terminal-only behaviour stays off

    @Test func flippingBackResumesTheConversationByID() throws {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let f = fixture()
        defer { cleanUp(f) }
        var session = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk)
        session.harnessConversationID = "11111111-2222-3333-4444-555555555555"
        session.resumeByID = true
        f.appState.sessions.append(session)
        let cwd = try #require(f.service.managerRuntimeCwd(session))
        let command = f.service.manager.managerCommand(for: session, cwd: cwd, devRoot: f.devRoot)
        #expect(command.contains("--resume '11111111-2222-3333-4444-555555555555'"), "\(command)")
        #expect(!command.contains("--continue"))
        #expect(command.contains("--add-dir='\(f.devRoot)'"))
        // Auto mode, as ADR 0004 keeps it; never bypass.
        #expect(command.contains("--permission-mode auto"))
        #expect(!command.contains("dangerously"))
    }

    @Test func renamingAnSDKManagerTypesNothing() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let id = f.service.createManagerSession(name: "triage", cwd: f.devRoot, agentKind: .claudeCode)
        _ = await f.service.awaitManagerLaunch(sessionID: id)
        #expect(f.service.renameSession(sessionID: id, name: "triage-2"))
        #expect(f.session(id)?.name == "triage-2")
        // `/rename` is a TUI command: never sent as a message to the runner.
        #expect(f.runtime.sent.isEmpty)
    }

    // MARK: - Handoff

    @Test func aHandoffBriefCarriesTheSDKConversation() {
        let items: [AgentRuntimeItem] = [
            AgentRuntimeItem(itemID: "u1", turnID: "t", kind: .userMessage, status: .completed, text: "Start #12"),
            AgentRuntimeItem(itemID: "t1", turnID: "t", kind: .toolCall, status: .completed, toolName: "Bash"),
            AgentRuntimeItem(
                itemID: "a1", turnID: "t", kind: .assistantMessage, status: .completed, text: "Session created."),
            AgentRuntimeItem(itemID: "r1", turnID: "t", kind: .reasoning, status: .completed, text: "thinking"),
        ]
        #expect(ManagerSDKConversation.lines(items) == "Operator: Start #12\nTool: Bash\nAgent: Session created.")
        #expect(ManagerSDKConversation.lines([]) == nil)
    }
}

private extension Array {
    /// The sole element, or nil when there are zero or several.
    var only: Element? { count == 1 ? first : nil }
}
