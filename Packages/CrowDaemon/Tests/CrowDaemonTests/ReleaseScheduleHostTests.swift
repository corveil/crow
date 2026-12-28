import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon
@testable import CrowEngine

/// What crowd does around ``ReleaseSchedule`` (crow#2021): which workspace a
/// session gets, how it is doing, and the older skill's jobs.
@Suite("ReleaseSchedule in crowd (crow#2021)")
@MainActor
struct ReleaseScheduleHostTests {
    let devRoot = FileManager.default.temporaryDirectory.appendingPathComponent("release-host-\(UUID().uuidString)").path
    let appState = AppState()
    let acme = WorkspaceInfo(name: "Acme"), other = WorkspaceInfo(name: "Other")

    /// An SDK runtime whose runners start, or don't, and take a prompt, or
    /// don't. None runs.
    private final class Runtime: AgentRuntimeControl, @unchecked Sendable {
        enum Fault { case none, noStart, noPrompt }
        private let lock = NSLock()
        private var _fault: Fault
        private var _starts: [UUID] = [], _prompts: [String] = []
        init(_ fault: Fault) { _fault = fault }
        var fault: Fault { get { lock.withLock { _fault } } set { lock.withLock { _fault = newValue } } }
        var starts: [UUID] { lock.withLock { _starts } }
        var prompts: [String] { lock.withLock { _prompts } }

        func start(session: UUID) async throws -> AgentRunnerInfo {
            lock.withLock { _starts.append(session) }
            if fault == .noStart { throw AgentRuntimeError.notRunning }
            return runnerInfo(session: session)
        }
        func send(
            session: UUID, content: [AgentRuntimeContentBlock], attachments: [AgentRuntimeAttachment], commandID: UUID,
            mode: AgentRuntimeSendMode
        ) async throws {
            if fault == .noPrompt { throw AgentRuntimeError.notRunning }
            let texts = content.compactMap { if case .text(let text) = $0 { text } else { nil } }
            lock.withLock { _prompts += texts }
        }
        func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws {}
        func interrupt(session: UUID, commandID: String) async throws {}
        func forceStop(session: UUID, commandID: String) async throws {}
        func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
            -> AgentOptionsReceipt { AgentOptionsReceipt(applied: .now) }
        func catalog(session: UUID) async throws -> AgentRuntimeCatalog { throw AgentRuntimeError.notRunning }
        func cachedCatalog(session: UUID) -> AgentRuntimeCatalog? { nil }
        func stop(session: UUID, reason: String) async throws {}
        func status(session: UUID) async -> AgentRunnerInfo { runnerInfo(session: session) }
        func runnerInfo(session: UUID) -> AgentRunnerInfo {
            starts.contains(session)
                ? AgentRunnerInfo(state: .running, runnerID: "runner-1", connected: true, turnState: "running", pendingRequests: []) : .stopped
        }
    }

    /// crowd's own way to start a Manager, on a temp folder: only the runtime
    /// is a stand-in. No runner, no tmux (ADR 0012).
    private func service(_ runtime: Runtime, store: JSONStore = .temporary()) throws -> SessionService {
        try save()
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let devRoot = devRoot
        service.managerDevRoot = { devRoot }
        service.managerCrowBinary = { devRoot + "/bin/crow" }
        service.managerLaunchPreparer = { _, _ in }
        service.terminalRegistrar = { _ in throw ReleaseError("No tmux here") }
        let settings = SDKRuntimeSettings(enabled: true, byKind: ["manager": .sdk])
        service.managerSDKSettings = { settings }
        service.agentRuntime = runtime
        service.markSDKRuntimeReady()
        return service
    }

    private func starting(_ service: SessionService) -> ReleaseScheduleHost {
        let clone = devRoot + "/Acme/api"
        return ReleaseScheduleHost(
            devRoot: devRoot, appState: appState, sessionService: service, waitsForAWS: { _ in false }, clone: { _ in clone })
    }

    private func start(_ prompt: String = "/crow-release later acme/api@v1") -> ReleaseSchedule.Start {
        .init(session: UUID(), workspace: acme.id, parent: nil, name: "later checks", prompt: prompt, releases: ["acme/api@v1"])
    }

    @Test func aManagerThatTookItsPromptStays() async throws {
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let runtime = Runtime(.none), one = start()
        try await starting(service(runtime)).io.start(one)
        #expect(appState.sessions.map(\.id) == [one.session] && appState.sessions.first?.workspaceID == acme.id)
        #expect(runtime.prompts.count == 1 && runtime.prompts.first?.contains(one.prompt) == true)
    }

    /// The runner didn't start, or is up and never took the prompt.
    @Test(arguments: [false, true])
    func aManagerWithoutItsPromptIsAFailedStartAndDoesntStay(runs: Bool) async throws {
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let runtime = Runtime(runs ? .noPrompt : .noStart), store = JSONStore.temporary(), one = start()
        let io = try starting(service(runtime, store: store)).io
        let error = await #expect(throws: ReleaseError.self) { try await io.start(one) }
        #expect(error?.description.contains(runs ? "didn't acknowledge its first prompt" : "didn't start") == true)
        #expect(runtime.starts == [one.session])
        #expect(appState.sessions.isEmpty && store.data.sessions.isEmpty)
        #expect(await io.state(one.session) == .gone)
    }

    /// The Manager is put in by hand: opening a Claude Code terminal would
    /// write to the live trust store.
    @Test func aManagerInATerminalNeedsItsPromptWrittenAndItsPane() async throws {
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let service = try service(Runtime(.none))
        let session = Session(name: "later checks", kind: .manager)
        appState.sessions = [session]
        let brief = TodoRPC.explorePromptPath(sessionID: session.id)
        defer { try? FileManager.default.removeItem(atPath: brief) }
        var pane = SessionTerminal(sessionID: session.id, name: "later checks", cwd: devRoot, command: "claude")
        func problem() async -> Bool { await service.managerSeedProblem(sessionID: session.id)?.contains("terminal never came up") == true }

        try "prompt".write(toFile: brief, atomically: true, encoding: .utf8)
        #expect(await problem())
        // tmux refused it: the row is there, and nothing runs in it.
        appState.terminals[session.id] = [pane]
        #expect(await problem())
        pane.tmuxBinding = TmuxBinding(socketPath: "/tmp/none.sock", sessionName: "s", windowIndex: 1)
        appState.terminals[session.id] = [pane]
        #expect(await service.managerSeedProblem(sessionID: session.id) == nil)
        try FileManager.default.removeItem(atPath: brief)
        #expect(await problem())
    }

    @Test func aPromptThatIsTooLongOpensNothing() async throws {
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let runtime = Runtime(.none)
        let io = try starting(service(runtime)).io
        let error = await #expect(throws: ReleaseError.self) {
            try await io.start(start(String(repeating: "x", count: ManagerCreation.maxPromptBytes + 1)))
        }
        #expect(error?.description.contains("limit") == true && runtime.starts.isEmpty && appState.sessions.isEmpty)
    }

    /// The whole way, over a day: a Manager is made, its launch fails, and none
    /// is left. After three tries Crow stops.
    @Test(arguments: [false, true])
    func launchesThatKeepFailingLeaveNoManagersAndEnd(runs: Bool) async throws {
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let runtime = Runtime(runs ? .noPrompt : .noStart)
        let io = try starting(service(runtime)).io
        let clock = Clock()
        let store = ReleaseStore(directory: URL(fileURLWithPath: devRoot + "/releases"))
        var due = ReleaseRecord(
            id: try ReleaseID("acme/api@v1"), commit: "a", createdAt: clock.now, since: "v0", sinceCommit: "b", changes: [])
        due.watch = ReleaseWatch(at: clock.now, state: .live, detail: "")
        due.watch?.tag = .init(commit: "a", seenAt: clock.now)
        due.watch?.ended = true
        due.live = ReleaseLive(at: clock.now, evidence: "", recipeVersion: 1)
        try store.transaction { try $0.save(due) }
        let releases = ReleaseRPC(
            store: store, planner: ReleasePlanner(io: .init(clone: { _ in nil }, git: { _, _ in "" }, gh: { _ in "" })),
            approving: { true }, now: { clock.now })
        let id = JSONValue.string("acme/api@v1")
        _ = try releases.note([
            "release": id, "kind": .string("test"), "name": .string("Read the log"), "result": .string("open"),
            "effects": .array([.string("none")]), "does": .string("Counts errors"),
        ])
        _ = try releases.note([
            "release": id, "kind": .string("later"), "name": .string("errors"), "result": .string("open"),
            "test": .string("Read the log"), "when": .string("deploy+1d"),
        ])
        func card() throws -> [String: JSONValue]? { try releases.get(["release": id])["release"]?.objectValue?["card"]?.objectValue }
        let offer = try #require(try card()?["approvals"]?.objectValue?["offers"]?.arrayValue?.compactMap(\.objectValue)
            .first { $0["kind"] == .string("reads") })
        _ = try await releases.approve(["release": id, "id": try #require(offer["id"]), "shown": try #require(offer["shown"])])
        let schedule = ReleaseSchedule(store: store, io: io, isOn: { true }, now: { clock.now }, log: { _ in })

        clock.now += 24 * 3600
        for _ in 0..<(24 * 6) {
            await schedule.tick()
            #expect(appState.sessions.isEmpty)
            clock.now += 600
        }
        #expect(runtime.starts.count == 3)
        let check = try card()?["later"]?.arrayValue?.first?.objectValue
        #expect(check?["state"] == .string("stuck") && check?["asks"]?.stringValue?.hasPrefix("Crow can't start a session") == true)

        // The operator says to try again, and now it works.
        runtime.fault = .none
        _ = try await releases.answerLater(["release": id, "id": .string("l1"), "answer": .string("again")])
        await schedule.tick()
        #expect(appState.sessions.count == 1 && runtime.prompts.first?.contains("/crow-release later acme/api@v1") == true)
        #expect(try card()?["later"]?.arrayValue?.first?.objectValue?["state"] == .string("running"))
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = Date(timeIntervalSince1970: 1_780_000_000)
        var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
    }

    private func host(clone: String? = nil, aws: UUID? = nil) -> ReleaseScheduleHost {
        ReleaseScheduleHost(devRoot: devRoot, appState: appState, sessionService: nil, waitsForAWS: { $0 == aws }, clone: { _ in clone })
    }

    private func record(session: UUID? = nil) throws -> ReleaseRecord {
        ReleaseRecord(
            id: try ReleaseID("acme/api@v1"), commit: "a", createdAt: Date(), since: "v0", sinceCommit: "b", changes: [],
            session: session?.uuidString)
    }

    private func save(_ change: (inout AppConfig) -> Void = { _ in }) throws {
        try FileManager.default.createDirectory(atPath: devRoot + "/.claude", withIntermediateDirectories: true)
        var config = AppConfig()
        config.workspaces = [acme, other]
        change(&config)
        try ConfigStore.saveConfig(config, devRoot: devRoot)
    }

    @Test func theWorkspaceIsTheSessionsThenTheClonesThenTheDefault() async throws {
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try save()
        let session = Session(name: "Release", kind: .manager, workspaceID: other.id)
        appState.sessions = [session]
        #expect(try await host(clone: devRoot + "/Acme/api").io.workspace(record(session: session.id)) == other.id)
        #expect(try await host(clone: devRoot + "/Acme/api").io.workspace(record(session: UUID())) == acme.id)
        await #expect(throws: ReleaseError.self) { _ = try await host().io.workspace(record()) }
        try save { $0.defaults.managerWorkspace = "Other" }
        #expect(try await host().io.workspace(record()) == other.id)
    }

    @Test func aSessionThatIsOverOrNeverWasIsGone() async throws {
        let live = Session(name: "a", kind: .manager), archived = Session(name: "b", status: .archived, kind: .manager)
        let completed = Session(name: "c", status: .completed, kind: .manager)
        appState.sessions = [live, archived, completed]
        let io = host().io
        for id in [UUID(), archived.id, completed.id] { #expect(await io.state(id) == .gone) }
        #expect(await io.state(live.id) == .idle)
        #expect(await host(aws: live.id).io.state(live.id) == .aws)
        #expect(await host(aws: archived.id).io.state(archived.id) == .gone)
    }

    @Test func withoutTmuxItSaysWhyNothingStarts() async throws {
        let start = ReleaseSchedule.Start(session: UUID(), workspace: acme.id, parent: nil, name: "x", prompt: "x", releases: [])
        let error = await #expect(throws: ReleaseError.self) { try await host().io.start(start) }
        #expect(error?.description.contains("tmux") == true)
    }

    @Test func aJobWithNothingLeftIsRemovedAndTheOthersStay() throws {
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        func job(_ name: String, _ prompt: String) -> JobConfig {
            JobConfig(name: name, workspace: "Acme", repo: "", prompts: [prompt], schedule: .interval(seconds: 86400), target: .newManager)
        }
        try save {
            $0.jobs = [
                job("api-v1 ops re-checks", "/crow-release-test api-v1 ops"), job("api-v2 ops re-checks", "/crow-release api-v2 ops"),
                job("Nightly", "Look at it"),
            ]
        }
        try FileManager.default.createDirectory(atPath: devRoot + "/.claude/release/api-v2", withIntermediateDirectories: true)
        let releases = ReleaseRPC(
            store: ReleaseStore(directory: URL(fileURLWithPath: devRoot + "/releases")),
            planner: ReleasePlanner(io: .init(clone: { _ in nil }, git: { _, _ in "" }, gh: { _ in "" })))
        for _ in 0..<2 { removeOldReleaseJobs(devRoot: devRoot, releases: releases) }
        #expect(ConfigStore.loadConfig(devRoot: devRoot)?.jobs.map(\.name) == ["api-v2 ops re-checks", "Nightly"])
    }
}
