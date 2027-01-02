import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowIPC
@testable import CrowEngine

/// The SDK session status publisher (#1621): what it writes into the hook
/// state and `store.json`, the hold before leaving `working` on an injected
/// clock, the coalesced broadcast, the fallback to the terminal, and
/// following a real (in-memory) event store through its cold load and its
/// committed batches.
@Suite("SDK session status publisher")
@MainActor
struct RuntimeSessionStatusPublisherTests {
    final class Clock: @unchecked Sendable {
        var now = RuntimeSessionStatus.parseTimestamp("2026-12-08T20:00:00.000Z")!
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return _value }
        func bump() { lock.lock(); _value += 1; lock.unlock() }
    }

    struct World {
        let appState: AppState
        let store: JSONStore
        let publisher: RuntimeSessionStatusPublisher
        let clock: Clock
        let broadcasts: Counter
        let session: Session
        var wakes: () -> [Date]
    }

    final class Wakes { var dates: [Date] = [] }

    static func world(
        runtime: AgentRuntime = .sdk, runner: RuntimeRunnerPhase = .live,
        runnerPhase: (@MainActor (UUID) -> RuntimeRunnerPhase)? = nil
    ) -> World {
        let appState = AppState()
        let session = Session(name: "sdk work", agentRuntime: runtime)
        appState.sessions = [session]
        let store = JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-runtime-status-\(UUID().uuidString)"))
        store.mutate { $0.sessions = [session] }
        let clock = Clock()
        let broadcasts = Counter()
        let wakes = Wakes()
        let publisher = RuntimeSessionStatusPublisher(
            appState: appState, store: store,
            runnerPhase: runnerPhase ?? { _ in runner },
            now: { clock.now },
            broadcast: CoalescedBroadcast(interval: 0, now: { clock.now }, send: { broadcasts.bump() }),
            wake: { _, date in wakes.dates.append(date) })
        return World(
            appState: appState, store: store, publisher: publisher, clock: clock, broadcasts: broadcasts,
            session: session, wakes: { wakes.dates })
    }

    static func event(_ session: UUID, _ body: AgentRuntimeEventBody, at: String = "2026-12-08T20:00:00.000Z")
        -> AgentRuntimeEvent {
        AgentRuntimeEvent(sessionID: session, at: at, body: body)
    }

    /// Folds `bodies` into a projection state, as the store would.
    static func project(_ session: UUID, _ bodies: [AgentRuntimeEventBody], into state: inout AgentProjectionState) {
        AgentProjection.apply(bodies.map { event(session, $0) }, to: &state)
    }

    static func approval(_ id: String, createdAt: String = "2026-12-08T20:00:03.000Z") -> AgentRuntimeRequest {
        AgentRuntimeRequest(
            requestID: id, turnID: "turn:1", kind: .command, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: createdAt, toolName: "Bash")
    }

    static func feed(_ w: World, _ state: AgentProjectionState) {
        w.publisher.hold(w.session.id, status: state.status, highWater: state.highWater,
                         pendingRequests: state.pendingRequests)
        w.publisher.refresh(sessionID: w.session.id)
    }

    // MARK: - What a refresh writes

    @Test("a running turn publishes working, and a pending approval waits with attention")
    func workingThenWaiting() {
        let w = Self.world()
        var state = AgentProjectionState(sessionID: w.session.id)
        Self.project(w.session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .itemUpserted(AgentRuntimeItem(
                itemID: "item:bash", turnID: "turn:1", kind: .toolCall, status: .running,
                toolName: "Bash", toolKind: .command, input: .object(["command": .string("swift test")]))),
        ], into: &state)
        Self.feed(w, state)

        let hook = w.appState.hookState(for: w.session.id)
        #expect(hook.activityState == .working)
        #expect(hook.pendingNotification == nil)
        #expect(hook.runtimeStatus?.doingNow == "Running swift")

        Self.project(w.session.id, [.requestOpened(Self.approval("req:1"))], into: &state)
        Self.feed(w, state)
        #expect(hook.activityState == .waiting)
        #expect(hook.pendingNotification?.notificationType == "permission_prompt")
        #expect(hook.pendingNotification?.timestamp
            == RuntimeSessionStatus.parseTimestamp("2026-12-08T20:00:03.000Z"))
        #expect(hook.runtimeStatus?.agentState == .waitingPermission)

        // The color subset is persisted, as the hook handler does it.
        let persisted = w.store.data.hookStates?[w.session.id.uuidString]
        #expect(persisted?.activityState == .waiting)
        #expect(persisted?.pendingNotification?.notificationType == "permission_prompt")
    }

    @Test("doing_now changes are not written to store.json")
    func doingNowIsNotPersisted() {
        let w = Self.world()
        var state = AgentProjectionState(sessionID: w.session.id)
        Self.project(w.session.id, [.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running))],
                     into: &state)
        Self.feed(w, state)
        let firstWrite = w.store.data.hookStates?[w.session.id.uuidString]
        #expect(firstWrite?.activityState == .working)
        // Clear the persisted row, then change only what the agent is doing.
        w.store.mutate { $0.hookStates = [:] }
        Self.project(w.session.id, [
            .itemDelta(AgentRuntimeItemDelta(itemID: "item:r", turnID: "turn:1", stream: .thinking, text: "hm")),
        ], into: &state)
        Self.feed(w, state)
        #expect(w.appState.hookState(for: w.session.id).runtimeStatus?.doingNow == "Thinking")
        #expect(w.store.data.hookStates?[w.session.id.uuidString] == nil)
    }

    @Test("leaving working is held for 2 s, then published at the wake")
    func holdThenWake() {
        let w = Self.world()
        var state = AgentProjectionState(sessionID: w.session.id)
        Self.project(w.session.id, [.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running))],
                     into: &state)
        Self.feed(w, state)
        Self.project(w.session.id, [.turnCompleted(AgentRuntimeTurnCompleted(
            turnID: "turn:1", status: .completed,
            usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10))],
            into: &state)
        Self.feed(w, state)

        let hook = w.appState.hookState(for: w.session.id)
        #expect(hook.activityState == .working)
        #expect(w.wakes() == [w.clock.now.addingTimeInterval(2)])

        w.clock.advance(2)
        w.publisher.refresh(sessionID: w.session.id)
        #expect(hook.activityState == .done)
        #expect(hook.runtimeStatus?.agentState == .idle)
        #expect(w.store.data.hookStates?[w.session.id.uuidString]?.activityState == .done)
    }

    @Test("a queued run starting inside the hold never publishes done")
    func queuedRunKeepsWorking() {
        let w = Self.world()
        var state = AgentProjectionState(sessionID: w.session.id)
        var published: [AgentActivityState] = []
        func feed() {
            Self.feed(w, state)
            published.append(w.appState.hookState(for: w.session.id).activityState)
        }
        Self.project(w.session.id, [.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running))],
                     into: &state)
        feed()
        Self.project(w.session.id, [.turnCompleted(AgentRuntimeTurnCompleted(
            turnID: "turn:1", status: .completed,
            usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10))],
            into: &state)
        feed()
        w.clock.advance(0.4)
        Self.project(w.session.id, [.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:2", status: .running))],
                     into: &state)
        feed()
        w.clock.advance(1.6)
        w.publisher.refresh(sessionID: w.session.id)  // the hold's wake
        published.append(w.appState.hookState(for: w.session.id).activityState)
        #expect(published == [.working, .working, .working, .working])
    }

    @Test("a runtime usage limit sets usage_limit, and a new run clears it")
    func usageLimit() {
        let w = Self.world()
        var state = AgentProjectionState(sessionID: w.session.id)
        Self.project(w.session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:1", status: .failed,
                failure: AgentRuntimeFailure(
                    failureClass: .usageLimit, message: "You've hit your limit",
                    resetAt: "2026-12-08T23:00:00.000Z"),
                usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10)),
        ], into: &state)
        Self.feed(w, state)

        let hook = w.appState.hookState(for: w.session.id)
        #expect(hook.runtimeStatus?.agentState == .usageLimited)
        #expect(hook.usageLimit?.source == .runtime)
        #expect(hook.usageLimit?.resetsAt == RuntimeSessionStatus.parseTimestamp("2026-12-08T23:00:00.000Z"))
        #expect(hook.usageLimit?.message == "You've hit your limit")
        // Looked at again when the limit lifts.
        #expect(w.wakes().contains(RuntimeSessionStatus.parseTimestamp("2026-12-08T23:00:00.000Z")!))

        Self.project(w.session.id, [.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:2", status: .running))],
                     into: &state)
        Self.feed(w, state)
        #expect(hook.usageLimit == nil)
        #expect(hook.runtimeStatus?.agentState == .working)
    }

    @Test("a runner state change is published at once")
    func runnerChange() {
        final class Phase: @unchecked Sendable { var value = RuntimeRunnerPhase.starting }
        let phase = Phase()
        let w = Self.world(runnerPhase: { _ in phase.value })
        w.publisher.refreshAll()
        let hook = w.appState.hookState(for: w.session.id)
        #expect(hook.runtimeStatus?.agentState == .starting)
        phase.value = .live
        w.publisher.refresh(sessionID: w.session.id)
        #expect(hook.runtimeStatus?.agentState == .idle)
        phase.value = .gone
        w.publisher.refresh(sessionID: w.session.id)
        #expect(hook.runtimeStatus?.agentState == .exited)
        #expect(hook.activityState == .idle)
    }

    @Test("a parked session with no runner reads idle, never exited; completed or archived it is exited again (crow#1818)")
    func parkedReadsIdle() {
        final class Phase: @unchecked Sendable { var value = RuntimeRunnerPhase.live }
        let phase = Phase()
        let w = Self.world(runnerPhase: { _ in phase.value })
        var state = AgentProjectionState(sessionID: w.session.id)
        Self.project(w.session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:1", status: .completed,
                usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10)),
        ], into: &state)
        Self.feed(w, state)
        let hook = w.appState.hookState(for: w.session.id)

        // The reaper marks the park, then stops the runner.
        w.appState.sessions[0].agentParkedAt = w.clock.now
        phase.value = .gone
        w.publisher.refresh(sessionID: w.session.id)
        #expect(hook.runtimeStatus?.runner == .parked)
        #expect(hook.runtimeStatus?.agentState == .idle)
        #expect(hook.runtimeStatus?.runnerIsLive == false)
        #expect(hook.runtimeStatus?.agentTakesInput == true)

        // A runner starting for the next message reads as its own phase.
        phase.value = .starting
        w.publisher.refresh(sessionID: w.session.id)
        #expect(hook.runtimeStatus?.agentState == .starting)

        for status in [SessionStatus.completed, .archived] {
            w.appState.sessions[0].status = status
            phase.value = .gone
            w.publisher.refresh(sessionID: w.session.id)
            #expect(hook.runtimeStatus?.agentState == .exited, "\(status)")
        }
        #expect(RuntimeSessionStatusPublisher.phase(.live, session: w.appState.sessions[0]) == .live)
    }

    /// A page shows "Task complete" when `done` comes back after anything
    /// else, so typing must not pass through `starting`.
    @Test("the agent typing starts, and its next park, leave a parked session's status as it was")
    func typingChangesNoStatus() {
        final class Runner: @unchecked Sendable { var info = AgentRunnerInfo.stopped }
        let runner = Runner()
        let w = Self.world(runnerPhase: { _ in RuntimeRunnerPhase(runner.info) })
        var state = AgentProjectionState(sessionID: w.session.id)
        Self.project(w.session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:1", status: .completed,
                usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10)),
            .sessionEnded(AgentRuntimeSessionEnded(reason: .stopped)),
        ], into: &state)
        Self.feed(w, state)
        w.clock.advance(60)
        w.appState.sessions[0].agentParkedAt = w.clock.now
        w.publisher.refresh(sessionID: w.session.id)
        let hook = w.appState.hookState(for: w.session.id)
        #expect(hook.runtimeStatus?.runner == .parked)
        let activity = hook.activityState
        let session = w.appState.sessions[0]
        for info in [
            AgentRunnerInfo(state: .starting, connected: false, warmed: true),
            AgentRunnerInfo(state: .running, connected: true, turnState: "idle", warmed: true),
            AgentRunnerInfo(state: .stopping, connected: true, warmed: true), .stopped,
        ] {
            runner.info = info
            if info.state == .stopped {
                Self.project(w.session.id, [.sessionEnded(AgentRuntimeSessionEnded(reason: .stopped))], into: &state)
                Self.feed(w, state)
            }
            w.publisher.refresh(sessionID: w.session.id)
            #expect(hook.activityState == activity, "\(info.state)")
            #expect(hook.runtimeStatus?.agentState == .idle, "\(info.state)")
            #expect(hook.runtimeStatus?.runner == (info.state == .running ? .live : .parked), "\(info.state)")
        }
        #expect(w.appState.sessions[0].status == session.status)
        #expect(w.appState.sessions[0].updatedAt == session.updatedAt)
        #expect(RuntimeRunnerPhase(AgentRunnerInfo(state: .starting, connected: false)) == .starting)
    }

    @Test("a session that fell back to the terminal gets idle once, then hooks drive it")
    func fallbackRetires() {
        let w = Self.world()
        var state = AgentProjectionState(sessionID: w.session.id)
        Self.project(w.session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .requestOpened(Self.approval("req:1")),
        ], into: &state)
        Self.feed(w, state)
        let hook = w.appState.hookState(for: w.session.id)
        #expect(hook.activityState == .waiting)

        w.appState.sessions[0].agentRuntime = .terminal
        w.publisher.refresh(sessionID: w.session.id)
        #expect(hook.runtimeStatus == nil)
        #expect(hook.activityState == .idle)
        #expect(hook.pendingNotification == nil)
        #expect(w.store.data.hookStates?[w.session.id.uuidString]?.activityState == .idle)
    }

    @Test("nothing is published before start(), then everything is")
    func waitsForStart() {
        let appState = AppState()
        let session = Session(name: "sdk", agentRuntime: .sdk)
        appState.sessions = [session]
        appState.hookState(for: session.id).activityState = .working  // as store.json left it
        let publisher = RuntimeSessionStatusPublisher(
            appState: appState,
            store: JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-runtime-status-\(UUID().uuidString)")),
            runnerPhase: { _ in .live },
            broadcast: CoalescedBroadcast(send: {}), wake: { _, _ in }, waitFor: [.runners])
        var state = AgentProjectionState(sessionID: session.id)
        Self.project(session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:1", status: .completed,
                usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10)),
        ], into: &state)
        publisher.hold(session.id, status: state.status, highWater: state.highWater, pendingRequests: [])
        publisher.refresh(sessionID: session.id)
        #expect(appState.hookState(for: session.id).runtimeStatus == nil)
        #expect(appState.hookState(for: session.id).activityState == .working)
        // What get-session and the PR gates read meanwhile: not known yet,
        // never `exited`.
        #expect(AgentStateReport.publishedRuntimeStatus(for: session, appState: appState) == nil)
        #expect(AgentStateReport.runtimeStatus(for: session, appState: appState).agentState == .starting)

        #expect(!appState.runtimeStatusPublishing)

        publisher.start()
        #expect(appState.hookState(for: session.id).activityState == .done)
        #expect(AgentStateReport.runtimeStatus(for: session, appState: appState).agentState == .idle)
        #expect(appState.runtimeStatusPublishing)

        // A session created on the SDK after this, never started: no runner,
        // no events, nothing published. It has no runner, not "not known".
        let created = Session(name: "sdk later", agentRuntime: .sdk)
        appState.sessions.append(created)
        #expect(AgentStateReport.runtimeStatus(for: created, appState: appState).agentState == .exited)
    }

    @Test("terminal sessions are never touched")
    func terminalSessionsUntouched() {
        let w = Self.world(runtime: .terminal)
        w.appState.hookState(for: w.session.id).activityState = .working
        w.publisher.refreshAll()
        #expect(w.appState.hookState(for: w.session.id).activityState == .working)
        #expect(w.appState.hookState(for: w.session.id).runtimeStatus == nil)
        #expect(w.broadcasts.value == 0)
    }

    // MARK: - Broadcast

    @Test("broadcasts coalesce to one a second")
    func coalescing() async {
        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var _sends = 0
            private var _sleeps: [TimeInterval] = []
            var sends: Int { lock.lock(); defer { lock.unlock() }; return _sends }
            var sleeps: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _sleeps }
            func send() { lock.lock(); _sends += 1; lock.unlock() }
            func slept(_ t: TimeInterval) { lock.lock(); _sleeps.append(t); lock.unlock() }
        }
        let clock = Clock()
        let log = Log()
        let broadcast = CoalescedBroadcast(
            interval: 1, now: { clock.now }, sleep: { log.slept($0) }, send: { log.send() })
        broadcast.poke()
        clock.advance(0.25)
        broadcast.poke()
        broadcast.poke()  // already scheduled: no second deferred send
        for _ in 0..<50 where log.sends < 2 { await Task.yield() }
        #expect(log.sends == 2)
        #expect(log.sleeps == [0.75])
    }

    // MARK: - Following the event store

    static func append(
        _ store: AgentEventStore, _ session: UUID, _ bodies: [AgentRuntimeEventBody], from seq: Int64
    ) async throws {
        let inputs = bodies.enumerated().map { offset, body in
            AgentEventInput(
                eventID: AgentEventInput.eventID(runnerID: "runner-1", runnerSeq: seq + Int64(offset)),
                runnerID: "runner-1", event: event(session, body))
        }
        try await store.append(session: session, events: inputs)
    }

    func waitFor(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [String] = []
        func append(_ line: String) { lock.lock(); _all.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return _all }
    }

    /// A session left waiting on an approval when crowd stopped, as
    /// `store.json` restores it, with a publisher that waits for the runners
    /// and the cold load.
    static func restarted(
        logs: Lines = Lines(), waitFor: RuntimeSessionStatusPublisher.StartGates = [.runners, .coldLoad]
    ) -> (AppState, Session, RuntimeSessionStatusPublisher, Counter) {
        let appState = AppState()
        let session = Session(name: "sdk", agentRuntime: .sdk)
        appState.sessions = [session]
        let hook = appState.hookState(for: session.id)
        hook.activityState = .waiting
        hook.pendingNotification = HookNotification(
            message: "Waiting for approval: Bash", notificationType: "permission_prompt",
            timestamp: try! #require(RuntimeSessionStatus.parseTimestamp("2026-12-08T20:00:03.000Z")))
        let broadcasts = Counter()
        let publisher = RuntimeSessionStatusPublisher(
            appState: appState,
            store: JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-runtime-status-\(UUID().uuidString)")),
            runnerPhase: { _ in .live },
            broadcast: CoalescedBroadcast(interval: 0, send: { broadcasts.bump() }), wake: { _, _ in },
            waitFor: waitFor, log: { logs.append($0) })
        return (appState, session, publisher, broadcasts)
    }

    @Test("runners reattached before the cold load: nothing is published until the rows are in")
    func waitsForTheColdLoad() async throws {
        let (appState, session, publisher, broadcasts) = Self.restarted()
        let eventStore = try AgentEventStore.inMemory()
        try await Self.append(eventStore, session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .requestOpened(Self.approval("req:1")),
        ], from: 1)
        let hook = appState.hookState(for: session.id)
        let before = hook.pendingNotification

        // The supervisor's bootstrap wins the race. With no row yet, the
        // session would read as having no run (`idle`), and the browser would
        // fire "agent waiting" again when the cold load put it back.
        publisher.start()
        #expect(hook.runtimeStatus == nil)
        #expect(hook.activityState == .waiting)
        #expect(hook.pendingNotification == before)
        #expect(broadcasts.value == 0)
        #expect(AgentStateReport.runtimeStatus(for: session, appState: appState).agentState == .starting)

        let follow = Task.detached { await RuntimeSessionStatusPublisher.follow(eventStore, publisher: publisher) }
        await waitFor { hook.runtimeStatus != nil }
        #expect(hook.activityState == .waiting)
        #expect(hook.pendingNotification == before, "the same wait, never cleared and raised again")
        #expect(hook.runtimeStatus?.pendingRequest?.requestID == "req:1")
        await eventStore.close()
        await follow.value
    }

    @Test("the cold load before the runners: nothing is published until start()")
    func coldLoadThenStart() async throws {
        let (appState, session, publisher, _) = Self.restarted()
        let eventStore = try AgentEventStore.inMemory()
        try await Self.append(eventStore, session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .requestOpened(Self.approval("req:1")),
        ], from: 1)
        let hook = appState.hookState(for: session.id)
        let follow = Task.detached { await RuntimeSessionStatusPublisher.follow(eventStore, publisher: publisher) }
        // Let the cold load land; nothing may show for it yet.
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(hook.runtimeStatus == nil)

        publisher.start()
        #expect(hook.runtimeStatus?.pendingRequest?.requestID == "req:1")
        #expect(hook.activityState == .waiting)
        await eventStore.close()
        await follow.value
    }

    @Test("a failed cold load is logged, and publishing still starts")
    func coldLoadFailure() {
        struct Broken: Error, LocalizedError { var errorDescription: String? { "database disk image is malformed" } }
        let logs = Lines()
        let (appState, session, publisher, _) = Self.restarted(logs: logs)
        publisher.start()
        #expect(appState.hookState(for: session.id).runtimeStatus == nil)

        publisher.coldLoadFailed(Broken())
        #expect(logs.all.count == 1)
        #expect(logs.all.first?.contains("cold load failed") == true)
        #expect(logs.all.first?.contains("database disk image is malformed") == true)
        #expect(appState.hookState(for: session.id).runtimeStatus != nil)
    }

    @Test("a failed pending-requests read is logged, and the held requests stand")
    func pendingReadFailure() {
        struct Broken: Error, LocalizedError { var errorDescription: String? { "database is locked" } }
        let logs = Lines()
        let (appState, session, publisher, _) = Self.restarted(logs: logs, waitFor: [])
        var state = AgentProjectionState(sessionID: session.id)
        Self.project(session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .requestOpened(Self.approval("req:1")),
        ], into: &state)
        publisher.hold(session.id, status: state.status, highWater: state.highWater,
                       pendingRequests: [Self.approval("req:1")])
        publisher.pendingRequestsFailed(session: session.id, Broken())
        #expect(logs.all.count == 1)
        #expect(logs.all.first?.contains(session.id.uuidString) == true)
        #expect(logs.all.first?.contains("database is locked") == true)
        publisher.refresh(sessionID: session.id)
        #expect(appState.hookState(for: session.id).runtimeStatus?.pendingRequest?.requestID == "req:1")
    }

    @Test("following the store: the cold load, then every committed batch")
    func followsTheStore() async throws {
        let w = Self.world()
        let eventStore = try AgentEventStore.inMemory()
        // Before crowd follows: the cold load must pick this up.
        try await Self.append(eventStore, w.session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
        ], from: 1)

        let publisher = w.publisher
        let follow = Task.detached { await RuntimeSessionStatusPublisher.follow(eventStore, publisher: publisher) }
        let hook = w.appState.hookState(for: w.session.id)
        await waitFor { hook.activityState == .working }
        #expect(hook.activityState == .working)

        // After: each committed batch.
        try await Self.append(eventStore, w.session.id, [.requestOpened(Self.approval("req:1"))], from: 2)
        await waitFor { hook.activityState == .waiting }
        #expect(hook.pendingNotification?.notificationType == "permission_prompt")
        #expect(hook.runtimeStatus?.pendingRequest?.requestID == "req:1")

        var resolved = Self.approval("req:1")
        resolved.status = .resolved
        resolved.decision = .accept
        try await Self.append(eventStore, w.session.id, [.requestResolved(resolved)], from: 3)
        await waitFor { hook.activityState == .working }
        #expect(hook.pendingNotification == nil)
        #expect(hook.runtimeStatus?.pendingRequest == nil)

        await eventStore.close()
        await follow.value
    }
}
