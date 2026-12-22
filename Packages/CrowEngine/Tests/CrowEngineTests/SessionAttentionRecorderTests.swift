import Foundation
import Testing
import CrowCore
import CrowIPC
import CrowPersistence
@testable import CrowEngine

/// crow#1812: how often an SDK session needs the operator. The input route
/// reports every message, answer, approval and stop with its origin; only
/// the operator's (and MCP's) count as touches. No runner: the runtime is a
/// fake, and the recorder's clock is a test's.
@Suite("Session attention recorder (crow#1812)")
@MainActor
struct SessionAttentionRecorderTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { _now } }
        func advance(_ seconds: TimeInterval) { lock.withLock { _now = _now.addingTimeInterval(seconds) } }
    }

    struct Fixture {
        let base: AgentInputRouterTests.Fixture
        let recorder: SessionAttentionRecorder
        let clock: Clock
        var appState: AppState { base.appState }
        var router: AgentInputRouter { base.router }
        var runtime: FakeAgentRuntime { base.runtime }
        var sdk: Session { base.sdk }
        var term: Session { base.term }
        @MainActor var record: SessionAttention? { appState.sessions.first { $0.id == sdk.id }?.attention }
    }

    /// The router's fixture with a recorder on it. `started`: the SDK
    /// session already has a conversation, so its next message isn't the
    /// kickoff.
    static func fixture(started: Bool = true) -> Fixture {
        let base = AgentInputRouterTests.fixture()
        if started, let i = base.appState.sessions.firstIndex(where: { $0.id == base.sdk.id }) {
            base.appState.sessions[i].harnessConversationID = "conv-1"
        }
        let clock = Clock()
        let recorder = SessionAttentionRecorder(appState: base.appState, store: nil, now: { clock.now })
        base.router.attention = recorder
        return Fixture(base: base, recorder: recorder, clock: clock)
    }

    // MARK: - Origins

    @Test("Each origin maps to one source; only the operator's and MCP's are touches")
    func originSources() {
        for origin in AgentInputOrigin.allCases {
            let expected: AttentionSource = switch origin {
            case .operatorSend: .operator
            case .mcp: .mcp
            case .session: .session
            default: .automation
            }
            #expect(origin.attentionSource == expected, "\(origin.rawValue)")
            #expect(origin.attentionSource.isTouch == (origin == .operatorSend || origin == .mcp), "\(origin.rawValue)")
        }
        #expect(AgentInputOrigin.session.rawValue == "session")
        #expect(AgentInputOrigin.session.startsStoppedRunner, "a Manager's send starts a stopped runner, as before")
    }

    // MARK: - Messages

    @Test("An operator message counts as start, steer or queue by how it reached the agent")
    func messageKinds() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "idle")
        try await f.router.deliver(sessionID: f.sdk.id, text: "go", mode: .steer, origin: .operatorSend)
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.router.deliver(sessionID: f.sdk.id, text: "and this", mode: .steer, origin: .operatorSend)
        try await f.router.deliver(sessionID: f.sdk.id, text: "after", mode: .queue, origin: .operatorSend)
        let record = try #require(f.record)
        #expect(record.messagesStart == 1)
        #expect(record.messagesSteer == 1)
        #expect(record.messagesQueue == 1)
        #expect(record.touches == 3)
        #expect(record.firstTouchAt == f.clock.now)
    }

    @Test("A session's first message is its kickoff: recorded, never a touch")
    func kickoffIsNotATouch() async throws {
        let f = Self.fixture(started: false)
        f.runtime.attach(f.sdk.id)
        #expect(f.recorder.awaitsKickoff(sessionID: f.sdk.id))
        try await f.router.deliver(sessionID: f.sdk.id, text: "the ticket", origin: .workOnIssue)
        var record = try #require(f.record)
        #expect(record.kickoffAt == f.clock.now)
        #expect(record.touches == 0)
        #expect(record.isMeasured)
        #expect(!f.recorder.awaitsKickoff(sessionID: f.sdk.id))

        f.clock.advance(60)
        try await f.router.deliver(sessionID: f.sdk.id, text: "one more thing", origin: .operatorSend)
        record = try #require(f.record)
        #expect(record.touches == 1)
        #expect(record.kickoffAt == f.clock.now.addingTimeInterval(-60), "the kickoff stays put")
    }

    @Test("An operator's first message is the kickoff too")
    func operatorKickoff() async throws {
        let f = Self.fixture(started: false)
        f.runtime.attach(f.sdk.id)
        try await f.router.deliver(sessionID: f.sdk.id, text: "start", origin: .operatorSend)
        #expect(f.record?.isMeasured == true)
        #expect(f.record?.touches == 0)
    }

    @Test("start-agent's kickoff is marked once; a session with a conversation never gets one")
    func markKickoff() {
        let fresh = Self.fixture(started: false)
        fresh.recorder.markKickoff(sessionID: fresh.sdk.id)
        let at = fresh.clock.now
        fresh.clock.advance(5)
        fresh.recorder.markKickoff(sessionID: fresh.sdk.id)
        #expect(fresh.record?.kickoffAt == at)

        let started = Self.fixture()
        #expect(!started.recorder.awaitsKickoff(sessionID: started.sdk.id), "it already has a conversation")
        #expect(!started.recorder.awaitsKickoff(sessionID: started.term.id), "a terminal session is never counted")
    }

    @Test("Crow's own inputs are not touches", arguments: [
        AgentInputOrigin.autoRespond, .heldPrompt, .mergeNotice, .scheduledJob, .workOnIssue, .autoDispatch, .scratch,
        .quickAction,
    ])
    func automationDoesNotCount(origin: AgentInputOrigin) async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.router.deliver(sessionID: f.sdk.id, text: "x", mode: .steer, origin: origin)
        try await f.router.deliver(sessionID: f.sdk.id, text: "y", mode: .queue, origin: origin)
        _ = try await f.router.interrupt(sessionID: f.sdk.id, force: false, origin: origin)
        try await f.router.respond(
            sessionID: f.sdk.id, requestID: "r1", response: AgentRuntimeResponse(decision: .accept), touch: .approval,
            origin: origin)
        #expect(f.record == nil, "\(origin.rawValue) wrote a record")
    }

    @Test("Another session's send is tallied as session, never as a touch")
    func sessionSends() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.router.deliver(sessionID: f.sdk.id, text: "from the Manager", origin: .session)
        try await f.router.deliver(sessionID: f.sdk.id, text: "again", mode: .queue, origin: .session)
        let record = try #require(f.record)
        #expect(record.sessionSends == 2)
        #expect(record.touches == 0)
        #expect(record.firstTouchAt == nil)
    }

    @Test("An MCP input is a touch, and is tallied as via_mcp too")
    func mcpTouches() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.router.deliver(sessionID: f.sdk.id, text: "from the phone", origin: .mcp)
        try await f.router.respond(
            sessionID: f.sdk.id, requestID: "r1", response: AgentRuntimeResponse(decision: .accept), touch: .approval,
            origin: .mcp)
        try await f.router.deliver(sessionID: f.sdk.id, text: "from the browser", origin: .operatorSend)
        let record = try #require(f.record)
        #expect(record.touches == 3)
        #expect(record.viaMCP == 2)
        #expect(record.messagesSteer == 2)
        #expect(record.approvals == 1)
    }

    @Test("A refused message counts nothing")
    func refusalCountsNothing() async {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id)
        f.runtime.refuseNextSends(1)
        _ = try? await f.router.deliver(sessionID: f.sdk.id, text: "x", origin: .operatorSend)
        #expect(f.record == nil)
    }

    // MARK: - Answers, approvals, stops

    @Test("A question's answer, an approval, a Stop and a task stop each count by kind")
    func answersApprovalsStops() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.router.respond(
            sessionID: f.sdk.id, requestID: "q1",
            response: AgentRuntimeResponse(decision: .accept, answers: ["Size?": ["L"]]), touch: .answer, origin: .operatorSend)
        try await f.router.respond(
            sessionID: f.sdk.id, requestID: "a1", response: AgentRuntimeResponse(decision: .decline, feedback: "no"),
            touch: .approval, origin: .operatorSend)
        _ = try await f.router.interrupt(sessionID: f.sdk.id, force: false, origin: .operatorSend)
        _ = try await f.router.stopTask(sessionID: f.sdk.id, taskID: nil, origin: .operatorSend)
        f.runtime.taskStopOutcomes = [AgentTaskStopOutcome(taskID: "t1", stopped: true, status: "stopped")]
        _ = try await f.router.stopTask(sessionID: f.sdk.id, taskID: nil, origin: .operatorSend)
        let record = try #require(f.record)
        #expect(record.answers == 1)
        #expect(record.approvals == 1)
        #expect(record.stops == 2, "the interrupt, and the task stop that stopped something")
        #expect(record.touches == 4)
    }

    @Test("approve counts an approval, a form's answers and all; answer-question an answer (crow#1873 review)")
    func approveWithAFormIsAnApproval() async throws {
        let f = Self.fixture()
        var form = RuntimeFixtures.approval(
            "request:codex:th:call_m#elicitation-1", kind: .mcpElicitation, offered: [.accept, .decline, .cancel])
        form.questions = [AgentRuntimeQuestion(
            id: "team", question: "Which team?", multiSelect: false,
            options: [AgentRuntimeQuestionOption(label: "Platform"), AgentRuntimeQuestionOption(label: "Web")])]
        f.base.requests.set(f.sdk.id, [form])
        f.runtime.attach(f.sdk.id, turn: "running", pending: [form.requestID])
        let handlers = makeEngineAgentInputHandlers(inputRouter: f.router, mcpRateLimiter: MCPRateLimiter())
        _ = try await handlers["approve"]!([
            "session_id": .string(f.sdk.id.uuidString), "request_id": .string(form.requestID),
            "decision": .string("accept"), "answers": .object(["team": .string("Web")]),
        ])
        #expect(f.runtime.responded.last?.response.answers == ["team": ["Web"]], "the form's answers went out")
        let record = try #require(f.record)
        #expect(record.approvals == 1, "a form's Approve is an approval")
        #expect(record.answers == 0)
        #expect(record.touches == 1)
    }

    @Test("A Stop with no turn running is no touch")
    func idleStopCountsNothing() async throws {
        let f = Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "idle")
        #expect(try await f.router.interrupt(sessionID: f.sdk.id, force: false, origin: .operatorSend) == .idle)
        #expect(f.record == nil)
    }

    @Test("A quick action is counted where the operator clicked it")
    func quickActions() {
        let f = Self.fixture()
        f.recorder.noteInput(sessionID: f.sdk.id, .quickAction, source: .operator)
        f.recorder.noteInput(sessionID: f.sdk.id, .quickAction, source: .session)
        #expect(f.record?.quickActions == 1)
        #expect(f.record?.sessionSends == 1)
    }

    @Test("A terminal session's inputs are not counted")
    func terminalSessionsAreNotCounted() async throws {
        let f = Self.fixture()
        try await f.router.deliver(sessionID: f.term.id, text: "hi\n", origin: .operatorSend)
        f.recorder.noteInput(sessionID: f.term.id, .quickAction, source: .operator)
        #expect(f.appState.sessions.first { $0.id == f.term.id }?.attention == nil)
        #expect(SessionAttentionRecorder.field(for: f.term) == .null)
    }

    // MARK: - Asks

    static func request(
        _ id: String, status: AgentRequestStatus = .pending, createdAt: String, resolvedAt: String? = nil
    ) -> AgentRuntimeRequest {
        AgentRuntimeRequest(
            requestID: id, turnID: "turn:1", kind: .command, status: status,
            responseCapability: .live(supportsFeedback: true), createdAt: createdAt, resolvedAt: resolvedAt,
            toolName: "Bash")
    }

    static func event(_ session: UUID, _ body: AgentRuntimeEventBody) -> AgentRuntimeEvent {
        AgentRuntimeEvent(sessionID: session, at: "2027-01-15T08:00:00.000Z", body: body)
    }

    @Test("Each resolved ask adds its wait; an open one counts its wait so far in get-session")
    func askWaits() throws {
        let f = Self.fixture()
        let open = Self.request("r1", createdAt: "2027-01-15T08:00:00.000Z")
        f.recorder.noteRequests(sessionID: f.sdk.id, events: [
            Self.event(f.sdk.id, .requestOpened(open)),
            // The runtime sends a pending ask again when it changes.
            Self.event(f.sdk.id, .requestOpened(open)),
            Self.event(f.sdk.id, .requestOpened(Self.request("r2", createdAt: "2027-01-15T08:01:00Z"))),
        ])
        f.recorder.noteRequests(sessionID: f.sdk.id, events: [
            Self.event(f.sdk.id, .requestResolved(Self.request(
                "r1", status: .resolved, createdAt: "2027-01-15T08:00:00.000Z",
                resolvedAt: "2027-01-15T08:00:45.500Z"))),
        ])
        let record = try #require(f.record)
        #expect(record.asksOpened == 2)
        #expect(record.asksResolved == 1)
        #expect(record.waits == [45.5])
        #expect(record.touches == 0, "asks are not touches")

        // Five minutes after r2 opened, nobody has answered it yet.
        let now = try #require(SessionAttentionRecorder.timestamp("2027-01-15T08:06:00Z"))
        let session = try #require(f.appState.sessions.first { $0.id == f.sdk.id })
        let field = try #require(SessionAttentionRecorder.field(for: session, now: now).objectValue)
        let asks = try #require(field["asks"]?.objectValue)
        #expect(asks["opened"] == .int(2))
        #expect(asks["resolved"] == .int(1))
        #expect(asks["open"] == .int(1))
        #expect(asks["open_wait_s"] == .double(300))
        #expect(asks["wait_total_s"] == .double(345.5))
        #expect(asks["wait_longest_s"] == .double(300))
    }

    @Test("An ask resolved before Crow saw it open adds nothing")
    func unknownAskIgnored() {
        let f = Self.fixture()
        f.recorder.noteRequests(sessionID: f.sdk.id, events: [
            Self.event(f.sdk.id, .requestResolved(Self.request(
                "r9", status: .resolved, createdAt: "2027-01-15T08:00:00Z", resolvedAt: "2027-01-15T08:00:10Z"))),
        ])
        #expect(f.record == nil)
    }

    @Test("Committed batches feed the recorder")
    func followsTheEventStore() async throws {
        let f = Self.fixture()
        let store = try AgentEventStore.inMemory()
        let follower = Task.detached { await SessionAttentionRecorder.follow(store, recorder: f.recorder) }
        // The follower subscribes when it first runs: a batch committed
        // before then isn't seen, so each try is a new ask.
        for attempt in 1...100 where f.record == nil {
            try await store.append(session: f.sdk.id, events: [AgentEventInput(
                eventID: "e\(attempt)",
                event: Self.event(f.sdk.id, .requestOpened(Self.request("r\(attempt)", createdAt: "2027-01-15T08:00:00Z"))))])
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(f.record?.asksOpened ?? 0 >= 1)
        await store.close()
        await follower.value
    }

    // MARK: - get-session

    @Test("get-session's attention: zeros for an SDK session nothing has been counted for")
    func emptyField() throws {
        let f = Self.fixture()
        let field = try #require(SessionAttentionRecorder.field(for: f.sdk).objectValue)
        #expect(field["measured"] == .bool(false))
        #expect(field["kickoff_at"] == .null)
        #expect(field["touches"] == .int(0))
        #expect(field["by_kind"] == .object([
            "message": .int(0), "answer": .int(0), "approval": .int(0), "stop": .int(0), "quick_action": .int(0),
        ]))
        #expect(field["messages"] == .object(["start": .int(0), "steer": .int(0), "queue": .int(0)]))
        #expect(field["via_mcp"] == .int(0))
        #expect(field["session"] == .int(0))
        #expect(Set(field.keys) == [
            "measured", "kickoff_at", "touches", "by_kind", "messages", "via_mcp", "session", "first_touch_at",
            "last_touch_at", "asks",
        ])
    }

    // MARK: - Snapshots

    static func service() -> (SessionService, AppState, JSONStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crow-1812-\(UUID().uuidString)")
        let store = JSONStore(directory: root)
        let appState = AppState()
        // No telemetry: no port, no telemetry service.
        return (SessionService(store: store, appState: appState), appState, store, root)
    }

    static func measuredSession() -> Session {
        var session = Session(name: "w", kind: .work, agentKind: .claudeCode, agentRuntime: .sdk)
        var record = SessionAttention(kickoffAt: Date(timeIntervalSince1970: 1_800_000_000))
        record.addTouch(.message(.steer), viaMCP: false, at: Date(timeIntervalSince1970: 1_800_000_100))
        session.attention = record
        return session
    }

    @Test("Completing a session copies its record to a snapshot, with telemetry off")
    func completeSnapshots() throws {
        let (service, appState, store, root) = Self.service()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Self.measuredSession()
        appState.sessions = [session]
        store.mutate { $0.sessions = [session] }

        service.completeSession(id: session.id)

        let held = try #require(appState.attentionSnapshots[session.id.uuidString])
        #expect(held.attention == session.attention)
        #expect(held.kind == .work)
        #expect(held.agentRuntime == .sdk)
        #expect(store.data.attentionSnapshots?[session.id.uuidString] == held, "written to store.json")
    }

    @Test("The snapshot survives the session's deletion, and a relaunch")
    func snapshotSurvivesDeletion() async throws {
        let (service, appState, store, root) = Self.service()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Self.measuredSession()
        appState.sessions = [session]
        store.mutate { $0.sessions = [session] }

        await service.deleteSession(id: session.id)

        #expect(appState.sessions.isEmpty)
        #expect(appState.attentionSnapshots[session.id.uuidString]?.attention == session.attention)
        let reloaded = JSONStore(directory: root)
        #expect(reloaded.data.attentionSnapshots?[session.id.uuidString]?.attention == session.attention)
    }

    @Test("A session with no record leaves no snapshot")
    func noRecordNoSnapshot() {
        let (service, appState, store, root) = Self.service()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(name: "t", kind: .work)
        appState.sessions = [session]
        service.completeSession(id: session.id)
        #expect(appState.attentionSnapshots.isEmpty)
        #expect(store.data.attentionSnapshots == nil)
    }

    @Test("A merged PR snapshots its sessions once; a later merge seen again leaves the copy alone")
    func mergedSnapshots() throws {
        let f = Self.fixture()
        f.recorder.noteInput(sessionID: f.sdk.id, .stop, source: .operator)
        let merged = PRSessionAttribution(
            prURL: "https://github.com/o/r/pull/1", repoNameWithOwner: "o/r", prNumber: 1, sessionIDs: [f.sdk.id],
            state: "MERGED", mergedAt: f.clock.now, firstSeenAt: f.clock.now, updatedAt: f.clock.now)
        var open = merged
        open.state = "OPEN"
        open.mergedAt = nil

        f.recorder.snapshotMerged([open])
        #expect(f.appState.attentionSnapshots.isEmpty, "an open PR snapshots nothing")

        f.clock.advance(1)
        f.recorder.snapshotMerged([merged])
        let first = try #require(f.appState.attentionSnapshots[f.sdk.id.uuidString])
        #expect(first.attention.stops == 1)

        // More touches after the merge; the attributions change for another reason.
        f.recorder.noteInput(sessionID: f.sdk.id, .stop, source: .operator)
        f.clock.advance(1)
        f.recorder.snapshotMerged([merged])
        #expect(f.appState.attentionSnapshots[f.sdk.id.uuidString] == first)
    }

    @Test("Runtime timestamps parse with and without fractional seconds")
    func timestamps() throws {
        let plain = try #require(SessionAttentionRecorder.timestamp("2027-01-15T08:00:00Z"))
        let fractional = try #require(SessionAttentionRecorder.timestamp("2027-01-15T08:00:00.250Z"))
        #expect(fractional.timeIntervalSince(plain) == 0.25)
        #expect(SessionAttentionRecorder.timestamp("yesterday") == nil)
    }
}

/// The `send` RPC with `from_session` (crow#1812): `crow send` run inside a
/// Crow session passes `$CROW_SESSION_ID`, and that send is the session's.
@Suite("Attention: send from a session (crow#1812)")
@MainActor
struct SendFromSessionAttentionTests {
    struct Fixture {
        let rpc: AgentComposerRPCTests.Fixture
        let recorder: SessionAttentionRecorder
        var appState: AppState { rpc.base.appState }
        var sdk: Session { rpc.sdk }
        @MainActor var record: SessionAttention? { appState.sessions.first { $0.id == sdk.id }?.attention }
    }

    static func fixture() throws -> Fixture {
        let rpc = try AgentComposerRPCTests.fixture()
        let appState = rpc.base.appState
        if let i = appState.sessions.firstIndex(where: { $0.id == rpc.sdk.id }) {
            appState.sessions[i].harnessConversationID = "conv-1"
        }
        let recorder = SessionAttentionRecorder(appState: appState, store: nil)
        rpc.base.base.router.attention = recorder
        return Fixture(rpc: rpc, recorder: recorder)
    }

    func send(_ f: Fixture, _ params: [String: JSONValue]) async throws -> [String: JSONValue] {
        var params = params
        params["session_id"] = .string(f.sdk.id.uuidString)
        return try await f.rpc.handlers["send"]!(params)
    }

    static let manager = "00000000-0000-0000-0000-000000000000"

    @Test("A send with from_session goes in as the session's, and is no touch")
    func fromSession() async throws {
        let f = try Self.fixture()
        f.rpc.runtime.attach(f.sdk.id, turn: "running")
        let result = try await send(f, ["text": .string("next step"), "from_session": .string(Self.manager)])
        #expect(result["sent"] == .bool(true))
        #expect(result["origin"] == .string("session"))
        #expect(f.rpc.runtime.sent.map(\.text) == ["next step"])
        #expect(f.record?.sessionSends == 1)
        #expect(f.record?.touches == 0)
    }

    @Test("A send without from_session, or with null, is the operator's touch")
    func operatorSend() async throws {
        let f = try Self.fixture()
        f.rpc.runtime.attach(f.sdk.id, turn: "running")
        let result = try await send(f, ["text": .string("look here")])
        _ = try await send(f, ["text": .string("and here"), "from_session": .null])
        #expect(result["origin"] == .string("operator"))
        #expect(f.record?.touches == 2)
        #expect(f.record?.sessionSends == 0)
    }

    @Test("from_session must be a session UUID")
    func invalidFromSession() async throws {
        let f = try Self.fixture()
        f.rpc.runtime.attach(f.sdk.id, turn: "running")
        for bad: JSONValue in [.string("manager"), .int(3), .bool(true)] {
            do {
                _ = try await send(f, ["text": .string("x"), "from_session": bad])
                Issue.record("\(bad) was taken")
            } catch {
                #expect(error.localizedDescription.contains("from_session"))
            }
        }
        #expect(f.rpc.runtime.sent.isEmpty)
        #expect(f.record == nil)
    }

    @Test("A queued send from a session keeps its origin until crowd sends it")
    func queuedFromSession() async throws {
        let f = try Self.fixture()
        f.rpc.runtime.attach(f.sdk.id, turn: "running")
        let result = try await send(f, [
            "text": .string("after this turn"), "mode": .string("queue"), "from_session": .string(Self.manager),
        ])
        #expect(result["queued"] == .bool(true))
        #expect(result["origin"] == .string("session"))
        let entry = try #require(f.rpc.base.queue.state(f.sdk.id).entries.first)
        #expect(entry.origin == "session")
        #expect(f.record == nil, "nothing reached the agent yet")

        // An operator's queued message is stored with no origin.
        _ = try await send(f, ["text": .string("mine"), "mode": .string("queue")])
        #expect(f.rpc.base.queue.state(f.sdk.id).entries.last?.origin == nil)

        f.rpc.runtime.attach(f.sdk.id, turn: "idle")
        await f.rpc.base.queue.turnEnded(sessionID: f.sdk.id, status: "completed")
        #expect(f.record?.sessionSends == 1)
        #expect(f.record?.touches == 0)
        await f.rpc.base.queue.turnEnded(sessionID: f.sdk.id, status: "completed")
        #expect(f.record?.messagesQueue == 1, "the operator's queued message is a queue touch")
        #expect(f.record?.sessionSends == 1)
    }
}
