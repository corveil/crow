import CrowCore
import CrowPersistence
import Foundation
import Testing
@testable import CrowEngine

/// Scheduled jobs that run in a Manager on the SDK runtime (crow#1980): the
/// prompts go in as turns, the run ends with its last one, a crowd restart
/// resumes it, and a job whose Manager is gone gets another. A fake runtime,
/// an in-memory event store and a temp development root, never live data (ADR
/// 0012).
@Suite("Manager jobs on the SDK runtime (crow#1980)", .serialized)
@MainActor
struct ManagerJobSDKTests {
    /// config.json's jobs, changed as crowd's callbacks change them.
    @MainActor
    final class Jobs {
        var all: [JobConfig] = []
        func job(_ id: UUID) -> JobConfig { all.first { $0.id == id }! }
        func change(_ body: (inout [JobConfig]) -> Bool) { _ = body(&all) }
    }

    /// Called after each of the runner's sleeps, with how many there were.
    @MainActor
    final class Sleeps {
        var count = 0
        var after: (Int) -> Void = { _ in }
        var typed: [String] = []
    }

    @MainActor
    final class Crowds {
        var all: [JobScheduler] = []
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        func next() -> Int64 { lock.withLock { value += 1; return value } }
    }

    @MainActor
    struct Fixture {
        let root: URL
        let devRoot: String
        let appState = AppState()
        let service: SessionService
        let runtime = FakeAgentRuntime()
        let store: AgentEventStore
        let jobs = Jobs()
        let sleeps = Sleeps()
        /// The schedulers of this test, kept as crowd keeps its own.
        let crowds = Crowds()
        private let seq = Counter()

        init(workspaces: [WorkspaceInfo] = [WorkspaceInfo(name: "Corveil")]) throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1980-\(UUID().uuidString)")
            let devRoot = root.appendingPathComponent("devroot").path
            self.devRoot = devRoot
            try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
            try ConfigStore.saveConfig(AppConfig(workspaces: workspaces), devRoot: devRoot)
            store = try AgentEventStore.inMemory()
            service = SessionService(
                store: JSONStore(directory: root.appendingPathComponent("store")), appState: appState,
                hostBridge: NoopHostBridge())
            runtime.attachOnStart = true
            service.agentRuntime = runtime
            service.agentRecords = store
            service.managerDevRoot = { devRoot }
            let crow = root.appendingPathComponent("bin/crow").path
            service.managerCrowBinary = { crow }
            service.managerLaunchPreparer = { _, _ in }
            service.terminalRegistrar = { _ in nil }
            service.manager.sdkSettings = { SDKRuntimeSettings(enabled: true, byKind: ["manager": .sdk]) }
            service.manager.sdkTiming = ManagerSDKTiming(
                attachWait: 1, poll: .milliseconds(1), launchWait: 5, holdRetry: .zero, startRetry: .zero)
            service.markSDKRuntimeReady()
            appState.runtimeStatusPublishing = true
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }

        /// A crowd: the scheduler wired as the daemon wires it. A second one
        /// over the same stores is that crowd restarted.
        func crowd(ready: Bool = true) -> JobScheduler {
            let sleeps = sleeps
            let appState = appState
            let jobs = jobs
            let devRoot = devRoot
            let io = ManagerJobIO(
                paneCommands: {
                    Dictionary(uniqueKeysWithValues: appState.terminals.values.flatMap { $0 }.map { ($0.id, "agent") })
                },
                send: { _, text in sleeps.typed.append(text) },
                sleep: { _ in
                    sleeps.count += 1
                    sleeps.after(sleeps.count)
                    try? await Task.sleep(nanoseconds: 1_000_000)
                },
                composer: { _ in .empty })
            let scheduler = JobScheduler(appState: appState, sessionService: service, managerIO: io)
            scheduler.sdkJobs = SDKJobRunner(
                appState: appState, runtime: runtime, store: store, complete: { _ in }, ready: ready, log: { _ in })
            scheduler.devRootProvider = { devRoot }
            scheduler.jobsProvider = { jobs.all }
            scheduler.onJobRun = { id, record, advances in
                jobs.change { all in
                    all.firstIndex { $0.id == id }.map { all[$0].recordRun(record, advancesSchedule: advances) } ?? false
                }
            }
            scheduler.onJobRunEnded = { id, startedAt, sessionID, end in
                jobs.change { all in
                    all.firstIndex { $0.id == id }.map {
                        all[$0].runs.end(startedAt: startedAt, sessionID: sessionID, end)
                    } ?? false
                }
            }
            scheduler.onManagerWorkspace = { id, name in
                jobs.change { JobConfig.noteManagerWorkspace(name, job: id, in: &$0) }
            }
            scheduler.onManagerReplaced = { gone, new, name in
                jobs.change { JobConfig.replaceManager(gone, with: new, workspace: name, in: &$0) }
            }
            crowds.all.append(scheduler)
            return scheduler
        }

        /// A Manager on the SDK, its runner connected.
        func manager(agent: AgentKind = .claudeCode) throws -> Session {
            let tag = try #require(ConfigStore.loadConfig(devRoot: devRoot)?.workspaces.first?.id)
            let session = Session(
                name: "brief", kind: .manager, agentKind: agent, agentRuntime: .sdk, workspaceID: tag)
            appState.sessions.append(session)
            runtime.attach(session.id)
            state(session.id, .idle)
            return session
        }

        /// What crowd publishes for a session's runner.
        func state(_ id: UUID, _ state: AgentReadinessState) {
            appState.hookState(for: id).runtimeStatus = RuntimeSessionStatus(
                runner: .live, activity: state == .idle ? .idle : .working, agentState: state)
        }

        func add(
            _ target: JobTarget, _ prompts: [String] = ["Say one"], name: String = "backlog brief",
            workspace: String = "", interval: Int = 300, runtime: AgentRuntime? = nil
        ) -> UUID {
            let job = JobConfig(
                name: name, workspace: workspace, repo: "", prompts: prompts, schedule: .interval(seconds: interval),
                target: target, createdAt: Date().addingTimeInterval(-600), agentRuntime: runtime)
            jobs.all.append(job)
            return job.id
        }

        /// The turn message `message` opened ends.
        func endTurn(
            _ session: UUID, message: UUID, _ status: AgentRunStatus = .completed, failure: AgentRuntimeFailure? = nil,
            codex: Bool = false
        ) async throws {
            let id = message.uuidString.lowercased()
            let turn = codex ? "turn:codex:native-\(seq.next())" : "turn:claude:\(id)"
            let item = codex ? "item:codex:user:\(id)" : nil
            for body: AgentRuntimeEventBody in [
                .turnStarted(AgentRuntimeTurnStarted(turnID: turn, status: .running, userItemID: item)),
                .turnCompleted(AgentRuntimeTurnCompleted(
                    turnID: turn, status: status, failure: failure,
                    usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10)),
            ] {
                let n = seq.next()
                _ = try await store.append(session: session, events: [AgentEventInput(
                    eventID: AgentEventInput.eventID(runnerID: "runner-1", runnerSeq: n), runnerID: "runner-1",
                    event: AgentRuntimeEvent(
                        sessionID: session, runnerSeq: n, at: AgentRuntimeRecoveryPolicy.timestamp(Date()), body: body))])
            }
        }

        /// The turn the `index`th message sent (from 0) opened ends.
        func endSent(
            _ index: Int, _ status: AgentRunStatus = .completed, failure: AgentRuntimeFailure? = nil, codex: Bool = false
        ) async throws {
            let sent = runtime.sent[index]
            try await endTurn(sent.session, message: sent.commandID, status, failure: failure, codex: codex)
        }

        var texts: [String] { runtime.sent.map(\.text) }
        var runFiles: Int {
            ((try? FileManager.default.contentsOfDirectory(
                atPath: root.appendingPathComponent("store/manager-job-runs").path)) ?? []).count
        }
    }

    private func fire(_ scheduler: JobScheduler) async {
        for task in scheduler.tick() { await task.value }
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<5000 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return condition()
    }

    // MARK: - Existing Managers

    @Test func eachPromptIsATurnAndTheRunEndsWithTheLastOne() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.manager(sessionID: manager.id), ["Say one", " ", "Say two"])
        let crowd = f.crowd()

        await fire(crowd)

        #expect(f.texts == ["Say one"])
        #expect(f.runtime.sent[0].mode == .queue, "it never joins the operator's turn")
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.sent])
        #expect(f.jobs.job(id).runs[0].running)
        #expect(f.jobs.job(id).lastRunAt != nil)
        #expect(f.jobs.job(id).workspace == "Corveil", "the run keeps its Manager's workspace on the job")
        #expect(f.runFiles == 1)
        #expect(crowd.managerJobs.isClaimed(manager.id))

        try await f.endSent(0)
        #expect(await eventually { f.texts == ["Say one", "Say two"] })
        #expect(f.jobs.job(id).runs[0].running, "the last turn hasn't ended")
        try await f.endSent(1)
        #expect(await eventually { !f.jobs.job(id).runs[0].running })

        let run = f.jobs.job(id).runs[0]
        #expect(f.jobs.job(id).runs.count == 1)
        #expect(run.outcome == .sent && run.finishedAt != nil && run.detail == nil)
        #expect(await eventually { f.runFiles == 0 && !crowd.managerJobs.isClaimed(manager.id) })
        #expect(f.sleeps.typed.isEmpty, "nothing was typed into a terminal")
        #expect(f.jobs.job(id).failing == nil)
    }

    /// crow#2039: an OpenCode Manager the crash limit stopped stays on the
    /// SDK. A job doesn't start it again; the run fails and says what does.
    @Test func aCrashStoppedManagerFailsTheRunAndIsntStarted() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager(agent: .openCode)
        f.runtime.detach(manager.id, state: .stopped)
        let index = try #require(f.appState.sessions.firstIndex { $0.id == manager.id })
        f.appState.sessions[index].agentCrashStoppedAt = Date()
        let id = f.add(.manager(sessionID: manager.id))
        await fire(f.crowd())
        #expect(f.runtime.starts.isEmpty && f.texts.isEmpty)
        let run = try #require(f.jobs.job(id).runs.first)
        #expect(run.outcome == .failed, "\(run)")
        #expect(run.detail?.contains("kept failing") == true, "\(run.detail ?? "nil")")
    }

    @Test func aManualRunReportsTheSDKAndNoTerminal() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.manager(sessionID: manager.id))
        let launch = try await f.crowd().runNowReporting(id)
        #expect(launch == JobLaunch(sessionID: manager.id, terminalID: nil, runtime: .sdk))
        #expect(f.jobs.job(id).runs.first?.manual == true)
    }

    /// Codex names its own turns: a prompt's is found by the message that
    /// opened it.
    @Test func aCodexManagersTurnsAreFoundByTheirMessage() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager(agent: .codex)
        let id = f.add(.manager(sessionID: manager.id), ["Say one", "Say two"])
        await fire(f.crowd())
        try await f.endSent(0, codex: true)
        #expect(await eventually { f.texts.count == 2 })
        try await f.endSent(1, codex: true)
        #expect(await eventually { f.jobs.job(id).runs[0].finishedAt != nil })
    }

    /// Crow parked its idle runner (crow#1818), or it stopped: the send starts it.
    @Test(arguments: [true, false])
    func aParkedOrStoppedManagersRunnerIsStarted(parked: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        f.runtime.detach(manager.id, state: .stopped)
        f.appState.hookState(for: manager.id).runtimeStatus = nil
        if parked { f.appState.sessions[0].agentParkedAt = Date() }
        let id = f.add(.manager(sessionID: manager.id))

        await fire(f.crowd())

        #expect(f.runtime.starts == [manager.id])
        #expect(f.texts == ["Say one"])
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.sent])
        #expect(f.jobs.job(id).runs[0].waitedSeconds == nil)
    }

    @Test func aRunnerThatWontStartFailsTheRun() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        f.runtime.detach(manager.id, state: .stopped)
        f.runtime.startError = AgentRuntimeError.refused("no Node here")
        let id = f.add(.manager(sessionID: manager.id))
        let crowd = f.crowd()

        await fire(crowd)

        #expect(f.texts.isEmpty)
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.failed])
        #expect(f.jobs.job(id).runs[0].detail?.contains("no Node here") == true)
        #expect(!crowd.managerJobs.isClaimed(manager.id))
        #expect(f.runFiles == 0)
    }

    @Test func aBusyManagerIsWaitedForThenSent() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        f.state(manager.id, .working)
        f.sleeps.after = { if $0 == 2 { f.state(manager.id, .idle) } }
        let id = f.add(.manager(sessionID: manager.id))

        await fire(f.crowd())

        #expect(f.texts == ["Say one"])
        #expect(f.jobs.job(id).runs[0].outcome == .sent)
        #expect(f.jobs.job(id).runs[0].waitedSeconds == 30)
    }

    @Test(arguments: [AgentReadinessState.working, .waitingPermission])
    func aManagerStillBusyAfterTheWaitIsSkipped(_ state: AgentReadinessState) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        f.state(manager.id, state)
        let id = f.add(.manager(sessionID: manager.id), interval: 60)
        let crowd = f.crowd()

        await fire(crowd)

        #expect(f.texts.isEmpty)
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.skipped])
        #expect(f.jobs.job(id).runs[0].waitedSeconds == 60)
        #expect(f.jobs.job(id).failing == nil, "a skip is no failure")
        await #expect(throws: JobScheduler.RunNowError.managerBusy(state)) {
            _ = try await crowd.runNowReporting(id)
        }
    }

    /// The runner applied the message, but its answer never came: the same
    /// message goes again, and is applied once.
    @Test func aPromptWhoseAnswerWasLostIsSentOnce() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        f.runtime.loseNextAcks(1)
        let id = f.add(.manager(sessionID: manager.id))
        await fire(f.crowd())
        #expect(f.texts == ["Say one"])
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.sent])
    }

    @Test func aFailedTurnFailsTheRunAndStopsIt() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.manager(sessionID: manager.id), ["Say one", "Say two"])
        await fire(f.crowd())
        try await f.endSent(0, .failed, failure: AgentRuntimeFailure(failureClass: .providerError, message: "overloaded"))
        #expect(await eventually { !f.jobs.job(id).runs[0].running })
        #expect(f.jobs.job(id).runs[0].outcome == .failed)
        #expect(f.jobs.job(id).runs[0].detail
            == "Prompt 1 of 2's turn failed: overloaded. The prompts after it weren't sent.")
        #expect(f.texts == ["Say one"])
    }

    @Test func aTurnTheOperatorStoppedIsNoFailure() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.manager(sessionID: manager.id), ["Say one", "Say two"])
        await fire(f.crowd())
        try await f.endSent(0, .interrupted)
        #expect(await eventually { !f.jobs.job(id).runs[0].running })
        #expect(f.jobs.job(id).runs[0].outcome == .sent)
        #expect(f.jobs.job(id).runs[0].detail?.contains("was stopped") == true)
        #expect(f.texts == ["Say one"])
    }

    @Test func aManagerDeletedInTheMiddleFailsTheRun() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.manager(sessionID: manager.id))
        await fire(f.crowd())
        f.appState.sessions = []
        #expect(await eventually { !f.jobs.job(id).runs[0].running })
        #expect(f.jobs.job(id).runs[0].outcome == .failed)
        #expect(f.jobs.job(id).runs[0].detail?.contains("no longer exists") == true)
    }

    // MARK: - Two jobs due at once

    /// The second waits until the first one's last turn ends, not only until
    /// its prompts are in.
    @Test func twoJobsDueAtOnceTakeTurns() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let a = f.add(.manager(sessionID: manager.id), ["A"], name: "a")
        let b = f.add(.manager(sessionID: manager.id), ["B"], name: "b")
        let crowd = f.crowd()

        let runs = crowd.tick()
        #expect(await eventually { f.texts.count == 1 && f.sleeps.count > 3 })
        #expect(f.texts.count == 1, "one holds the Manager while its turn runs")
        try await f.endSent(0)
        #expect(await eventually { f.texts.count == 2 })
        try await f.endSent(1)
        for run in runs { await run.value }

        #expect(Set(f.texts) == ["A", "B"])
        #expect(await eventually { [a, b].allSatisfy { f.jobs.job($0).runs.first?.finishedAt != nil } })
        #expect(f.jobs.job(a).runs.count == 1 && f.jobs.job(b).runs.count == 1)
    }

    // MARK: - A crowd restart

    /// crowd stops with prompt 1's turn running. The next one sends prompt 2,
    /// doesn't send prompt 1 again, and ends the same run.
    @Test func aRestartInTheMiddleGoesOnWithTheRun() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.manager(sessionID: manager.id), ["Say one", "Say two"])
        await fire(f.crowd())
        #expect(f.texts == ["Say one"])
        // That crowd stops.
        f.crowds.all = []
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(f.runFiles == 1)
        #expect(f.jobs.job(id).runs[0].running)

        let second = f.crowd(ready: false)
        #expect(second.tick().isEmpty, "the slot was used")
        #expect(second.managerJobs.isClaimed(manager.id))
        try await f.endSent(0)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(f.texts == ["Say one"], "nothing goes out before crowd is ready")
        second.sdkJobs?.markReady()
        #expect(await eventually { f.texts == ["Say one", "Say two"] })
        try await f.endSent(1)
        #expect(await eventually { f.jobs.job(id).runs[0].finishedAt != nil })
        #expect(f.jobs.job(id).runs.count == 1)
        #expect(f.jobs.job(id).runs[0].outcome == .sent)
    }

    /// crowd stopped after the prompt went in and before the run was
    /// recorded: the next one records it, and doesn't run the slot again.
    @Test func aRunCutOffBeforeItsRecordIsRecordedOnce() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.manager(sessionID: manager.id))
        let run = ManagerSDKRun(
            jobID: id, jobName: "backlog brief", sessionID: manager.id, prompts: ["Say one"], startedAt: Date(),
            manual: false, shared: false)
        try run.write(in: f.root.appendingPathComponent("store/manager-job-runs"))
        try await f.endTurn(manager.id, message: run.messageUUID(0))

        let crowd = f.crowd()
        #expect(crowd.tick().isEmpty)
        #expect(await eventually { f.jobs.job(id).runs.first?.finishedAt != nil })
        #expect(f.jobs.job(id).runs.count == 1)
        #expect(f.texts.isEmpty)
        #expect(await eventually { f.runFiles == 0 })
    }

    /// A run crowd was down for longer than half a day sends nothing more.
    @Test func anOldRunIsNotContinued() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.manager(sessionID: manager.id), interval: 7 * 86400)
        let run = ManagerSDKRun(
            jobID: id, jobName: "backlog brief", sessionID: manager.id, prompts: ["Say one"],
            startedAt: Date().addingTimeInterval(-13 * 3600), manual: false, shared: false)
        try run.write(in: f.root.appendingPathComponent("store/manager-job-runs"))
        _ = f.crowd().tick()
        #expect(await eventually { f.jobs.job(id).runs.first?.outcome == .failed })
        #expect(f.texts.isEmpty)
    }

    /// A shared run goes on once its definition is fetched, which may be after
    /// crowd's first tick.
    @Test func aSharedRunWaitsForItsDefinitionAfterARestart() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let job = JobConfig(
            name: "brief", workspace: "Corveil", repo: "", prompts: ["Say one", "Say two"],
            schedule: .interval(seconds: 86400), target: .newManager, shared: true)
        let run = ManagerSDKRun(
            jobID: job.id, jobName: job.name, sessionID: manager.id, prompts: job.prompts, startedAt: Date(),
            manual: false, shared: true, seededIn: manager.workspaceID)
        try run.write(in: f.root.appendingPathComponent("store/manager-job-runs"))
        try await f.endTurn(manager.id, message: run.messageUUID(0))
        let crowd = f.crowd()
        let shared = SharedJobsService(
            devRoot: f.devRoot, settingsProvider: { SharedJobsSettings(workspace: "Corveil", repo: "o/r") },
            storeFactory: { _, _ in InMemorySharedJobStore(definitions: [job]).handle(machine: "a") })
        crowd.sharedJobs = shared
        crowd.canRunProvider = { _ in false }

        _ = crowd.tick()
        #expect(crowd.sharedRuns.runs(job.id).map(\.running) == [true])
        #expect(await eventually { f.sleeps.count > 1 })
        #expect(f.texts.isEmpty)
        await shared.refresh()
        #expect(await eventually { f.texts == ["Say two"] })
        try await f.endSent(0)
        #expect(await eventually { crowd.sharedRuns.runs(job.id).first?.finishedAt != nil })
        #expect(f.jobs.all.isEmpty)
    }

    /// A record nothing follows any more is ended, not left running forever.
    @Test func aRunNothingFollowsIsEnded() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.manager(sessionID: manager.id), interval: 86400)
        f.jobs.change { all in
            all[0].recordRun(
                JobRunRecord(at: Date(), outcome: .sent, sessionID: manager.id, running: true), advancesSchedule: true)
        }
        _ = f.crowd().tick()
        #expect(!f.jobs.job(id).runs[0].running)
        #expect(f.jobs.job(id).runs[0].outcome == .sent)
    }

    // MARK: - Fresh Managers

    @Test func aFreshManagerRunsOnTheSDKAndEndsWithItsLastTurn() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let id = f.add(.newManager, ["/crow-backlog-brief", "Say two"], workspace: "Corveil")
        let crowd = f.crowd()

        await fire(crowd)

        let session = try #require(f.appState.sessions.first)
        #expect(f.appState.sessions.count == 1)
        #expect(session.isManager && session.agentRuntime == .sdk)
        #expect((f.appState.terminals[session.id] ?? []).isEmpty)
        // Its first message is the workspace brief with the job's command.
        #expect(f.texts.count == 1)
        #expect(f.texts[0].hasPrefix("# Workspace context"))
        #expect(f.texts[0].contains("/crow-backlog-brief"))
        #expect(f.jobs.job(id).runs[0].running)
        #expect(f.jobs.job(id).runs[0].sessionID == session.id)
        #expect(f.jobs.job(id).target == .newManager)

        f.state(session.id, .idle)
        try await f.endSent(0)
        #expect(await eventually { f.texts.count == 2 })
        #expect(f.texts[1] == "Say two")
        try await f.endSent(1)
        #expect(await eventually { f.jobs.job(id).runs[0].finishedAt != nil })
        #expect(f.jobs.job(id).runs[0].outcome == .sent)
    }

    @Test func aFreshManagerWhoseRunnerWontTakeItsBriefFailsTheRun() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.runtime.sendError = AgentRuntimeError.runnerFailed("the sidecar is stopping")
        let id = f.add(.newManager, workspace: "Corveil")
        let crowd = f.crowd()
        await fire(crowd)
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.failed])
        #expect(f.jobs.job(id).runs[0].detail?.contains("launched without its first prompt") == true)
        #expect(f.runFiles == 0)
    }

    /// crowd stopped before a fresh Manager's runner took its brief: it gets
    /// the whole brief, under the same id.
    @Test func aBriefCutOffByARestartIsSentWhole() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = try f.manager()
        let id = f.add(.newManager, ["/crow-backlog-brief"], workspace: "Corveil")
        let run = ManagerSDKRun(
            jobID: id, jobName: "backlog brief", sessionID: manager.id, prompts: ["/crow-backlog-brief"],
            startedAt: Date(), manual: false, shared: false, seededIn: manager.workspaceID)
        try run.write(in: f.root.appendingPathComponent("store/manager-job-runs"))
        #expect(f.crowd().tick().isEmpty)
        #expect(await eventually { f.texts.count == 1 })
        #expect(f.texts[0].hasPrefix("# Workspace context") && f.texts[0].contains("/crow-backlog-brief"))
        #expect(f.runtime.sent[0].commandID == AgentRuntimeRecoveryPolicy.messageUUID(
            for: ManagerSessionController.seedCommandID(manager.id)))
    }

    /// The runtime a run asks for: a job pinned to a terminal gets one, and so
    /// does every job where crowd can't follow SDK runs.
    @Test(arguments: [(pinned: true, follows: true), (pinned: false, follows: false), (pinned: false, follows: true)])
    func aFreshManagersRuntime(pinned: Bool, follows: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        _ = f.add(.newManager, workspace: "Corveil", runtime: pinned ? .terminal : nil)
        let crowd = f.crowd()
        if !follows { crowd.sdkJobs = nil }
        var asked: [AgentRuntime?] = []
        crowd.managerJobs.createManager = { _, _, _, _, id, runtime in asked.append(runtime); return id }
        await fire(crowd)
        #expect(asked == [pinned || !follows ? .terminal : nil])
    }

    // MARK: - The terminal path

    /// A Manager on an agent the SDK doesn't run keeps its terminal: the
    /// prompt is typed in, with the SDK on for the others.
    @Test func aManagerInATerminalIsStillTypedInto() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let manager = Session(name: "cursor", kind: .manager, agentKind: .cursor)
        let terminal = SessionTerminal(sessionID: manager.id, cwd: f.devRoot, command: "agent", isManaged: false)
        f.appState.sessions = [manager]
        f.appState.terminals[manager.id] = [terminal]
        let id = f.add(.manager(sessionID: manager.id))

        await fire(f.crowd())

        #expect(f.sleeps.typed == ["Say one\n"])
        #expect(f.texts.isEmpty)
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.sent])
        #expect(!f.jobs.job(id).runs[0].running, "how a terminal run went isn't known")
        #expect(f.runFiles == 0)
    }

    // MARK: - A deleted Manager

    @Test func aDeletedManagerIsReplacedAndTheJobMovesToTheNewOne() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let gone = UUID()
        let id = f.add(.manager(sessionID: gone), workspace: "Corveil")
        let crowd = f.crowd()

        await fire(crowd)

        let session = try #require(f.appState.sessions.first)
        #expect(session.name == "backlog brief", "named for the job, not for this run")
        #expect(f.jobs.job(id).target == .manager(sessionID: session.id))
        #expect(f.jobs.job(id).workspace == "Corveil")
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.sent])
        #expect(f.jobs.job(id).runs[0].detail?.contains("no longer exists, so Crow opened 'backlog brief'") == true)
        f.state(session.id, .idle)
        try await f.endSent(0)
        #expect(await eventually { f.jobs.job(id).runs[0].finishedAt != nil })
        #expect(await eventually { !crowd.managerJobs.isClaimed(session.id) })

        // The next run goes to the same Manager: they don't pile up.
        _ = try await crowd.runNowReporting(id)
        #expect(f.appState.sessions.count == 1)
        #expect(f.texts.last == "Say one")
    }

    /// A job pointed back at the Manager that was replaced runs in the
    /// replacement, and moves to it again, rather than being skipped as
    /// retargeted every time.
    @Test func aJobPutBackOnAReplacedManagerMovesAgain() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let gone = UUID()
        let id = f.add(.manager(sessionID: gone), workspace: "Corveil")
        let crowd = f.crowd()
        await fire(crowd)
        let session = try #require(f.appState.sessions.first)
        f.state(session.id, .idle)
        try await f.endSent(0)
        #expect(await eventually { !crowd.managerJobs.isClaimed(session.id) })

        f.jobs.all[0].target = .manager(sessionID: gone)
        f.jobs.all[0].workspace = ""
        f.jobs.all[0].lastRunAt = Date().addingTimeInterval(-600)
        await fire(crowd)

        #expect(f.texts.count == 2)
        #expect(f.appState.sessions.count == 1)
        #expect(f.jobs.job(id).target == .manager(sessionID: session.id))
        #expect(f.jobs.job(id).workspace == "Corveil")
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.sent, .sent])
    }

    /// crowd stops while the replacement is opening, before the jobs moved to
    /// it: the next crowd moves them, and the run goes on there.
    @Test func aRestartWhileAReplacementOpensGoesOnInIt() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let gone = UUID()
        let id = f.add(.manager(sessionID: gone), workspace: "Corveil")
        let other = f.add(.manager(sessionID: gone), name: "other", workspace: "Corveil", interval: 86400)
        // The run file as it stands while the Manager launches.
        let first = f.crowd()
        var written: ManagerSDKRun?
        let folder = f.root.appendingPathComponent("store/manager-job-runs")
        first.managerJobs.createManager = { _, _, _, _, id, _ in
            written = ManagerSDKRun.all(in: folder).first
            return id
        }
        await fire(first)
        var run = try #require(written)
        #expect(run.replacing == gone && run.workspace == "Corveil")
        #expect(f.jobs.job(id).target == .manager(sessionID: gone))
        f.crowds.all = []

        // crowd stopped there: the Manager exists, nothing was recorded.
        let manager = try f.manager()
        run.sessionID = manager.id
        try run.write(in: folder)
        f.jobs.all[0].runs = []
        f.jobs.all[0].lastRunAt = nil
        let second = f.crowd()
        #expect(second.tick().isEmpty, "the slot was used")

        try #require(await eventually { f.texts.count == 1 })
        #expect(f.texts[0].hasPrefix("# Workspace context") && f.texts[0].contains("Say one"))
        for job in [id, other] { #expect(f.jobs.job(job).target == .manager(sessionID: manager.id)) }
        try await f.endSent(0)
        #expect(await eventually { f.jobs.job(id).runs.first?.finishedAt != nil })
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.sent])
        #expect(f.appState.sessions.count == 1)
    }

    /// A resumed run whose job was changed before its first prompt went in did
    /// nothing: it is skipped, and the job is still failing.
    @Test func aResumedRunWithdrawnBeforeItsFirstPromptIsSkipped() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let (manager, new) = (try f.manager(), try f.manager())
        let id = f.add(.manager(sessionID: new.id), interval: 86400)
        for age in [7200.0, 3600.0] {
            f.jobs.all[0].runs.record(
                JobRunRecord(at: Date().addingTimeInterval(-age), outcome: .failed, detail: "\(age)"), retried: false)
        }
        let run = ManagerSDKRun(
            jobID: id, jobName: "backlog brief", sessionID: manager.id, prompts: ["Say one"], startedAt: Date(),
            manual: false, shared: false)
        try run.write(in: f.root.appendingPathComponent("store/manager-job-runs"))

        _ = f.crowd().tick()

        #expect(await eventually { f.jobs.job(id).runs.first?.finishedAt != nil })
        #expect(f.texts.isEmpty)
        #expect(f.jobs.job(id).runs[0].outcome == .skipped)
        #expect(f.jobs.job(id).runs[0].detail == "Nothing was sent: The job was retargeted to another Manager.")
        #expect(f.jobs.job(id).failing?.count == 2)
    }

    /// Two jobs due at once share the Manager that replaces theirs.
    @Test func twoJobsOfADeletedManagerShareOneReplacement() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let gone = UUID()
        let a = f.add(.manager(sessionID: gone), ["A"], name: "a", workspace: "Corveil")
        let b = f.add(.manager(sessionID: gone), ["B"], name: "b", workspace: "Corveil")
        let crowd = f.crowd()

        let runs = crowd.tick()
        #expect(await eventually { f.texts.count == 1 && f.sleeps.count > 0 })
        let session = try #require(f.appState.sessions.first)
        f.state(session.id, .idle)
        try await f.endSent(0)
        #expect(await eventually { f.texts.count == 2 })
        for run in runs { await run.value }

        #expect(f.appState.sessions.count == 1)
        for id in [a, b] {
            #expect(f.jobs.job(id).target == .manager(sessionID: session.id))
            #expect(f.jobs.job(id).runs.map(\.outcome) == [.sent])
        }
    }

    /// An old job never noted its Manager's workspace: the default one is used.
    @Test func aJobThatNeverNotedItsWorkspaceUsesTheDefault() async throws {
        let f = try Fixture(workspaces: [WorkspaceInfo(name: "Other"), WorkspaceInfo(name: "Corveil")])
        defer { f.cleanUp() }
        var config = try #require(ConfigStore.loadConfig(devRoot: f.devRoot))
        config.defaults.managerWorkspace = "Corveil"
        try ConfigStore.saveConfig(config, devRoot: f.devRoot)
        let id = f.add(.manager(sessionID: UUID()))
        await fire(f.crowd())
        #expect(f.appState.sessions.first?.workspaceID == config.workspaces[1].id)
        #expect(f.jobs.job(id).workspace == "Corveil")
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.sent])
    }

    /// With no workspace to open one in, the run says so and how to fix it,
    /// and two in a row make the job a failing one until a run succeeds.
    @Test func aDeletedManagerWithNoWorkspaceFailsAndShows() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let id = f.add(.manager(sessionID: UUID()))
        let crowd = f.crowd()
        await fire(crowd)
        #expect(f.appState.sessions.isEmpty)
        #expect(f.jobs.job(id).runs.map(\.outcome) == [.failed])
        #expect(f.jobs.job(id).runs[0].detail?.contains("no longer exists") == true)
        #expect(f.jobs.job(id).runs[0].detail?.contains("crow job edit --id \(id.uuidString) --manager") == true)
        #expect(f.jobs.job(id).failing == nil, "once isn't a streak")

        f.jobs.all[0].lastRunAt = Date().addingTimeInterval(-600)
        await fire(crowd)
        let failing = try #require(f.jobs.job(id).failing)
        #expect(failing.count == 2)
        #expect(failing.error == f.jobs.job(id).runs[0].detail)

        let manager = try f.manager()
        f.jobs.all[0].target = .manager(sessionID: manager.id)
        _ = try await crowd.runNowReporting(id)
        #expect(f.jobs.job(id).failing != nil, "the run hasn't ended")
        try await f.endSent(0)
        #expect(await eventually { f.jobs.job(id).failing == nil })
    }

    // MARK: - Repo jobs on the SDK

    /// How a repo job's SDK run ended goes into its record too.
    @Test func aRepoJobsFailedTurnFailsItsRun() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let job = JobConfig(
            name: "nightly", workspace: "Corveil", repo: "o/r", prompts: ["Say one"],
            schedule: .interval(seconds: 300), createdAt: Date().addingTimeInterval(-600), agentRuntime: .sdk)
        f.jobs.all = [job]
        let crowd = f.crowd()
        crowd.sdkRuntimeProvider = { SDKRuntimeSettings(enabled: true) }
        let session = Session(
            name: "job-nightly", kind: .job, agentKind: .claudeCode, agentRuntime: .sdk, jobPrompts: ["Say one"])
        crowd.launchJob = { _, _, runtime, _ in
            f.appState.sessions.append(session)
            f.runtime.attach(session.id)
            return JobLaunch(sessionID: session.id, terminalID: nil, runtime: runtime)
        }
        await fire(crowd)
        #expect(f.jobs.job(job.id).runs[0].running)
        #expect(f.texts == ["Say one"])
        try await f.endSent(0, .failed, failure: AgentRuntimeFailure(failureClass: .providerError, message: "overloaded"))
        await crowd.sdkJobs?.advance(session.id)
        let run = f.jobs.job(job.id).runs[0]
        #expect(run.outcome == .failed && !run.running)
        #expect(run.detail == "Prompt 1 of 1's turn failed: overloaded")
    }
}
