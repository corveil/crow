import CrowCore
import CrowPersistence
import Foundation
import Testing
@testable import CrowEngine

/// Scheduled jobs on the SDK runtime (crow#1633): one turn per prompt, sent
/// only after the last one's turn completed, completed from the store's
/// turns, and resumed after a restart from receipts. A fake runtime and an
/// in-memory event store, never live data (ADR 0012).
@Suite("SDK job runs")
@MainActor
struct SDKJobRunnerTests {
    typealias Runner = SDKJobRunner
    typealias Recovery = AgentRuntimeRecoveryPolicy

    // MARK: - Fixture

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        func next() -> Int64 { lock.withLock { value += 1; return value } }
    }

    @MainActor
    final class Completed {
        var ids: [UUID] = []
    }

    @MainActor
    struct Fixture {
        let appState = AppState()
        let store: AgentEventStore
        let runtime = FakeAgentRuntime()
        let session: Session
        let completed = Completed()
        private let seq = Counter()

        init(prompts: [String] = ["Say one", "Say two", "Say three"], createdAt: Date = Date()) throws {
            store = try AgentEventStore.inMemory()
            session = Session(
                name: "job-sdk-check", kind: .job, agentKind: .claudeCode, agentRuntime: .sdk,
                agentPermissionMode: "auto", jobPrompts: prompts, createdAt: createdAt)
            appState.sessions = [session]
            runtime.attach(session.id)
        }

        var id: UUID { session.id }

        func runner(
            runtime: FakeAgentRuntime? = nil, ready: Bool = true, maxWatchDuration: TimeInterval = 12 * 3600
        ) -> Runner {
            let completed = completed
            let appState = appState
            let id = id
            return Runner(
                appState: appState, runtime: runtime ?? self.runtime, store: store,
                complete: { done in
                    completed.ids.append(done)
                    if let i = appState.sessions.firstIndex(where: { $0.id == done }) {
                        appState.sessions[i].status = .completed
                    }
                    _ = id
                },
                ready: ready, maxWatchDuration: maxWatchDuration, log: { _ in })
        }

        /// Store events as the session's runner emits them.
        func emit(_ bodies: AgentRuntimeEventBody...) async throws {
            let at = Recovery.timestamp(Date())
            let inputs = bodies.map { body -> AgentEventInput in
                let n = seq.next()
                return AgentEventInput(
                    eventID: AgentEventInput.eventID(runnerID: "runner-1", runnerSeq: n), runnerID: "runner-1",
                    event: AgentRuntimeEvent(sessionID: id, runnerSeq: n, at: at, body: body))
            }
            _ = try await store.append(session: id, events: inputs)
        }

        /// The turn prompt `index` (from 0) opened starts running.
        func startTurn(_ index: Int) async throws {
            try await startTurn(id: Runner.turnID(session: id, index: index))
        }

        func startTurn(id turn: String) async throws {
            try await emit(.turnStarted(AgentRuntimeTurnStarted(turnID: turn, status: .running)))
        }

        func endTurn(_ index: Int, _ status: AgentRunStatus, failure: AgentRuntimeFailure? = nil) async throws {
            try await endTurn(id: Runner.turnID(session: id, index: index), status, failure: failure)
        }

        func endTurn(id turn: String, _ status: AgentRunStatus, failure: AgentRuntimeFailure? = nil) async throws {
            try await emit(.turnCompleted(AgentRuntimeTurnCompleted(
                turnID: turn, status: status, failure: failure,
                usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10)))
        }

        /// The end of another session's turn `index` (a session the scheduler made).
        func emitTurnEnd(session: UUID, index: Int) async throws {
            let n = seq.next()
            _ = try await store.append(session: session, events: [AgentEventInput(
                eventID: AgentEventInput.eventID(runnerID: "runner-1", runnerSeq: n), runnerID: "runner-1",
                event: AgentRuntimeEvent(
                    sessionID: session, runnerSeq: n, at: Recovery.timestamp(Date()),
                    body: .turnCompleted(AgentRuntimeTurnCompleted(
                        turnID: Runner.turnID(session: session, index: index), status: .completed,
                        usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10))))])
        }

        /// Prompt `index` runs to `status`.
        func runTurn(_ index: Int, _ status: AgentRunStatus = .completed) async throws {
            try await startTurn(index)
            try await endTurn(index, status)
        }

        func sentTexts(_ runtime: FakeAgentRuntime? = nil) -> [String] {
            (runtime ?? self.runtime).sent.map(\.text)
        }
    }

    private func turn(
        _ id: String, _ status: AgentRunStatus, failure: AgentRuntimeFailure? = nil, ordinal: Int64 = 1
    ) -> AgentTurnProjection {
        AgentTurnProjection(
            turnID: id, status: status, failure: failure, ordinal: ordinal, createdSessionSeq: ordinal,
            updatedSessionSeq: ordinal)
    }

    private static let cut = AgentRuntimeFailure(
        failureClass: .transportError, message: Recovery.cutFailureMessage, code: Recovery.cutFailureCode)

    // MARK: - Ids

    @Test("prompt n's command id is job:<session>:<n>, its message id derives from it, and so does its turn")
    func ids() {
        let session = UUID()
        let lower = session.uuidString.lowercased()
        #expect(Runner.commandID(session: session, index: 0) == "job:\(lower):1")
        #expect(Runner.commandID(session: session, index: 2) == "job:\(lower):3")
        let message = Runner.messageUUID(session: session, index: 1)
        #expect(message == Recovery.messageUUID(for: "job:\(lower):2"))
        #expect(message == Runner.messageUUID(session: session, index: 1), "the same id every time")
        #expect(message != Runner.messageUUID(session: session, index: 0))
        #expect(message != Runner.messageUUID(session: UUID(), index: 1))
        #expect(Runner.turnID(session: session, index: 1) == "turn:claude:\(message.uuidString.lowercased())")
    }

    @Test("a run sends the job's non-empty prompts, trimmed")
    func promptsOfAJob() {
        let job = JobConfig(
            name: "j", workspace: "w", repo: "o/r", prompts: ["  one \n", "", "   ", "two"],
            schedule: .interval(seconds: 60))
        #expect(Runner.prompts(of: job) == ["one", "two"])
    }

    // MARK: - sdkFinishDecision

    private func decide(
        status: SessionStatus? = .active, startedAgo: TimeInterval = 60, promptCount: Int = 3, sent: Int,
        lastTurn: SDKJobTurnOutcome = .inProgress, turnActive: Bool = false, requestPending: Bool = false
    ) -> SDKJobDecision {
        let now = Date()
        return Runner.sdkFinishDecision(
            now: now, status: status, startedAt: now.addingTimeInterval(-startedAgo), maxWatchDuration: 3600,
            promptCount: promptCount, sent: sent, lastTurn: lastTurn, turnActive: turnActive,
            requestPending: requestPending)
    }

    @Test("completes once the last prompt's turn completed with nothing pending")
    func decisionCompletes() {
        #expect(decide(sent: 3, lastTurn: .completed) == .complete)
        #expect(decide(promptCount: 1, sent: 1, lastTurn: .completed) == .complete)
    }

    @Test("sends the first prompt while none went out, the next once the last turn completed")
    func decisionSends() {
        #expect(decide(sent: 0) == .send(index: 0))
        #expect(decide(sent: 1, lastTurn: .completed) == .send(index: 1))
        #expect(decide(sent: 2, lastTurn: .completed) == .send(index: 2))
    }

    @Test("waits while a turn runs, a request is pending, or another turn is active")
    func decisionWaits() {
        #expect(decide(sent: 1, lastTurn: .inProgress) == .keepWaiting)
        #expect(decide(sent: 3, lastTurn: .inProgress) == .keepWaiting)
        // A pending approval or question pauses the run: nothing is sent, and
        // nothing is answered for the operator.
        #expect(decide(sent: 1, lastTurn: .completed, requestPending: true) == .keepWaiting)
        #expect(decide(sent: 3, lastTurn: .completed, requestPending: true) == .keepWaiting)
        // A turn the operator started after the job's last one.
        #expect(decide(sent: 1, lastTurn: .completed, turnActive: true) == .keepWaiting)
        #expect(decide(sent: 3, lastTurn: .completed, turnActive: true) == .keepWaiting)
    }

    @Test("a failed turn or one the operator stopped ends delivery")
    func decisionStops() {
        #expect(decide(sent: 1, lastTurn: .failed) == .stop)
        #expect(decide(sent: 3, lastTurn: .failed) == .stop)
        #expect(decide(sent: 2, lastTurn: .interrupted) == .stop)
    }

    @Test("stops watching a session that is gone, no longer active, or past the max duration")
    func decisionStopsWatching() {
        #expect(decide(status: nil, sent: 1) == .stopWatching)
        #expect(decide(status: .completed, sent: 3, lastTurn: .completed) == .stopWatching)
        #expect(decide(status: .inReview, sent: 1) == .stopWatching)
        #expect(decide(startedAgo: 3600, sent: 1, lastTurn: .completed) == .stopWatching)
        #expect(decide(startedAgo: 3599, sent: 1, lastTurn: .completed) == .send(index: 1))
        #expect(decide(promptCount: 0, sent: 0) == .stopWatching)
    }

    // MARK: - Turn outcomes

    @Test("a turn's outcome: missing or running is in progress; completed, failed, stopped")
    func outcomes() {
        let turns = [
            "t-run": turn("t-run", .running),
            "t-wait": turn("t-wait", .waiting),
            "t-ok": turn("t-ok", .completed),
            "t-fail": turn("t-fail", .failed, failure: AgentRuntimeFailure(failureClass: .providerError, message: "x")),
            "t-int": turn("t-int", .interrupted),
            "t-cancel": turn("t-cancel", .cancelled),
        ]
        func outcome(_ id: String) -> SDKJobTurnOutcome { Runner.outcome(ofTurn: id, turns: turns, noticed: []) }
        #expect(outcome("t-missing") == .inProgress)
        #expect(outcome("t-run") == .inProgress)
        #expect(outcome("t-wait") == .inProgress)
        #expect(outcome("t-ok") == .completed)
        #expect(outcome("t-fail") == .failed)
        #expect(outcome("t-int") == .interrupted)
        #expect(outcome("t-cancel") == .interrupted)
    }

    @Test("a turn a runner exit cut short follows recovery: its continuation, its notice, or nothing yet")
    func cutTurnOutcomes() {
        let cutID = "turn:claude:cut"
        let next = Recovery.continuationTurnID(cutTurnID: cutID)
        var turns = [cutID: turn(cutID, .failed, failure: Self.cut)]
        #expect(Runner.outcome(ofTurn: cutID, turns: turns, noticed: []) == .inProgress, "recovery hasn't decided")
        #expect(Runner.outcome(ofTurn: cutID, turns: turns, noticed: [cutID]) == .failed, "recovery gave up")
        turns[next] = turn(next, .running, ordinal: 2)
        #expect(Runner.outcome(ofTurn: cutID, turns: turns, noticed: []) == .inProgress)
        turns[next] = turn(next, .completed, ordinal: 2)
        #expect(Runner.outcome(ofTurn: cutID, turns: turns, noticed: []) == .completed)
        // The continuation was cut too, and continued again.
        let third = Recovery.continuationTurnID(cutTurnID: next)
        turns[next] = turn(next, .failed, failure: Self.cut, ordinal: 2)
        turns[third] = turn(third, .completed, ordinal: 3)
        #expect(Runner.outcome(ofTurn: cutID, turns: turns, noticed: []) == .completed)
    }

    // MARK: - Which runtime a run uses

    /// A host check whose Node, Claude Code and runner pass; `codex` as given.
    static func codexHost(
        codex: AgentRuntimeComponentStatus = AgentRuntimeComponentStatus(found: true, version: "0.171.0", ok: true)
    ) -> AgentRuntimeStatus {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        return AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "codex"]),
            node: ok, claude: ok, codex: codex)
    }

    @Test("the runtime choice: SDK only with the flag on, sdk asked for, an agent it runs, and a driver")
    func runtimeChoice() {
        let codex = AgentKind(rawValue: "codex")
        let on = SDKRuntimeSettings(enabled: true)
        let onJobSDK = SDKRuntimeSettings(enabled: true, byKind: ["job": .sdk])
        let offJobSDK = SDKRuntimeSettings(enabled: false, byKind: ["job": .sdk])
        func job(_ runtime: AgentRuntime?, target: JobTarget = .repo) -> JobConfig {
            JobConfig(
                name: "j", workspace: "w", repo: "o/r", prompts: ["p"], schedule: .interval(seconds: 60),
                target: target, agentRuntime: runtime)
        }
        func choose(_ job: JobConfig, _ settings: SDKRuntimeSettings, agent: AgentKind = .claudeCode,
                    available: Bool = true) -> AgentRuntime {
            JobScheduler.runRuntime(job: job, settings: settings, agent: agent, sdkAvailable: available).runtime
        }

        // The flag off: a terminal, whatever the job or the per-kind default says.
        #expect(choose(job(.sdk), offJobSDK) == .terminal)
        #expect(choose(job(nil), offJobSDK) == .terminal)
        #expect(JobScheduler.runRuntime(job: job(.sdk), settings: offJobSDK, agent: .claudeCode, sdkAvailable: true)
            .warning == nil)
        // The flag on: the job's own choice wins, else the per-kind default.
        #expect(choose(job(.sdk), on) == .sdk)
        #expect(choose(job(.terminal), onJobSDK) == .terminal)
        #expect(choose(job(nil), onJobSDK) == .sdk)
        #expect(choose(job(nil), on) == .terminal, "no per-kind default is a terminal")
        // An agent the SDK doesn't run gets a terminal, with a warning.
        let other = JobScheduler.runRuntime(job: job(.sdk), settings: on, agent: .cursor, sdkAvailable: true)
        #expect(other.runtime == .terminal)
        #expect(other.warning?.contains("Claude Code, Codex, OpenCode, Grok Build and Antigravity only") == true)
        #expect(other.warning?.contains("job agent is cursor") == true)
        // OpenCode (crow#2039): the SDK on a host whose check says it starts.
        let ok = AgentRuntimeComponentStatus(found: true, version: "2.6.7", ok: true)
        let opencodeHost = AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "opencode"]),
            node: ok, claude: ok, opencode: ok)
        for wanted in [job(.sdk), job(nil)] {
            let open = JobScheduler.runRuntime(
                job: wanted, settings: onJobSDK, agent: .openCode, sdkAvailable: true, host: opencodeHost)
            #expect(open.runtime == .sdk && open.warning == nil)
        }
        let unchecked = JobScheduler.runRuntime(job: job(.sdk), settings: on, agent: .openCode, sdkAvailable: true)
        #expect(unchecked.runtime == .terminal)
        #expect(unchecked.warning?.contains("can't start opencode on this host") == true, "\(unchecked.warning ?? "")")
        #expect(choose(job(nil), onJobSDK, agent: .cursor) == .terminal)
        // Codex (crow#1875): the SDK on a host that can start it, the job's own
        // choice or the per-kind default.
        let ready = Self.codexHost()
        for wanted in [job(.sdk), job(nil)] {
            let choice = JobScheduler.runRuntime(
                job: wanted, settings: onJobSDK, agent: codex, sdkAvailable: true, host: ready)
            #expect(choice.runtime == .sdk && choice.warning == nil)
        }
        // A host that can't start it, or no check yet: a terminal, saying why.
        let old = Self.codexHost(codex: AgentRuntimeHost.checkCodex(path: "/opt/codex", output: "codex-cli 0.166.0\n"))
        for (host, why) in [(old, "0.166.0 is older than"), (nil, "hasn't checked its host yet")] as [(AgentRuntimeStatus?, String)] {
            let held = JobScheduler.runRuntime(job: job(.sdk), settings: on, agent: codex, sdkAvailable: true, host: host)
            #expect(held.runtime == .terminal)
            #expect(held.warning?.contains("can't start codex on this host") == true)
            #expect(held.warning?.contains(why) == true, "\(held.warning ?? "nil")")
        }
        // Claude Code isn't held back by the host check.
        #expect(JobScheduler.runRuntime(job: job(.sdk), settings: on, agent: .claudeCode, sdkAvailable: true, host: nil)
            .runtime == .sdk)
        // No driver in this process (no event store).
        let unavailable = JobScheduler.runRuntime(job: job(.sdk), settings: on, agent: .claudeCode, sdkAvailable: false)
        #expect(unavailable.runtime == .terminal)
        #expect(unavailable.warning != nil)
        // A Manager job runs on its Manager's runtime, never chosen here.
        #expect(choose(job(nil, target: .newManager), onJobSDK) == .terminal)
        #expect(choose(job(.sdk, target: .manager(sessionID: UUID())), on) == .terminal)
    }

    // MARK: - Delivery

    @Test("one turn per prompt: each prompt goes out only after the last one's turn completed")
    func deliveryWaitsForTurnCompletion() async throws {
        let f = try Fixture()
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        #expect(f.sentTexts() == ["Say one"])
        #expect(f.runtime.sent.first?.commandID == Runner.messageUUID(session: f.id, index: 0))
        #expect(f.runtime.sent.first?.mode == .queue, "a job prompt never steers into a running turn")

        // Not in the store yet, then running: nothing more goes out.
        await runner.advance(f.id)
        try await f.startTurn(0)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["Say one"])

        try await f.endTurn(0, .completed)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["Say one", "Say two"])
        #expect(f.runtime.sent.last?.commandID == Runner.messageUUID(session: f.id, index: 1))
        await runner.advance(f.id)
        #expect(f.sentTexts().count == 2, "no second send while turn 2 hasn't completed")

        try await f.runTurn(1)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["Say one", "Say two", "Say three"])
        #expect(f.completed.ids.isEmpty)

        try await f.runTurn(2)
        await runner.advance(f.id)
        #expect(f.completed.ids == [f.id], "completed right after the last prompt's turn")
        #expect(!runner.isWatching(f.id))
        #expect(f.runtime.attempts.count == 3, "no gap timer, no retries: one send per prompt")
    }

    @Test("each send leaves a receipt under job:<session>:<n>")
    func sendsLeaveReceipts() async throws {
        let f = try Fixture()
        await f.runner().begin(sessionID: f.id)
        let receipt = try await f.store.receipt(commandID: Runner.commandID(session: f.id, index: 0))
        #expect(receipt?.status == .accepted)
        #expect(receipt?.commandType == "job_prompt")
        #expect(try await f.store.receipt(commandID: Runner.commandID(session: f.id, index: 1)) == nil)
    }

    @Test("a restart mid-run resumes at the first prompt without a receipt, and sends none twice")
    func receiptsPreventDoubleSendAcrossRestart() async throws {
        let f = try Fixture()
        let before = f.runner()
        await before.begin(sessionID: f.id)
        try await f.runTurn(0)
        await before.advance(f.id)
        #expect(f.sentTexts() == ["Say one", "Say two"])

        // crowd restarts while turn 2 runs: a new runner adopts the session
        // from the store. Its runtime has sent nothing.
        try await f.startTurn(1)
        let afterRuntime = FakeAgentRuntime()
        afterRuntime.attach(f.id)
        let after = f.runner(runtime: afterRuntime)
        #expect(after.adopt(f.id))
        await after.advance(f.id)
        #expect(afterRuntime.sent.isEmpty, "prompt 2 has its receipt and its turn")

        try await f.endTurn(1, .completed)
        await after.advance(f.id)
        await after.advance(f.id)
        #expect(afterRuntime.sent.map(\.text) == ["Say three"], "prompt 3 exactly once")
        #expect(afterRuntime.sent.first?.commandID == Runner.messageUUID(session: f.id, index: 2))

        try await f.runTurn(2)
        await after.advance(f.id)
        #expect(f.completed.ids == [f.id])
    }

    @Test("a receipt without its turn yet counts as sent: a restart doesn't send it again")
    func receiptWithoutTurnIsNotResent() async throws {
        let f = try Fixture()
        await f.runner().begin(sessionID: f.id)
        // The turn never reached the store before the restart.
        let afterRuntime = FakeAgentRuntime()
        afterRuntime.attach(f.id)
        let after = f.runner(runtime: afterRuntime)
        after.adopt(f.id)
        await after.advance(f.id)
        #expect(afterRuntime.sent.isEmpty)
    }

    @Test("a send whose receipt was lost resends under the same id, which the runner applies once")
    func lostReceiptResendsSameID() async throws {
        let f = try Fixture()
        // Sent, but crowd died before storing the receipt or the turn.
        try await f.runtime.send(
            session: f.id, content: [.text("Say one")], commandID: Runner.messageUUID(session: f.id, index: 0),
            mode: .queue)
        let runner = f.runner()
        runner.adopt(f.id)
        await runner.advance(f.id)
        #expect(f.runtime.attempts == [
            Runner.messageUUID(session: f.id, index: 0), Runner.messageUUID(session: f.id, index: 0),
        ])
        #expect(f.sentTexts() == ["Say one"], "the runner applied it once")
    }

    @Test("a run sends the prompts it started with: a job edit mid-run changes the next run only")
    func editMidRunKeepsTheSnapshot() async throws {
        let f = try Fixture()
        f.appState.sessions = []
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1633-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = JobScheduler(
            appState: f.appState, sessionService: SessionService(store: JSONStore(directory: root), appState: f.appState))
        var job = JobConfig(
            name: "j", workspace: "w", repo: "o/r", prompts: ["first", " second "], schedule: .interval(seconds: 60),
            agentRuntime: .sdk)
        scheduler.jobsProvider = { [job] }
        scheduler.devRootProvider = { root.path }
        scheduler.sdkRuntimeProvider = { SDKRuntimeSettings(enabled: true) }
        let runner = f.runner()
        scheduler.sdkJobs = runner
        let appState = f.appState
        let runtime = f.runtime
        scheduler.launchJob = { job, _, chosen, _ in
            let session = Session(
                name: "job-j", kind: .job, agentRuntime: chosen, jobPrompts: SDKJobRunner.prompts(of: job))
            appState.sessions.append(session)
            runtime.attach(session.id)
            return JobLaunch(sessionID: session.id, terminalID: nil, runtime: chosen)
        }
        let id = try await scheduler.runNowReporting(job.id).sessionID

        // `crow job edit` while the run goes.
        job.prompts = ["edited", "prompts", "three"]
        scheduler.jobsProvider = { [job] }
        for index in 0..<2 {
            try await f.emit(.turnStarted(AgentRuntimeTurnStarted(
                turnID: Runner.turnID(session: id, index: index), status: .running)))
            try await f.emitTurnEnd(session: id, index: index)
            await runner.advance(id)
        }
        #expect(f.sentTexts() == ["first", "second"])
        #expect(f.completed.ids == [id], "two prompts, two turns, done")
    }

    @Test("a failed turn ends delivery and leaves the session active; the run isn't adopted again")
    func failedTurnStopsDelivery() async throws {
        let f = try Fixture()
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        try await f.startTurn(0)
        try await f.endTurn(0, .failed, failure: AgentRuntimeFailure(failureClass: .providerError, message: "500"))
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["Say one"])
        #expect(f.completed.ids.isEmpty)
        #expect(f.appState.sessions.first?.status == .active)
        #expect(!runner.isWatching(f.id))
        #expect(!runner.adopt(f.id), "settled in this process")
    }

    @Test("a turn the operator interrupted ends delivery too")
    func interruptedTurnStopsDelivery() async throws {
        let f = try Fixture()
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        try await f.runTurn(0)
        await runner.advance(f.id)
        try await f.runTurn(1, .interrupted)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["Say one", "Say two"])
        #expect(f.completed.ids.isEmpty)
        #expect(f.appState.sessions.first?.status == .active)
    }

    @Test("a pending approval pauses the run until it is answered; nothing answers it")
    func pendingRequestPauses() async throws {
        let f = try Fixture(prompts: ["one", "two"])
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        let turn0 = Runner.turnID(session: f.id, index: 0)
        try await f.startTurn(0)
        let request = AgentRuntimeRequest(
            requestID: "request:claude:toolu_a", turnID: turn0, kind: .command, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: Recovery.timestamp(Date()),
            toolName: "Bash")
        try await f.emit(.requestOpened(request))
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["one"])
        #expect(f.runtime.responded.isEmpty, "never auto-declined")

        var answered = request
        answered.status = .resolved
        try await f.emit(.requestResolved(answered))
        try await f.endTurn(0, .completed)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["one", "two"])
    }

    @Test("a turn the operator started after the job's last one holds the next prompt")
    func operatorTurnHoldsTheNextPrompt() async throws {
        let f = try Fixture(prompts: ["one", "two"])
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        try await f.runTurn(0)
        try await f.startTurn(id: "turn:claude:operator")
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["one"])
        try await f.endTurn(id: "turn:claude:operator", .completed)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["one", "two"])
    }

    @Test("a turn cut by a runner exit waits for recovery, then follows its continuation")
    func cutTurnFollowsRecovery() async throws {
        let f = try Fixture(prompts: ["one", "two"])
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        let turn0 = Runner.turnID(session: f.id, index: 0)
        try await f.startTurn(0)
        try await f.endTurn(0, .failed, failure: Self.cut)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["one"], "recovery hasn't decided: wait")
        #expect(runner.isWatching(f.id))

        let continuation = Recovery.continuationTurnID(cutTurnID: turn0)
        try await f.startTurn(id: continuation)
        try await f.endTurn(id: continuation, .completed)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["one", "two"])
    }

    @Test("a cut turn recovery posted its notice for ends delivery")
    func cutTurnWithNoticeStops() async throws {
        let f = try Fixture(prompts: ["one", "two"])
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        let turn0 = Runner.turnID(session: f.id, index: 0)
        try await f.startTurn(0)
        try await f.endTurn(0, .failed, failure: Self.cut)
        _ = try await f.store.append(
            session: f.id, events: [],
            command: AgentCommand(id: Recovery.noticeCommandID(cutTurnID: turn0), type: "restart_notice", sessionID: f.id))
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["one"])
        #expect(!runner.isWatching(f.id))
        #expect(f.appState.sessions.first?.status == .active)
    }

    @Test("nothing is sent before crowd is ready; the first prompt goes once it is")
    func notReadySendsNothing() async throws {
        let f = try Fixture()
        let runner = f.runner(ready: false)
        await runner.begin(sessionID: f.id)
        #expect(f.runtime.sent.isEmpty)
        #expect(f.runtime.starts.isEmpty)
        for task in runner.markReady() { await task.value }
        #expect(f.sentTexts() == ["Say one"])
    }

    @Test("no runner: the run starts one, then sends; a runner still connecting is waited for")
    func startsAStoppedRunner() async throws {
        let f = try Fixture()
        f.runtime.detach(f.id, state: .stopped)
        f.runtime.attachOnStart = true
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        #expect(f.runtime.starts == [f.id])
        #expect(f.sentTexts() == ["Say one"])

        try await f.runTurn(0)
        f.runtime.detach(f.id, state: .reconnecting)
        await runner.advance(f.id)
        #expect(f.runtime.starts == [f.id], "a reconnecting runner is never started over")
        #expect(f.sentTexts() == ["Say one"])
        f.runtime.attach(f.id)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["Say one", "Say two"])
    }

    @Test("a refused send is tried again on the next pass, under the same id")
    func refusedSendRetries() async throws {
        let f = try Fixture()
        f.runtime.loseNextAcks(1)
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        #expect(try await f.store.receipt(commandID: Runner.commandID(session: f.id, index: 0)) == nil)
        await runner.advance(f.id)
        let id = Runner.messageUUID(session: f.id, index: 0)
        #expect(f.runtime.attempts == [id, id])
        #expect(f.sentTexts() == ["Say one"])
        #expect(try await f.store.receipt(commandID: Runner.commandID(session: f.id, index: 0))?.status == .accepted)
    }

    @Test("a run older than the max watch duration is dropped, not resumed")
    func maxDurationDropsTheRun() async throws {
        let f = try Fixture(createdAt: Date().addingTimeInterval(-7200))
        let runner = f.runner(maxWatchDuration: 3600)
        #expect(runner.adopt(f.id))
        await runner.advance(f.id)
        #expect(f.runtime.sent.isEmpty)
        #expect(!runner.isWatching(f.id))
        #expect(f.appState.sessions.first?.status == .active)
    }

    @Test("a session moved back to the terminal stops delivery")
    func leftTheSDKRuntime() async throws {
        let f = try Fixture()
        let runner = f.runner()
        await runner.begin(sessionID: f.id)
        f.appState.sessions[0].agentRuntime = .terminal
        try await f.runTurn(0)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["Say one"])
        #expect(!runner.isWatching(f.id))
    }

    @Test("only active SDK job sessions with prompts are adopted")
    func whatIsAdopted() {
        func session(_ kind: SessionKind = .job, _ status: SessionStatus = .active, _ runtime: AgentRuntime = .sdk,
                     prompts: [String]? = ["p"]) -> Session {
            Session(name: "s", status: status, kind: kind, agentRuntime: runtime, jobPrompts: prompts)
        }
        #expect(Runner.shouldAdopt(session()))
        #expect(!Runner.shouldAdopt(session(.work)))
        #expect(!Runner.shouldAdopt(session(.job, .completed)))
        #expect(!Runner.shouldAdopt(session(.job, .active, .terminal)))
        #expect(!Runner.shouldAdopt(session(prompts: nil)))
        #expect(!Runner.shouldAdopt(session(prompts: [])))
    }

    // MARK: - The scheduler

    @Test("a job run on the SDK: no terminal, the first prompt sent, agent_runtime sdk")
    func schedulerLaunchesAnSDKRun() async throws {
        let f = try Fixture()
        f.appState.sessions = []
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1633-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SessionService(store: JSONStore(directory: root), appState: f.appState)
        let scheduler = JobScheduler(appState: f.appState, sessionService: service)
        let job = JobConfig(
            name: "sdk-job-check", workspace: "w", repo: "o/r", prompts: ["Say one", "Say two"],
            schedule: .interval(seconds: 86400), agentRuntime: .sdk)
        scheduler.jobsProvider = { [job] }
        scheduler.devRootProvider = { root.path }
        scheduler.sdkRuntimeProvider = { SDKRuntimeSettings(enabled: true) }
        scheduler.sdkJobs = f.runner()
        var launchedOn: [AgentRuntime] = []
        let appState = f.appState
        let runtime = f.runtime
        scheduler.launchJob = { job, _, chosen, _ in
            launchedOn.append(chosen)
            // As `JobRunner` makes it: no terminal, the prompts kept.
            let session = Session(
                name: "job-sdk", kind: .job, agentKind: .claudeCode, agentRuntime: chosen,
                jobPrompts: SDKJobRunner.prompts(of: job))
            appState.sessions.append(session)
            runtime.attach(session.id)
            return JobLaunch(sessionID: session.id, terminalID: nil, runtime: chosen)
        }

        let launch = try await scheduler.runNowReporting(job.id)
        #expect(launchedOn == [.sdk])
        #expect(launch.runtime == .sdk)
        #expect(launch.terminalID == nil)
        #expect(f.runtime.sent.map(\.text) == ["Say one"])
        #expect(f.runtime.sent.first?.session == launch.sessionID)
        #expect(scheduler.sdkJobs?.isWatching(launch.sessionID) == true)
    }

    /// crow#1875: the scheduler chooses the runtime for the job agent and
    /// hands that agent to the launch, so a Codex job's SDK run is a Codex
    /// session, in the jobs mode: never approvals off with full access.
    @Test("a Codex job's SDK run: the job agent is passed through, in the jobs mode")
    func schedulerLaunchesACodexSDKRun() async throws {
        let f = try Fixture()
        f.appState.sessions = []
        f.appState.agentsByKind = [SessionKind.job.rawValue: .codex]
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1875-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SessionService(store: JSONStore(directory: root), appState: f.appState)
        let scheduler = JobScheduler(appState: f.appState, sessionService: service)
        let job = JobConfig(
            name: "codex-job-check", workspace: "w", repo: "o/r", prompts: ["Say one"],
            schedule: .interval(seconds: 86400), agentRuntime: .sdk)
        scheduler.jobsProvider = { [job] }
        scheduler.devRootProvider = { root.path }
        scheduler.sdkRuntimeProvider = { SDKRuntimeSettings(enabled: true) }
        scheduler.sdkJobs = f.runner()
        var launched: [(AgentRuntime, AgentKind)] = []
        let appState = f.appState
        let runtime = f.runtime
        scheduler.launchJob = { job, _, chosen, agent in
            launched.append((chosen, agent))
            guard chosen == .sdk else { return nil }
            let session = Session(
                name: "job-codex", kind: .job, agentKind: agent, agentRuntime: chosen,
                jobPrompts: SDKJobRunner.prompts(of: job))
            appState.sessions.append(session)
            runtime.attach(session.id)
            return JobLaunch(sessionID: session.id, terminalID: nil, runtime: chosen)
        }

        // No host check yet: the run goes to a terminal, on Codex still.
        await #expect(throws: JobScheduler.RunNowError.launchFailed) { _ = try await scheduler.runNowReporting(job.id) }
        #expect(launched.map(\.0) == [.terminal] && launched.map(\.1) == [.codex])

        // crowd's first check, still running (crow#1875 review round 3): the
        // run waits for its answer rather than read "not checked yet" as
        // "can't start".
        let ready = Self.codexHost()
        service.sdkHostCheck = { ready }
        launched = []
        let early = try await scheduler.runNowReporting(job.id)
        #expect(launched.map(\.0) == [.sdk] && launched.map(\.1) == [.codex])
        #expect(early.runtime == .sdk)

        // The session service's host check, as crowd wires it.
        service.sdkHostCheck = { nil }
        service.sdkHostStatus = { Self.codexHost() }
        launched = []
        let launch = try await scheduler.runNowReporting(job.id)
        #expect(launched.map(\.0) == [.sdk] && launched.map(\.1) == [.codex])
        #expect(launch.runtime == .sdk)
        #expect(f.runtime.sent.map(\.text).last == "Say one")
    }

    /// crow#1875: `JobRunner` makes an SDK run's session with the job agent
    /// it was handed, in the jobs mode (`auto` while
    /// `jobsAutoPermissionMode` is on, else `default`), never `dontAsk`.
    @Test("an SDK job session is created on the agent it was handed, in the jobs mode")
    func sdkJobSessionTakesTheAgentAndTheJobsMode() {
        let job = JobConfig(
            name: "codex job", workspace: "w", repo: "o/r", prompts: ["Say one", " ", "Say two"],
            schedule: .interval(seconds: 86400), agentRuntime: .sdk)
        for agent in [AgentKind.codex, .claudeCode] {
            for (auto, mode) in [(true, "auto"), (false, "default")] {
                let session = JobRunner.sdkSession(job, name: "job-x", agent: agent, jobsAutoPermissionMode: auto)
                #expect(session.agentKind == agent && session.agentRuntime == .sdk && session.kind == .job)
                #expect(session.agentPermissionMode == mode)
                #expect(session.agentPermissionMode != "dontAsk" && session.agentPermissionMode != "bypassPermissions")
                #expect(session.jobPrompts == SDKJobRunner.prompts(of: job))
            }
        }
    }

    /// crow#2039: the operator's choice puts an OpenCode run in `auto`,
    /// whatever the jobs setting says.
    @Test("an OpenCode job the operator lets run without asking is created in auto")
    func sdkJobSessionWithoutAsking() {
        let job = JobConfig(
            name: "open", workspace: "w", repo: "o/r", prompts: ["Say one"], schedule: .interval(seconds: 86400),
            agentRuntime: .sdk)
        for auto in [true, false] {
            let session = JobRunner.sdkSession(
                job, name: "job-x", agent: .openCode, jobsAutoPermissionMode: auto, withoutAsking: true)
            #expect(session.agentPermissionMode == "auto")
        }
        #expect(JobRunner.sdkSession(job, name: "job-x", agent: .openCode, jobsAutoPermissionMode: false)
            .agentPermissionMode == "default")
    }

    /// crow#2039: an OpenCode job's session stays on the SDK after a crash
    /// loop, stopped. The next prompt would start its runner again, so the run
    /// ends as failed instead, once, and the session stays for the operator.
    @Test("a run whose runner the crash limit stopped ends as failed, and starts nothing again")
    func crashStoppedRunEnds() async throws {
        let f = try Fixture()
        f.appState.sessions[0].agentKind = .openCode
        let runner = f.runner()
        var ended: [JobRunEnd] = []
        runner.onRunEnded = { _, end in ended.append(end) }
        await runner.begin(sessionID: f.id)
        try await f.runTurn(0)
        f.runtime.detach(f.id, state: .stopped)
        f.appState.sessions[0].agentCrashStoppedAt = Date()
        await runner.advance(f.id)
        await runner.advance(f.id)
        #expect(f.runtime.starts.isEmpty)
        #expect(f.sentTexts() == ["Say one"])
        #expect(ended.count == 1 && ended.first?.failed == true)
        #expect(ended.first?.detail?.contains("kept failing") == true)
        #expect(!runner.isWatching(f.id))
        #expect(f.completed.ids.isEmpty, "it isn't marked completed")
        #expect(f.appState.sessions[0].status == .active)
    }

    @Test("with the flag off the same job runs in a terminal")
    func schedulerFallsBackToTheTerminal() async throws {
        let f = try Fixture()
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1633-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SessionService(store: JSONStore(directory: root), appState: f.appState)
        let scheduler = JobScheduler(appState: f.appState, sessionService: service)
        let job = JobConfig(
            name: "sdk-job-check", workspace: "w", repo: "o/r", prompts: ["Say one"],
            schedule: .interval(seconds: 86400), agentRuntime: .sdk)
        scheduler.jobsProvider = { [job] }
        scheduler.devRootProvider = { root.path }
        scheduler.sdkRuntimeProvider = { SDKRuntimeSettings(enabled: false) }
        scheduler.sdkJobs = f.runner()
        var launchedOn: [AgentRuntime] = []
        scheduler.launchJob = { _, _, chosen, _ in
            launchedOn.append(chosen)
            return nil
        }
        await #expect(throws: JobScheduler.RunNowError.launchFailed) { _ = try await scheduler.runNowReporting(job.id) }
        #expect(launchedOn == [.terminal])
    }

    @Test("a run set aside with no end time waits, over a restart too, and goes on when that ends")
    func heldRunWaits() async throws {
        // Older than the time limit, so only the hold's end keeps it eligible.
        let f = try Fixture(prompts: ["one", "two"], createdAt: Date().addingTimeInterval(-13 * 3600))
        _ = try await f.store.append(
            session: f.id, events: [],
            command: AgentCommand(id: Runner.commandID(session: f.id, index: 0), type: "job_prompt", sessionID: f.id))
        try await f.runTurn(0)
        let snooze = SessionSnoozeController(appState: f.appState, store: nil)
        try snooze.pause(sessionID: f.id)
        for runner in [f.runner(), f.runner()] {
            runner.adopt(f.id)
            await runner.advance(f.id)
            #expect(runner.isWatching(f.id))
        }
        #expect(f.runtime.sent.isEmpty && f.completed.ids.isEmpty)

        try snooze.unsnooze(sessionID: f.id)
        let runner = f.runner()
        runner.adopt(f.id)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["two"])
    }

    @Test("one snoozed until a time goes on")
    func timedSnoozeDoesNotHold() async throws {
        let f = try Fixture(prompts: ["one", "two"])
        let snooze = SessionSnoozeController(appState: f.appState, store: nil)
        try snooze.snooze(sessionID: f.id, until: Date().addingTimeInterval(3600), wakeOn: [])
        let runner = f.runner()
        runner.adopt(f.id)
        await runner.advance(f.id)
        #expect(f.sentTexts() == ["one"])
    }

    @Test("after a restart the tick adopts an SDK job session and delivers its next prompt once ready")
    func schedulerAdoptsAfterRestart() async throws {
        let f = try Fixture(prompts: ["one", "two"])
        // The previous crowd sent prompt 1, and its turn completed.
        _ = try await f.store.append(
            session: f.id, events: [],
            command: AgentCommand(id: Runner.commandID(session: f.id, index: 0), type: "job_prompt", sessionID: f.id))
        try await f.runTurn(0)

        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1633-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SessionService(store: JSONStore(directory: root), appState: f.appState)
        let scheduler = JobScheduler(appState: f.appState, sessionService: service)
        let runner = f.runner(ready: false)
        scheduler.sdkJobs = runner
        scheduler.tick()
        #expect(runner.isWatching(f.id), "adopted without a managed terminal")
        #expect(f.runtime.sent.isEmpty, "nothing before the runners are reattached")

        for task in runner.markReady() { await task.value }
        let deadline = Date().addingTimeInterval(5)
        while f.runtime.sent.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(f.runtime.sent.map(\.text) == ["two"])
        #expect(f.runtime.sent.first?.commandID == Runner.messageUUID(session: f.id, index: 1))
    }
}
