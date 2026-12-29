import Foundation
import Testing
import CrowClaude
import CrowCodex
import CrowCore
import CrowOpenCode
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
        func hasTurn(session: UUID, messageID: UUID) async throws -> Bool { false }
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
    final class Problems { var texts: [String] = [] }

    /// `ready: false` is crowd before its supervisor has reattached the
    /// runners a previous crowd left (`markSDKRuntimeReady`).
    private func fixture(
        enabled: Bool = true, byKind: [String: AgentRuntime] = ["manager": .sdk], withRuntime: Bool = true,
        ready: Bool = true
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
            attachWait: 1, poll: .milliseconds(1), launchWait: 5, holdRetry: .zero, startRetry: .zero)
        if ready { service.markSDKRuntimeReady() }
        return Fixture(
            service: service, appState: appState, store: store, runtime: runtime, records: records,
            devRoot: devRoot, root: root, opened: opened, prepared: prepared)
    }

    private func cleanUp(_ f: Fixture) { try? FileManager.default.removeItem(at: f.root) }

    private func seedMessageID(_ id: UUID) -> UUID {
        AgentRuntimeRecoveryPolicy.messageUUID(for: ManagerSessionController.seedCommandID(id))
    }

    // MARK: - Which runtime a new Manager gets

    /// crow#1820: the parent crowd resolved is stored on the new Manager, in
    /// memory and in the store, and a Manager made with none has none.
    @Test func aNewManagerRecordsTheParentItWasGiven() {
        let f = fixture()
        defer { cleanUp(f) }
        let parent = UUID()
        let child = f.service.createManagerSession(
            name: "child", cwd: f.devRoot, agentKind: .claudeCode, parentSessionID: parent)
        #expect(f.session(child)?.parentSessionID == parent)
        #expect(f.store.data.sessions.first { $0.id == child }?.parentSessionID == parent)
        let plain = f.service.createManagerSession(name: "plain", cwd: f.devRoot, agentKind: .claudeCode)
        #expect(f.session(plain)?.parentSessionID == nil)
    }

    /// A host check whose Node, Claude Code and runner pass; `codex` as given.
    private static func codexHost(
        codex: AgentRuntimeComponentStatus = AgentRuntimeComponentStatus(found: true, version: "0.171.0", ok: true)
    ) -> AgentRuntimeStatus {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        return AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "codex"]),
            node: ok, claude: ok, codex: codex)
    }

    @Test func aNewManagerTakesTheManagerRuntimeForClaudeCodeAndCodex() {
        let f = fixture()
        defer { cleanUp(f) }
        #expect(f.service.manager.newManagerRuntime(agentKind: .claudeCode) == .sdk)
        // Codex (crow#1875) only once the host check says it starts here.
        #expect(f.service.manager.newManagerRuntime(agentKind: .codex) == .terminal)
        f.service.sdkHostStatus = { Self.codexHost() }
        #expect(f.service.manager.newManagerRuntime(agentKind: .codex) == .sdk)
        #expect(f.service.manager.newManagerRuntime(agentKind: .codex, requested: .sdk) == .sdk)
        #expect(f.service.manager.newManagerRuntime(agentKind: .codex, requested: .terminal) == .terminal)
        let tooOld = AgentRuntimeHost.checkCodex(path: "/opt/codex", output: "codex-cli 0.166.0\n")
        f.service.sdkHostStatus = { Self.codexHost(codex: tooOld) }
        #expect(f.service.manager.newManagerRuntime(agentKind: .codex) == .terminal)
        #expect(f.service.manager.newManagerRuntime(agentKind: .claudeCode) == .sdk, "Claude Code isn't held back")
        // An agent the SDK doesn't run: a terminal, even asked for the SDK.
        #expect(f.service.manager.newManagerRuntime(agentKind: .cursor, requested: .sdk) == .terminal)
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

    final class Checks: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func bump() { lock.withLock { n += 1 } }
    }

    /// crow#1875 review round 5: the creation every other default caller uses
    /// (Explore and Ticket on a to-do, a `crow:auto` Manager, a failed
    /// dispatch's Manager) waits the same way, and only where it decides.
    @Test func aManagerOnTheDefaultRuntimeWaitsForTheFirstHostCheck() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let checks = Checks()
        let ready = Self.codexHost()
        f.service.sdkHostCheck = { checks.bump(); return ready }

        f.appState.agentsByKind = [SessionKind.manager.rawValue: .claudeCode]
        let claude = await f.service.createManagerSessionOnTheDefaultRuntime(
            name: "explore", cwd: f.devRoot, initialPrompt: "Explore it.")
        #expect(f.session(claude)?.agentRuntime == .sdk && checks.count == 0, "Claude Code never waits")

        f.appState.agentsByKind = [SessionKind.manager.rawValue: .codex]
        let codex = await f.service.createManagerSessionOnTheDefaultRuntime(
            name: "auto-dispatch", cwd: f.devRoot, initialPrompt: "Work on it.")
        #expect(f.session(codex)?.agentKind == .codex && f.session(codex)?.agentRuntime == .sdk)
        #expect(checks.count == 1)
        _ = await f.service.awaitManagerLaunch(sessionID: claude)
        _ = await f.service.awaitManagerLaunch(sessionID: codex)
    }

    /// crow#1875 review round 3: a Codex Manager made by default before
    /// crowd's first host check has answered waits for that check. Otherwise
    /// "not checked yet" would read as "can't start", and the Manager would get
    /// a terminal in place of the SDK its default names, which only a
    /// `set-runtime` by hand would change (crow#1874). It waits only where the
    /// answer decides something: Claude Code, a terminal default and an
    /// existing primary never wait.
    @Test func aCodexManagerMadeBeforeTheFirstHostCheckWaitsForIt() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let checks = Checks()
        let ready = Self.codexHost()
        // crowd's first check, still running: `sdkHostStatus` has no answer.
        f.service.sdkHostCheck = { checks.bump(); return ready }
        f.appState.agentsByKind = [SessionKind.manager.rawValue: .codex]

        #expect(await f.service.sdkHostForNewManager(agentKind: .claudeCode) == nil)
        #expect(checks.count == 0, "Claude Code isn't held back, so it never waits")

        // `create-manager` with no `--runtime`.
        let host = try #require(await f.service.sdkHostForNewManager(agentKind: .codex))
        #expect(checks.count == 1)
        let extra = f.service.createManagerSession(name: "codex", cwd: f.devRoot, sdkHost: host)
        #expect(f.session(extra)?.agentKind == .codex && f.session(extra)?.agentRuntime == .sdk)

        // The primary, as crowd's first board-poll tick makes it.
        let primaryHost = await f.service.sdkHostForNewPrimaryManager()
        #expect(primaryHost != nil && checks.count == 2)
        f.service.ensureManagerSession(devRoot: f.devRoot, sdkHost: primaryHost)
        let primary = try #require(f.session(AppState.managerSessionID))
        #expect(primary.agentKind == .codex && primary.agentRuntime == .sdk)
        _ = await f.service.awaitManagerLaunch(sessionID: AppState.managerSessionID)
        _ = await f.service.awaitManagerLaunch(sessionID: extra)
        #expect(f.appState.terminals(for: AppState.managerSessionID).isEmpty)
        // Once the primary exists, a crowd restart never waits.
        #expect(await f.service.sdkHostForNewPrimaryManager() == nil && checks.count == 2)

        // A terminal default never waits either.
        let terminalDefault = fixture(byKind: ["manager": .terminal])
        defer { cleanUp(terminalDefault) }
        terminalDefault.service.sdkHostCheck = { checks.bump(); return ready }
        #expect(await terminalDefault.service.sdkHostForNewManager(agentKind: .codex) == nil)
        #expect(checks.count == 2)

        // A first check that says Codex can't start keeps it in a terminal.
        let tooOld = AgentRuntimeHost.checkCodex(path: "/opt/codex", output: "codex-cli 0.166.0\n")
        let old = fixture()
        defer { cleanUp(old) }
        let oldCheck = Self.codexHost(codex: tooOld)
        old.service.sdkHostCheck = { oldCheck }
        let oldHost = try #require(await old.service.sdkHostForNewManager(agentKind: .codex))
        #expect(old.service.manager.newManagerRuntime(agentKind: .codex, host: oldHost) == .terminal)
        #expect(old.service.manager.sdkSettings().heldBackDefaultReason(kind: .manager, agent: .codex, host: oldHost)?
            .contains("so it gets a terminal") == true)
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

    @Test func crowdStartLeavesAParkedManagerParkedUntilItsNextInput() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        var parked = Session(name: "triage", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk)
        parked.harnessConversationID = "conv-parked"
        parked.agentParkedAt = Date(timeIntervalSince1970: 1_000)
        f.appState.sessions = [parked]

        f.service.ensureManagerSession(devRoot: f.devRoot)
        _ = await f.service.awaitManagerLaunch(sessionID: AppState.managerSessionID)
        #expect(f.runtime.starts == [AppState.managerSessionID], "the parked Manager's runner stays stopped")

        _ = try await f.service.deliverToSDKManager(sessionID: parked.id, text: "next item", origin: .scratch)
        #expect(f.runtime.starts.last == parked.id)
        #expect(f.runtime.sent.map(\.text) == ["next item"])
    }

    @Test func nothingStartsBeforeCrowdHasReattachedThePreviousRunners() async throws {
        let f = fixture(ready: false)
        defer { cleanUp(f) }
        var extra = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk)
        extra.harnessConversationID = "conv-extra"
        f.appState.sessions = [extra]

        f.service.ensureManagerSession(devRoot: f.devRoot)
        let created = f.service.createManagerSession(name: "new", cwd: f.devRoot, agentKind: .claudeCode)
        for _ in 0..<50 { await Task.yield() }
        #expect(f.runtime.starts.isEmpty, "a start now could miss a runner the previous crowd left")
        // Input waits for the reattach too, and says so (a held dispatch retries).
        await #expect(throws: AgentInputError.self) {
            try await f.service.deliverToSDKManager(sessionID: extra.id, text: "hi", origin: .scratch)
        }
        #expect(f.runtime.starts.isEmpty)

        f.service.markSDKRuntimeReady()
        for id in [AppState.managerSessionID, extra.id, created] {
            _ = await f.service.awaitManagerLaunch(sessionID: id)
            #expect(f.runtime.runnerInfo(session: id).state == .running)
        }
        #expect(f.runtime.starts.count == 3, "each once: \(f.runtime.starts)")
        #expect(Set(f.runtime.starts) == [AppState.managerSessionID, extra.id, created])
        #expect(f.opened.ids.isEmpty)
    }

    @Test func withTheFlagOffNothingStartsAndTheManagerIsLeftToTheReconciler() async throws {
        let f = fixture(enabled: false, ready: false)
        defer { cleanUp(f) }
        let extra = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk)
        f.appState.sessions = [extra]

        f.service.markSDKRuntimeReady()
        #expect(f.runtime.starts.isEmpty)
        // A launch the supervisor refuses for the flag changes nothing either:
        // the flag-off reconciler moves it at its next idle moment.
        f.runtime.startError = AgentRuntimeError.refused("The SDK runtime is off.")
        let outcome = await f.service.manager.launchSDKManager(extra.id, brief: nil).value
        #expect(outcome == .failed("The SDK runtime is off."))
        #expect(f.runtime.starts == [extra.id], "never retried")
        #expect(f.session(extra.id)?.agentRuntime == .sdk)
        #expect(f.opened.ids.isEmpty)
    }

    @Test func aRefusalThatClearsIsTriedAgainAndTheManagerStaysOnTheSDK() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        f.runtime.startError = AgentRuntimeError.refused(
            "The session's previous runner is still stopping. Try again in a moment.")
        f.runtime.startErrorCount = 1
        let id = f.service.createManagerSession(name: "triage", cwd: f.devRoot, agentKind: .claudeCode)

        #expect(await f.service.awaitManagerLaunch(sessionID: id) == .running(seeded: nil))
        #expect(f.runtime.starts == [id, id])
        #expect(f.session(id)?.agentRuntime == .sdk)
        #expect(f.opened.ids.isEmpty)
    }

    @Test func aRefusalThatOutlastsTheTriesWhileARunnerMayRunIsReportedNotMoved() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let problems = Problems()
        f.service.onRuntimeSwitchProblem = { _, text in problems.texts.append(text) }
        f.runtime.attachOnStart = false
        f.runtime.startError = AgentRuntimeError.refused(
            "The session's previous runner is still stopping. Try again in a moment.")
        let id = UUID()
        f.runtime.detach(id, state: .stopping)
        f.appState.sessions.append(Session(id: id, name: "slow", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk))

        let outcome = await f.service.manager.launchSDKManager(id, brief: nil).value
        guard case .failed(let why) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(why.contains("crow set-runtime --session \(id.uuidString) terminal"))
        #expect(f.runtime.starts.count == 3, "tried startAttempts times")
        #expect(f.session(id)?.agentRuntime == .sdk, "a terminal on its conversation would be a second agent")
        #expect(f.opened.ids.isEmpty)
        #expect(problems.texts == [why])
    }

    /// The whole policy, without opening a terminal (ADR 0012).
    @Test func whatARefusedStartLeadsTo() {
        let f = fixture()
        defer { cleanUp(f) }
        let id = UUID()
        f.appState.sessions.append(Session(id: id, name: "m", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk))
        let manager = f.service.manager
        let attempts = manager.sdkTiming.startAttempts
        let idx = try! #require(f.appState.sessions.firstIndex { $0.id == id })

        #expect(manager.refusedStart(id, attempt: 1, runtime: f.runtime) == .retry)
        #expect(manager.refusedStart(id, attempt: attempts - 1, runtime: f.runtime) == .retry)
        // Outlasted the tries: with no runner of its own left, a terminal keeps it usable.
        #expect(manager.refusedStart(id, attempt: attempts, runtime: f.runtime) == .moveToTerminal)
        for state in [AgentRunnerState.starting, .running, .stopping, .reconnecting, .replacing] {
            f.runtime.detach(id, state: state)
            #expect(manager.refusedStart(id, attempt: attempts, runtime: f.runtime) == .report, "\(state)")
        }
        // Not an SDK Manager to start any more: nothing to do.
        f.appState.sessions[idx].status = .completed
        #expect(manager.refusedStart(id, attempt: 1, runtime: f.runtime) == .giveUp)
        f.appState.sessions[idx].status = .active
        f.appState.sessions[idx].agentRuntime = .terminal
        #expect(manager.refusedStart(id, attempt: 1, runtime: f.runtime) == .giveUp)
        #expect(manager.refusedStart(UUID(), attempt: 1, runtime: f.runtime) == .giveUp)

        let off = fixture(enabled: false)
        defer { cleanUp(off) }
        off.appState.sessions.append(Session(id: id, name: "m", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk))
        #expect(off.service.manager.refusedStart(id, attempt: 1, runtime: off.runtime) == .giveUp)
    }

    // MARK: - OpenCode Managers (crow#2039)

    private func addOpenCodeManager(
        _ f: Fixture, conversation: String?, id: UUID = UUID(), crashStopped: Bool = false
    ) -> UUID {
        var session = Session(id: id, name: "open", kind: .manager, agentKind: .openCode, agentRuntime: .sdk)
        session.harnessConversationID = conversation
        if crashStopped { session.agentCrashStoppedAt = Date(timeIntervalSince1970: 1_000) }
        f.appState.sessions.append(session)
        return id
    }

    @Test func aNewOpenCodeManagerTakesTheManagerRuntimeWhereTheHostStartsIt() {
        let f = fixture()
        defer { cleanUp(f) }
        #expect(f.service.manager.newManagerRuntime(agentKind: .openCode) == .terminal, "not checked yet")
        let ok = AgentRuntimeComponentStatus(found: true, version: "2.6.7", ok: true)
        func host(_ opencode: AgentRuntimeComponentStatus) -> AgentRuntimeStatus {
            AgentRuntimeStatus(
                bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "opencode"]),
                node: ok, claude: ok, opencode: opencode)
        }
        f.service.sdkHostStatus = { host(ok) }
        #expect(f.service.manager.newManagerRuntime(agentKind: .openCode) == .sdk)
        let old = AgentRuntimeHost.checkOpencode(path: "/opt/opencode", output: "1.1.29\n")
        f.service.sdkHostStatus = { host(old) }
        #expect(f.service.manager.newManagerRuntime(agentKind: .openCode) == .terminal)
    }

    /// A start that stays refused leaves an OpenCode Manager with a
    /// conversation on the SDK, stopped: no terminal could resume it. One
    /// without a conversation goes to a terminal like any other.
    @Test func aRefusedOpenCodeManagerKeepsItsConversation() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let problems = Problems()
        f.service.onRuntimeSwitchProblem = { _, text in problems.texts.append(text) }
        f.runtime.startError = AgentRuntimeError.refused("OpenCode didn't answer.")
        let kept = addOpenCodeManager(f, conversation: "ses_1")
        let outcome = await f.service.manager.launchSDKManager(kept, brief: nil).value
        guard case .failed(let why) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(why.contains("OpenCode didn't answer.") && why.contains("Send it a message to try again."))
        #expect(!why.contains("set-runtime"), "which refuses an OpenCode session")
        #expect(problems.texts == [why])
        #expect(f.runtime.starts.count == f.service.manager.sdkTiming.startAttempts)
        #expect(f.session(kept)?.agentRuntime == .sdk && f.session(kept)?.harnessConversationID == "ses_1")
        #expect(f.opened.ids.isEmpty)

        let fresh = addOpenCodeManager(f, conversation: nil)
        #expect(f.service.manager.refusedStart(
            fresh, attempt: f.service.manager.sdkTiming.startAttempts, runtime: f.runtime) == .moveToTerminal)
        // While a runner may still be up, neither moves.
        f.runtime.detach(kept, state: .stopping)
        #expect(f.service.manager.refusedStart(
            kept, attempt: f.service.manager.sdkTiming.startAttempts, runtime: f.runtime) == .report)
    }

    /// The crash limit stopped it and it stayed on the SDK: a crowd start
    /// doesn't start it again, and the primary shows as exited. Crow's own
    /// lines and jobs don't start it either; the operator's message does.
    @Test func aCrashStoppedManagerWaitsForTheOperator() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let id = addOpenCodeManager(
            f, conversation: "ses_1", id: AppState.managerSessionID, crashStopped: true)
        f.service.manager.startSDKManagers()
        for _ in 0..<50 { await Task.yield() }
        #expect(f.runtime.starts.isEmpty)
        #expect(f.appState.managerProcessExited)

        for origin in [AgentInputOrigin.scratch, .scheduledJob] {
            let error = await #expect(throws: AgentInputError.self, "\(origin)") {
                _ = try await f.service.deliverToSDKManager(sessionID: id, text: "Talk about todo 3", origin: origin)
            }
            #expect(error?.localizedDescription.contains("kept failing") == true)
        }
        #expect(f.runtime.starts.isEmpty && f.runtime.sent.isEmpty)

        _ = try await f.service.deliverToSDKManager(sessionID: id, text: "go on", origin: .operatorSend)
        #expect(f.runtime.starts == [id])
        #expect(f.runtime.sent.map(\.text) == ["go on"])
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

    /// crow#1875: an extra Codex Manager runs in its identity folder too, so
    /// its runner gets the development root as a writable root of its
    /// sandbox (the supervisor's `writable_roots`); a terminal Codex Manager
    /// gets no `--add-dir`, which Codex doesn't take.
    /// crow#1875 review: a refused start offers `crow set-runtime` only to a
    /// Manager `set-runtime` can move: Claude Code's, and Codex's since
    /// crow#1874.
    @Test func aRefusedStartOffersTheTerminalOnlyWhereTheManagerCanMove() {
        let id = UUID()
        for agent in [AgentKind.claudeCode, .codex] {
            let text = ManagerSessionController.refusedStartText(id, why: "busy", agent: agent)
            #expect(text.contains("crow set-runtime --session \(id.uuidString) terminal"), "\(agent)")
        }
        let cursor = ManagerSessionController.refusedStartText(id, why: "busy", agent: .cursor)
        #expect(!cursor.contains("set-runtime") && !cursor.contains("terminal."))
        #expect(cursor.hasSuffix("Send it a message to try again."))
    }

    /// A Codex Manager the SDK won't start moves to its terminal (crow#1874),
    /// and when a terminal Codex can't resume its thread (archived here) the
    /// notice says that terminal doesn't continue the conversation, rather
    /// than that it resumes it. Codex's rollouts are read through test ports,
    /// never `~/.codex` (ADR 0012).
    @Test func aCodexManagerMovedToItsTerminalHearsWhenItsANewConversation() async throws {
        for archived in [false, true] {
            let f = fixture(withRuntime: false)
            defer { cleanUp(f) }
            let problems = Problems()
            f.service.onRuntimeSwitchProblem = { _, text in problems.texts.append(text) }
            var session = Session(name: "codex", kind: .manager, agentKind: .codex, agentRuntime: .sdk)
            session.harnessConversationID = "thread-1"
            f.appState.sessions.append(session)
            let folder = try #require(f.service.managerRunnerCwd(session))
            let meta = CodexRolloutMeta(
                id: "thread-1", cwd: folder, modelProvider: "openai", isSubagent: false, createdAt: nil)
            f.service.runtimeSwitch.ports.transcriptExists = { _, _, _ in !archived }
            f.service.runtimeSwitch.ports.codexRollout = { _ in archived ? nil : meta }
            f.service.runtimeSwitch.ports.codexArchivedRollout = { _ in archived ? meta : nil }
            f.service.runtimeSwitch.ports.codexProvider = { _, _ in "openai" }

            let outcome = await f.service.manager.launchSDKManager(session.id, brief: nil).value
            #expect(outcome == .movedToTerminal("This Crow process doesn't run the SDK runtime."))
            #expect(f.session(session.id)?.agentRuntime == .terminal)
            #expect(f.opened.ids.count == 1, "it keeps a terminal")
            let text = try #require(problems.texts.first)
            if archived {
                #expect(text == "The SDK runtime didn't start for this Manager (This Crow process doesn't run the SDK "
                    + "runtime.), so it runs in a terminal again, but a terminal Codex can't resume its conversation "
                    + "thread-1 (Codex has archived it), so the agent in its terminal doesn't continue that "
                    + "conversation.")
            } else {
                #expect(text.contains("resuming its conversation"))
            }
        }
    }

    @Test func anExtraCodexManagerGetsTheDevelopmentRootAsAWritableRoot() throws {
        let f = fixture()
        defer { cleanUp(f) }
        // Made directly: which agents the shared registry holds depends on
        // the tests that ran before.
        let codex = Session(name: "codex", kind: .manager, agentKind: .codex, agentRuntime: .sdk)
        f.appState.sessions.append(codex)
        let extra = codex.id
        let folder = try #require(f.service.prepareAgentRuntimeLaunch(sessionID: extra))
        #expect(folder == ManagerIdentity.directory(devRoot: f.devRoot, sessionID: extra))
        #expect(f.service.agentRuntimeAdditionalDirectories(sessionID: extra) == [f.devRoot])
        let session = try #require(f.session(extra))
        #expect(ManagerIdentity.additionalDirectory(for: session, cwd: folder, devRoot: f.devRoot) == nil)
        #expect(ManagerIdentity.extraManagerRoot(for: session, cwd: folder, devRoot: f.devRoot) == f.devRoot)
        // An extra Manager with a folder of its own gets none.
        #expect(ManagerIdentity.extraManagerRoot(for: session, cwd: f.root.path, devRoot: f.devRoot) == nil)
    }

    /// crow#2039: an extra OpenCode Manager gets the development root too, and
    /// Crow's terminal plugin, which would report its state a second time, is
    /// removed from its folder. The user's own plugins stay.
    @Test func anExtraOpencodeManagerGetsTheDevelopmentRootAndLosesCrowsTerminalPlugin() throws {
        AgentRegistry.shared.register(OpenCodeAgent())
        let f = fixture()
        defer { cleanUp(f) }
        let manager = Session(name: "opencode", kind: .manager, agentKind: .openCode, agentRuntime: .sdk)
        f.appState.sessions.append(manager)
        let folder = ManagerIdentity.directory(devRoot: f.devRoot, sessionID: manager.id)
        let plugins = "\(folder)/.opencode/plugins"
        try FileManager.default.createDirectory(atPath: plugins, withIntermediateDirectories: true)
        try OpenCodeHookConfigWriter().writeHookConfig(
            worktreePath: folder, sessionID: manager.id, crowPath: "/opt/crow/bin/crow")
        #expect(FileManager.default.fileExists(atPath: "\(plugins)/crow-hooks.js"))
        try "export default {}".write(toFile: "\(plugins)/mine.js", atomically: true, encoding: .utf8)

        #expect(f.service.prepareAgentRuntimeLaunch(sessionID: manager.id) == folder)
        #expect(!FileManager.default.fileExists(atPath: "\(plugins)/crow-hooks.js"))
        #expect(FileManager.default.fileExists(atPath: "\(plugins)/mine.js"))
        #expect(f.service.agentRuntimeAdditionalDirectories(sessionID: manager.id) == [f.devRoot])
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

    @Test func aRunnerThatWontStopIsReportedAndNotRestarted() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let problems = Problems()
        f.service.onRuntimeSwitchProblem = { _, text in problems.texts.append(text) }
        f.service.ensureManagerSession(devRoot: f.devRoot)
        let id = AppState.managerSessionID
        _ = await f.service.awaitManagerLaunch(sessionID: id)

        f.runtime.stopError = AgentRuntimeError.unavailable("The runner didn't answer in time.")
        f.service.restartManager(devRoot: f.devRoot)
        for _ in 0..<200 where problems.texts.isEmpty { await Task.yield() }

        #expect(f.runtime.stops.map(\.session) == [id])
        #expect(f.runtime.starts == [id], "no second runner while the first may still run")
        #expect(problems.texts.only?.contains("wasn't restarted") == true)
        #expect(f.session(id)?.agentRuntime == .sdk)
        #expect(f.appState.managerProcessExited == false, "its runner still runs")
        #expect(f.service.manager.sdkLaunching.isEmpty)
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
            sessionID: id, text: "Talk about todo 1\n",
            origin: .scratch, commandID: commandID)
        #expect(receipt.route == "sdk")
        #expect(receipt.mode == .queue)
        #expect(receipt.commandID == commandID)
        let sent = try #require(f.runtime.sent.last)
        #expect(sent.session == id)
        #expect(sent.mode == .queue)
        #expect(sent.commandID == commandID)
        #expect(sent.text.hasPrefix("Talk about todo 1"))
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

    /// crow#1685: only the operator's own message (`crow send`, the SDK
    /// view) brings a completed session's agent back. Crow's lines to a
    /// Manager don't, as before completed SDK sessions could start.
    @Test func aCompletedManagersStoppedRunnerIsntStartedForCrowsLines() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let id = f.service.createManagerSession(name: "done", cwd: f.devRoot, agentKind: .claudeCode)
        _ = await f.service.awaitManagerLaunch(sessionID: id)
        if let i = f.appState.sessions.firstIndex(where: { $0.id == id }) { f.appState.sessions[i].status = .completed }
        f.runtime.detach(id, state: .stopped)

        for origin in [AgentInputOrigin.scratch, .scheduledJob] {
            do {
                _ = try await f.service.deliverToSDKManager(sessionID: id, text: "Talk about todo 3", origin: origin)
                Issue.record("expected a refusal for \(origin)")
            } catch {
                #expect(error.localizedDescription.contains("is completed"))
                #expect(error.localizedDescription.contains("crow send"))
            }
        }
        #expect(f.runtime.starts == [id], "only its first launch")
        #expect(f.runtime.sent.isEmpty)

        // Its runner still up: the line goes to it.
        f.runtime.attach(id)
        _ = try await f.service.deliverToSDKManager(sessionID: id, text: "Talk about todo 3", origin: .scratch)
        #expect(f.runtime.sent.map(\.text) == ["Talk about todo 3"])
    }

    @Test func anOpenApprovalRefusesTheInputInsteadOfAnsweringIt() async throws {
        let f = fixture()
        defer { cleanUp(f) }
        let id = f.service.createManagerSession(name: "busy", cwd: f.devRoot, agentKind: .claudeCode)
        _ = await f.service.awaitManagerLaunch(sessionID: id)
        f.runtime.attach(id, turn: "running", pending: ["request:claude:toolu_1"])

        await #expect(throws: AgentInputError.self) {
            try await f.service.deliverToSDKManager(sessionID: id, text: "Talk about todo 3", origin: .scratch)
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

    @Test func flippingBackKeepsTheModeTheManagerRanInNeverBypass() throws {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let f = fixture()
        defer { cleanUp(f) }
        var session = Session(name: "Manager 2", kind: .manager, agentKind: .claudeCode, agentRuntime: .terminal)
        session.harnessConversationID = "11111111-2222-3333-4444-555555555555"
        session.resumeByID = true
        session.agentPermissionMode = "plan"
        f.appState.sessions.append(session)
        let cwd = try #require(f.service.managerRuntimeCwd(session))
        func command(_ s: Session) -> String { f.service.manager.managerCommand(for: s, cwd: cwd, devRoot: f.devRoot) }

        // The mode the operator picked in the SDK view, as a work session keeps it (crow#1624).
        #expect(command(session).contains("--permission-mode plan"))
        #expect(!command(session).contains("--permission-mode auto"))
        // Never bypassed permissions: anything off the list is the Manager auto setting.
        session.agentPermissionMode = "bypassPermissions"
        #expect(command(session).contains("--permission-mode auto"))
        #expect(!command(session).contains("bypass"))
        // A Manager that never left its terminal has no stored mode to keep.
        session.agentPermissionMode = "plan"
        session.resumeByID = false
        #expect(command(session).contains("--permission-mode auto"))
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
