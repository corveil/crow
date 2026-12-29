import CrowCore
import CrowPersistence
import Foundation
import Testing
@testable import CrowEngine

/// Restart recovery for SDK sessions (crow#1625): a fake runner control and an
/// in-memory event store, never live data (ADR 0012).
@Suite struct AgentRuntimeRecoveryTests {
    typealias Policy = AgentRuntimeRecoveryPolicy

    // MARK: - Fakes

    /// A clock tests move by hand.
    final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    /// Crow's sessions and settings, as recovery reads them.
    final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var sessions: [UUID: Session] = [:]
        private var _flag = true
        private var _continue = true

        func read<T>(_ body: (World) -> T) -> T { lock.withLock { body(self) } }
        func session(_ id: UUID) -> Session? { lock.withLock { sessions[id] } }
        func put(_ session: Session) { lock.withLock { sessions[session.id] = session } }
        func update(_ id: UUID, _ body: (inout Session) -> Void) {
            lock.withLock { if var s = sessions[id] { body(&s); sessions[id] = s } }
        }
        var flag: Bool {
            get { lock.withLock { _flag } }
            set { lock.withLock { _flag = newValue } }
        }
        var continueAfterRestart: Bool {
            get { lock.withLock { _continue } }
            set { lock.withLock { _continue = newValue } }
        }
    }

    /// #1618's supervisor, as engine code sees it.
    final class FakeRuntime: AgentRuntimeControl, @unchecked Sendable {
        struct Sent: Equatable {
            var session: UUID
            var text: String
            var commandID: UUID
            var mode: AgentRuntimeSendMode
        }

        private let lock = NSLock()
        private var states: [UUID: AgentRunnerState] = [:]
        private var _starts: [(session: UUID, conversation: String?)] = []
        private var _sent: [Sent] = []
        var startError: AgentRuntimeError?
        var sendError: AgentRuntimeError?
        /// The conversation id the supervisor's start would resume by.
        let conversation: @Sendable (UUID) -> String?

        init(conversation: @escaping @Sendable (UUID) -> String? = { _ in nil }) {
            self.conversation = conversation
        }

        var starts: [(session: UUID, conversation: String?)] { lock.withLock { _starts } }
        var sent: [Sent] { lock.withLock { _sent } }
        func set(_ id: UUID, _ state: AgentRunnerState) { lock.withLock { states[id] = state } }

        func start(session: UUID) async throws -> AgentRunnerInfo {
            if let startError { throw startError }
            let resume = conversation(session)
            lock.withLock {
                _starts.append((session, resume))
                states[session] = .running
            }
            return AgentRunnerInfo(state: .running)
        }

        func send(
            session: UUID, content: [AgentRuntimeContentBlock], attachments: [AgentRuntimeAttachment], commandID: UUID,
            mode: AgentRuntimeSendMode
        ) async throws {
            if let sendError { throw sendError }
            let text = content.compactMap { block -> String? in
                if case .text(let t) = block { return t }
                return nil
            }.joined()
            lock.withLock { _sent.append(Sent(session: session, text: text, commandID: commandID, mode: mode)) }
        }

        func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws {}
        func interrupt(session: UUID, commandID: String) async throws {}
        func forceStop(session: UUID, commandID: String) async throws {}
        func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
            -> AgentOptionsReceipt { AgentOptionsReceipt(applied: .now) }
        func catalog(session: UUID) async throws -> AgentRuntimeCatalog { throw AgentRuntimeError.notRunning }
        func cachedCatalog(session: UUID) -> AgentRuntimeCatalog? { nil }
        func stop(session: UUID, reason: String) async throws { set(session, .stopped) }
        func status(session: UUID) async -> AgentRunnerInfo { runnerInfo(session: session) }
        func runnerInfo(session: UUID) -> AgentRunnerInfo {
            AgentRunnerInfo(state: lock.withLock { states[session] } ?? .stopped)
        }
    }

    // MARK: - Fixture

    struct Fixture {
        let clock = TestClock()
        let world = World()
        let store: AgentEventStore
        let runtime: FakeRuntime
        let session: Session
        private let seq = Counter()

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int64 = 0
            func next() -> Int64 { lock.withLock { value += 1; return value } }
        }

        init(
            status: SessionStatus = .active, runtime agentRuntime: AgentRuntime = .sdk,
            conversation: String? = "conv-1"
        ) throws {
            let clock = clock
            store = try AgentEventStore.inMemory(now: { clock.now })
            let world = world
            runtime = FakeRuntime(conversation: { world.session($0)?.harnessConversationID })
            session = Session(
                name: "recovery", status: status, kind: .work, agentKind: .claudeCode,
                agentRuntime: agentRuntime, harnessConversationID: conversation)
            world.put(session)
        }

        var id: UUID { session.id }

        func recovery(
            runtime: FakeRuntime? = nil,
            published: @escaping @Sendable (UUID, [AgentStoredEvent]) async -> Void = { _, _ in }
        ) -> AgentRuntimeRecovery {
            let world = world
            let clock = clock
            return AgentRuntimeRecovery(
                store: store, runtime: runtime ?? self.runtime,
                environment: .init(
                    session: { world.session($0) },
                    flagEnabled: { world.flag },
                    continueAfterRestart: { world.continueAfterRestart },
                    now: { clock.now }),
                published: published)
        }

        var at: String { Policy.timestamp(clock.now) }

        /// Store events as a runner emits them.
        func emit(_ bodies: AgentRuntimeEventBody..., runner: String = "runner-1") async throws {
            let inputs = bodies.map { body -> AgentEventInput in
                let n = seq.next()
                return AgentEventInput(
                    eventID: AgentEventInput.eventID(runnerID: runner, runnerSeq: n), runnerID: runner,
                    event: AgentRuntimeEvent(sessionID: id, runnerSeq: n, at: at, body: body))
            }
            _ = try await store.append(session: id, events: inputs)
        }

        /// A turn opened by message `uuid`, running.
        @discardableResult
        func startTurn(_ uuid: String = UUID().uuidString.lowercased()) async throws -> String {
            let turn = AgentRuntimeID.turn(userMessageUUID: uuid)
            let item = AgentRuntimeID.item(native: uuid)
            try await emit(
                .itemUpserted(AgentRuntimeItem(
                    itemID: item, turnID: turn, kind: .userMessage, status: .completed, startedAt: at,
                    completedAt: at, text: "Do the thing.", delivery: .start)),
                .turnStarted(AgentRuntimeTurnStarted(turnID: turn, status: .running, userItemID: item)))
            return turn
        }

        /// The continuation of `cutTurnID` as the runner takes it in: its turn
        /// opens with the message id recovery sent.
        @discardableResult
        func takeContinuation(of cutTurnID: String) async throws -> String {
            let uuid = Policy.messageUUID(for: Policy.continuationCommandID(cutTurnID: cutTurnID)).uuidString.lowercased()
            let turn = try await startTurn(uuid)
            #expect(turn == Policy.continuationTurnID(cutTurnID: cutTurnID))
            return turn
        }

        func toolCall(_ id: String, turn: String, status: AgentItemStatus = .running, kind: AgentItemKind = .toolCall) async throws {
            try await emit(.itemUpserted(AgentRuntimeItem(
                itemID: id, turnID: turn, kind: kind, status: status, startedAt: at,
                toolName: kind == .toolCall ? "Bash" : nil, toolKind: kind == .toolCall ? .command : nil)))
        }

        func approval(_ id: String, turn: String) async throws {
            try await emit(.requestOpened(AgentRuntimeRequest(
                requestID: id, turnID: turn, kind: .command, status: .pending,
                responseCapability: .live(supportsFeedback: true), createdAt: at, toolName: "Bash")))
        }

        func question(_ id: String, turn: String, texts: [String] = ["Delete the old file?"]) async throws {
            let questions = texts.enumerated().map { index, text in
                AgentRuntimeQuestion(
                    id: "q\(index + 1)", question: text, multiSelect: index == 1,
                    options: [.init(label: "Yes"), .init(label: "No")])
            }
            try await emit(.requestOpened(AgentRuntimeRequest(
                requestID: id, turnID: turn, kind: .userInput, status: .pending,
                responseCapability: .live(supportsFeedback: false), createdAt: at, toolName: "AskUserQuestion",
                questions: questions)))
        }

        func completeTurn(_ turn: String, status: AgentRunStatus) async throws {
            try await emit(.turnCompleted(AgentRuntimeTurnCompleted(
                turnID: turn, status: status, usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1),
                durationMs: 10)))
        }

        func view() async throws -> AgentRecoveryView { try await store.recoveryView(session: id) }

        func highWater() async throws -> Int64 { try await store.streamMarks(session: id).highWater }

        /// Every event stored for the session.
        func events() async throws -> [AgentRuntimeEvent] {
            try await store.events(session: id, after: 0, limit: 10_000).events
        }

        func notices() async throws -> [AgentRuntimeNotice] {
            try await events().compactMap { if case .notice(let n) = $0.body { n } else { nil } }
        }

        /// The request as its latest stored event has it.
        func request(_ id: String) async throws -> AgentRuntimeRequest? {
            try await events().reversed().lazy.compactMap { event -> AgentRuntimeRequest? in
                switch event.body {
                case .requestOpened(let r), .requestResolved(let r): r.requestID == id ? r : nil
                default: nil
                }
            }.first
        }

        func item(_ id: String) async throws -> AgentRuntimeItem? {
            try await store.snapshot(session: self.id, thread: nil).items.first { $0.item.itemID == id }?.item
        }
    }

    // MARK: - Live runner: reattach only

    @Test("a live runner after a supervisor rebuild mid-turn: nothing changes, nothing is sent")
    func liveRunnerChangesNothing() async throws {
        let f = try Fixture()
        let turn = try await f.startTurn()
        try await f.toolCall("item:claude:toolu_run", turn: turn)
        try await f.approval("request:claude:toolu_a", turn: turn)
        try await f.question("request:claude:toolu_q", turn: turn)
        f.runtime.set(f.id, .running)
        let before = try await f.view()
        let mark = try await f.highWater()

        await f.recovery().recoverAll()
        // crowd restarts: a new supervisor reattaches to the same runner.
        let rebuilt = FakeRuntime()
        rebuilt.set(f.id, .running)
        await f.recovery(runtime: rebuilt).recoverAll()
        await f.recovery(runtime: rebuilt).runnerExited(session: f.id)

        #expect(try await f.highWater() == mark)
        let after = try await f.view()
        #expect(after == before)
        #expect(after.pendingRequests.allSatisfy { $0.responseCapability.type == .live })
        #expect(after.status?.activeTurnID == turn)
        #expect(f.runtime.sent.isEmpty && rebuilt.sent.isEmpty)
        #expect(f.runtime.starts.isEmpty && rebuilt.starts.isEmpty)
    }

    // MARK: - Dead runner: settle

    @Test("a dead runner: approvals expire, questions answer by message, the turn fails runner_exited, resume by id")
    func deadRunnerSettles() async throws {
        let f = try Fixture()
        let turn = try await f.startTurn()
        try await f.toolCall("item:claude:toolu_run", turn: turn)
        try await f.toolCall("item:claude:toolu_todo#todo_list", turn: turn, kind: .todoList)
        try await f.emit(.itemUpserted(AgentRuntimeItem(
            itemID: "item:claude:steer", turnID: turn, kind: .userMessage, status: .pending, startedAt: f.at,
            text: "also this", delivery: .steer)))
        try await f.approval("request:claude:toolu_a", turn: turn)
        try await f.question("request:claude:toolu_q", turn: turn)
        try await f.question("request:claude:toolu_blank", turn: turn, texts: ["Pick one", "  "])
        f.clock.advance(30)

        await f.recovery().recoverAll()

        let approval = try #require(try await f.request("request:claude:toolu_a"))
        #expect(approval.status == .expired)
        #expect(approval.responseCapability == .notResumable(reason: Policy.notResumableReason))
        #expect(approval.resolvedAt != nil)
        let question = try #require(try await f.request("request:claude:toolu_q"))
        #expect(question.status == .pending)
        #expect(question.responseCapability == .message)
        let blank = try #require(try await f.request("request:claude:toolu_blank"))
        #expect(blank.status == .expired)

        let view = try await f.view()
        #expect(view.status?.activeTurnID == nil)
        let cut = try #require(view.latestTurn)
        #expect(cut.turnID == turn)
        #expect(cut.status == .failed)
        #expect(cut.failure?.failureClass == .transportError)
        #expect(cut.failure?.code == "runner_exited")
        #expect(cut.durationMs == 30_000)
        #expect(Policy.isCut(cut))
        #expect(try await f.item("item:claude:toolu_run")?.status == .interrupted)
        #expect(try await f.item("item:claude:steer")?.status == .cancelled)
        // A task list keeps its status after its turn, by design.
        #expect(try await f.item("item:claude:toolu_todo#todo_list")?.status == .running)

        // Resumed by the stored conversation id; a request was open, so no
        // continuation, and the notice says what to do.
        #expect(f.runtime.starts.map(\.session) == [f.id])
        #expect(f.runtime.starts.first?.conversation == "conv-1")
        #expect(f.runtime.sent.isEmpty)
        #expect(try await f.notices().map(\.text) == [Policy.stoppedNotice])

        // Idempotent: a second pass, or a rebuilt recovery, writes nothing.
        let mark = try await f.highWater()
        f.runtime.set(f.id, .stopped)
        await f.recovery().recoverAll()
        await f.recovery().runnerExited(session: f.id)
        #expect(try await f.highWater() == mark)
        #expect(f.runtime.starts.count == 1)
    }

    @Test("what recovery stores is handed on, in session_seq order, so a browser following the session sees it live")
    func recoveryPublishesWhatItStores() async throws {
        let f = try Fixture()
        _ = try await f.startTurn()
        let mark = try await f.highWater()
        final class Published: @unchecked Sendable {
            private let lock = NSLock()
            private var batches: [(UUID, [Int64])] = []
            func add(_ session: UUID, _ events: [AgentStoredEvent]) {
                lock.withLock { batches.append((session, events.compactMap(\.event.sessionSeq))) }
            }
            var all: [(UUID, [Int64])] { lock.withLock { batches } }
        }
        let published = Published()
        await f.recovery(published: { published.add($0, $1) }).runnerExited(session: f.id)

        let seqs = published.all.flatMap(\.1)
        #expect(published.all.allSatisfy { $0.0 == f.id })
        #expect(!seqs.isEmpty)
        // Everything recovery wrote, once each, with no gap.
        #expect(seqs == Array((mark + 1)...(try await f.highWater())))

        // A second pass writes nothing, so hands nothing on.
        let before = published.all.count
        f.runtime.set(f.id, .stopped)
        await f.recovery(published: { published.add($0, $1) }).recoverAll()
        #expect(published.all.count == before)
    }

    @Test("the settlement batch is written in one transaction, in the contract's order")
    func settlementIsOneOrderedBatch() async throws {
        let f = try Fixture()
        let turn = try await f.startTurn()
        try await f.toolCall("item:claude:toolu_run", turn: turn)
        try await f.question("request:claude:toolu_q", turn: turn)
        let events = Policy.settlement(try await f.view(), at: f.clock.now)
        #expect(events.map(\.event.type) == [.itemUpserted, .turnCompleted, .requestOpened])
        let result = try await f.store.append(session: f.id, events: events)
        #expect(result.stored.count == 3)
        // Written again (a second recovery racing the first): every id is a duplicate.
        let again = try await f.store.append(session: f.id, events: events)
        #expect(again.stored.isEmpty)
        #expect(again.duplicateEventIDs.count == 3)
    }

    @Test("a session back on the terminal is settled but never restarted, continued or told to send a message")
    func terminalSessionIsOnlySettled() async throws {
        let f = try Fixture(runtime: .terminal)
        try await f.startTurn()
        await f.recovery().runnerExited(session: f.id)
        #expect(try await f.view().latestTurn.map(Policy.isCut) == true)
        #expect(f.runtime.starts.isEmpty)
        #expect(f.runtime.sent.isEmpty)
        #expect(try await f.notices().isEmpty)
    }

    /// crow#2037 review: an OpenCode session, or a review whose clone can't be
    /// made safe, stays on the SDK after a crash loop. Its notice says it is
    /// stopped until a message arrives, so recovery must not start it.
    @Test("a session the crash limit stopped on the SDK is settled, never restarted, also by the next crowd")
    func crashLoopedSessionStaysStopped() async throws {
        let f = try Fixture()
        let recovery = f.recovery()
        try await f.startTurn()
        try await f.question("request:q", turn: try #require(try await f.view().latestTurn).turnID)
        f.world.update(f.id) { $0.agentCrashStoppedAt = f.clock.now }
        await recovery.runnerExited(session: f.id)
        #expect(try await f.view().latestTurn.map(Policy.isCut) == true)
        #expect(f.runtime.starts.isEmpty && f.runtime.sent.isEmpty)
        #expect(try await f.notices().map(\.text) == [Policy.stoppedNotice])

        // The next crowd reads the same mark.
        await f.recovery().recoverAll()
        #expect(f.runtime.starts.isEmpty && f.runtime.sent.isEmpty)

        // The operator's message started it since: a single crash is
        // recovered from as any other.
        f.clock.advance(60)
        f.world.update(f.id) { $0.agentCrashStoppedAt = nil }
        let turn = try await f.startTurn()
        await recovery.runnerExited(session: f.id)
        #expect(f.runtime.starts.count == 1)
        #expect(f.runtime.sent.map(\.commandID) == [Policy.messageUUID(for: Policy.continuationCommandID(cutTurnID: turn))])
    }

    @Test("an archived session is left as it is")
    func archivedSessionIsLeft() async throws {
        let f = try Fixture(status: .archived)
        try await f.startTurn()
        let mark = try await f.highWater()
        await f.recovery().recoverAll()
        #expect(try await f.highWater() == mark)
        #expect(f.runtime.starts.isEmpty && f.runtime.sent.isEmpty)
    }

    /// crow#1685: the operator's messages run turns on a completed session,
    /// so a runner that dies in one leaves it open. Recovery closes it, and
    /// the next message, not recovery, starts a runner.
    @Test("a completed session is settled and told to send a message, but never restarted or continued")
    func completedSessionIsSettledNotResumed() async throws {
        let f = try Fixture(status: .completed)
        try await f.startTurn()
        await f.recovery().runnerExited(session: f.id)
        #expect(try await f.view().latestTurn.map(Policy.isCut) == true)
        #expect(f.runtime.starts.isEmpty)
        #expect(f.runtime.sent.isEmpty)
        #expect(try await f.notices().map(\.text) == [Policy.stoppedNotice])
        // A second pass changes nothing: the notice's receipt records it.
        let mark = try await f.highWater()
        await f.recovery().recoverAll()
        #expect(try await f.highWater() == mark)
    }

    // MARK: - Resume by id

    @Test("no conversation id: no runner, and a notice says why")
    func noConversationID() async throws {
        let f = try Fixture(conversation: nil)
        try await f.startTurn()
        await f.recovery().recoverAll()
        #expect(f.runtime.starts.isEmpty)
        #expect(f.runtime.sent.isEmpty)
        #expect(try await f.notices().map(\.text) == ["Could not resume: no conversation id"])
    }

    @Test("a start the supervisor refuses: a notice with its reason, and no continuation")
    func startRefused() async throws {
        let f = try Fixture()
        try await f.startTurn()
        f.runtime.startError = .refused("The SDK runtime can't run on this host.")
        await f.recovery().recoverAll()
        #expect(f.runtime.sent.isEmpty)
        #expect(try await f.notices().map(\.text) == ["Could not resume: The SDK runtime can't run on this host."])
    }

    // MARK: - Continuing

    @Test("a cut turn is continued once: the fixed prompt, queued, with the restart-continuation command id")
    func continuationIsSentOnce() async throws {
        let f = try Fixture()
        let turn = try await f.startTurn()
        await f.recovery().runnerExited(session: f.id)

        #expect(f.runtime.starts.count == 1)
        let sent = try #require(f.runtime.sent.first)
        #expect(f.runtime.sent.count == 1)
        #expect(sent.text == Policy.continuePrompt)
        #expect(sent.text.hasPrefix("Continue where you left off."))
        #expect(sent.mode == .queue)
        #expect(sent.commandID == Policy.messageUUID(for: "restart-continuation:\(turn)"))
        let receipt = try await f.store.receipt(commandID: "restart-continuation:\(turn)")
        #expect(receipt?.status == .accepted)
        #expect(try await f.notices().map(\.code) == ["restart_continuation"])

        // Recovery run again, by a rebuilt crowd: still one prompt.
        f.runtime.set(f.id, .stopped)
        await f.recovery().recoverAll()
        await f.recovery().runnerExited(session: f.id)
        #expect(f.runtime.sent.count == 1)
    }

    @Test("a pass a restart cut off after settling is finished by the next one, and sends once")
    func interruptedPassIsFinished() async throws {
        let f = try Fixture()
        let turn = try await f.startTurn()
        // The first crowd settled the turn, then died before it decided.
        _ = try await f.store.append(session: f.id, events: Policy.settlement(try await f.view(), at: f.clock.now))
        f.clock.advance(5)
        await f.recovery().recoverAll()
        #expect(f.runtime.sent.map(\.commandID) == [Policy.messageUUID(for: "restart-continuation:\(turn)")])
        await f.recovery().recoverAll()
        #expect(f.runtime.sent.count == 1)
    }

    @Test("a settled cut turn older than the decision window is never decided again")
    func oldCutTurnIsLeft() async throws {
        let f = try Fixture()
        try await f.startTurn()
        _ = try await f.store.append(session: f.id, events: Policy.settlement(try await f.view(), at: f.clock.now))
        f.clock.advance(Policy.decisionWindow + 1)
        await f.recovery().recoverAll()
        #expect(f.runtime.sent.isEmpty)
        #expect(try await f.notices().isEmpty)
    }

    @Test("a send that fails falls back to the notice")
    func sendFailureNotices() async throws {
        let f = try Fixture()
        try await f.startTurn()
        f.runtime.sendError = .unavailable("gone")
        await f.recovery().recoverAll()
        #expect(try await f.notices().map(\.text) == [Policy.stoppedNotice])
    }

    @Test("not continued: an operator-interrupted turn, a retired or paused session, an open request, the setting or the flag off")
    func continuationRefusals() async throws {
        // The operator interrupted the turn: nothing was cut, nothing to do.
        do {
            let f = try Fixture()
            let turn = try await f.startTurn()
            try await f.completeTurn(turn, status: .interrupted)
            await f.recovery().recoverAll()
            await f.recovery().runnerExited(session: f.id)
            #expect(f.runtime.sent.isEmpty && f.runtime.starts.isEmpty)
            #expect(try await f.notices().isEmpty)
        }
        // A completed or failed turn: same.
        for status in [AgentRunStatus.completed, .failed] {
            let f = try Fixture()
            let turn = try await f.startTurn()
            try await f.completeTurn(turn, status: status)
            await f.recovery().runnerExited(session: f.id)
            #expect(f.runtime.sent.isEmpty, "\(status)")
        }
        // Set aside with no end time, as `paused` is now: resumed, but told
        // instead of continued.
        do {
            let f = try Fixture()
            var held = f.session
            held.snoozedUntil = SessionSnooze.indefiniteUntil
            f.world.put(held)
            try await f.startTurn()
            await f.recovery().recoverAll()
            #expect(f.runtime.starts.count == 1)
            #expect(f.runtime.sent.isEmpty)
            #expect(try await f.notices().map(\.text) == [Policy.stoppedNotice])
        }
        // A request was open on the turn.
        for open in ["approval", "question"] {
            let f = try Fixture()
            let turn = try await f.startTurn()
            if open == "approval" {
                try await f.approval("request:claude:toolu_a", turn: turn)
            } else {
                try await f.question("request:claude:toolu_q", turn: turn)
            }
            await f.recovery().recoverAll()
            #expect(f.runtime.sent.isEmpty, "\(open)")
            #expect(try await f.notices().map(\.text) == [Policy.stoppedNotice], "\(open)")
        }
        // The setting off: resumed, not continued.
        do {
            let f = try Fixture()
            f.world.continueAfterRestart = false
            try await f.startTurn()
            await f.recovery().recoverAll()
            #expect(f.runtime.starts.count == 1)
            #expect(f.runtime.sent.isEmpty)
            #expect(try await f.notices().map(\.text) == [Policy.stoppedNotice])
        }
        // The flag off: no runner (#1624 flips it back by id), not continued.
        do {
            let f = try Fixture()
            f.world.flag = false
            try await f.startTurn()
            await f.recovery().recoverAll()
            #expect(f.runtime.starts.isEmpty)
            #expect(f.runtime.sent.isEmpty)
            #expect(try await f.notices().map(\.text) == [Policy.stoppedNotice])
        }
    }

    @Test("the decision table")
    func decisionTable() {
        let ok = Policy.ContinuationInput(
            cutShort: true, requestOpen: false, sessionStatus: .active, flagEnabled: true,
            continueAfterRestart: true, priorContinuations: 0)
        #expect(Policy.continuation(ok) == .send)
        var input = ok
        input.sessionStatus = .inReview
        #expect(Policy.continuation(input) == .send)
        let refusals: [(Policy.ContinuationInput, Policy.ContinuationRefusal)] = [
            ({ var i = ok; i.cutShort = false; return i }(), .notCutShort),
            ({ var i = ok; i.requestOpen = true; return i }(), .requestOpen),
            ({ var i = ok; i.held = true; return i }(), .held),
            ({ var i = ok; i.sessionStatus = .completed; return i }(), .sessionNotActive),
            ({ var i = ok; i.sessionStatus = .archived; return i }(), .sessionNotActive),
            ({ var i = ok; i.flagEnabled = false; return i }(), .flagOff),
            ({ var i = ok; i.continueAfterRestart = false; return i }(), .settingOff),
            ({ var i = ok; i.priorContinuations = 3; return i }(), .chainLimit),
        ]
        for (input, why) in refusals { #expect(Policy.continuation(input) == .stop(why), "\(why)") }
        input = ok
        input.priorContinuations = 2
        #expect(Policy.continuation(input) == .send)
    }

    // MARK: - The chain

    /// The runner dies mid-turn, recovery continues, the runner takes the
    /// continuation and dies again: `seconds` apart each time.
    private func crashLoop(_ f: Fixture, rounds: Int, secondsApart: TimeInterval) async throws {
        var turn = try await f.startTurn()
        for _ in 0..<rounds {
            f.clock.advance(secondsApart)
            f.runtime.set(f.id, .stopped)
            let sentBefore = f.runtime.sent.count
            await f.recovery().runnerExited(session: f.id)
            guard f.runtime.sent.count > sentBefore else { return }
            turn = try await f.takeContinuation(of: turn)
        }
    }

    @Test("the 4th continuation inside 5 minutes is refused")
    func chainLimit() async throws {
        let f = try Fixture()
        try await crashLoop(f, rounds: 4, secondsApart: 30)
        #expect(f.runtime.sent.count == 3)
        #expect(try await f.notices().map(\.code) == [
            "restart_continuation", "restart_continuation", "restart_continuation", "runner_exited",
        ])
    }

    @Test("a chain older than 5 minutes resets")
    func chainResets() async throws {
        let f = try Fixture()
        try await crashLoop(f, rounds: 5, secondsApart: 4 * 60)
        // Each link is 4 minutes after the one before it: only one is ever
        // inside the window, so every cut is continued.
        #expect(f.runtime.sent.count == 5)
    }

    @Test("the chain walk counts only continuations requested inside the window")
    func chainWalk() {
        let t0 = "turn:claude:t0"
        let c1 = Policy.continuationTurnID(cutTurnID: t0)
        let c2 = Policy.continuationTurnID(cutTurnID: c1)
        let c3 = Policy.continuationTurnID(cutTurnID: c2)
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let turns = [c3, c2, c1, t0, "turn:claude:other"]
        let recent: [String: Date] = [t0: end - 200, c1: end - 100, c2: end - 10]
        #expect(Policy.chainLength(cutTurnID: c3, cutEndedAt: end, turnIDs: turns, continuationRequestedAt: recent) == 3)
        #expect(Policy.chainLength(cutTurnID: c2, cutEndedAt: end, turnIDs: turns, continuationRequestedAt: recent) == 2)
        // The first link was requested 6 minutes before the cut ended: it stops the walk.
        let old: [String: Date] = [t0: end - 360, c1: end - 100, c2: end - 10]
        #expect(Policy.chainLength(cutTurnID: c3, cutEndedAt: end, turnIDs: turns, continuationRequestedAt: old) == 2)
        // A turn the operator opened breaks the chain.
        #expect(Policy.chainLength(
            cutTurnID: "turn:claude:other", cutEndedAt: end, turnIDs: turns, continuationRequestedAt: recent) == 0)
    }

    // MARK: - Answer by message

    @Test("an answer by message: one question/answer block per question, queued, and the request resolved")
    func answerByMessage() async throws {
        let f = try Fixture()
        let turn = try await f.startTurn()
        try await f.question("request:claude:toolu_q", turn: turn, texts: ["Delete the old file?", "Which docs?"])
        f.runtime.set(f.id, .stopped)
        f.world.continueAfterRestart = false
        await f.recovery().recoverAll()
        #expect(try await f.request("request:claude:toolu_q")?.responseCapability == .message)

        // The resumed runner is busy with a turn: the answer waits behind it.
        try await f.startTurn()
        let recovery = f.recovery()
        try await recovery.answerByMessage(
            session: f.id, requestID: "request:claude:toolu_q",
            answers: ["q1": ["Yes"], "Which docs?": ["README", "CHANGELOG"]])
        let sent = try #require(f.runtime.sent.last)
        #expect(sent.text == "Delete the old file?\nYes\n\nWhich docs?\nREADME, CHANGELOG")
        #expect(sent.mode == .queue)
        #expect(sent.commandID == Policy.messageUUID(for: "answer:request:claude:toolu_q"))
        #expect(f.runtime.starts.count == 1)
        let answered = try #require(try await f.request("request:claude:toolu_q"))
        #expect(answered.status == .resolved)
        #expect(answered.answers == ["q1": ["Yes"], "q2": ["README", "CHANGELOG"]])
        #expect(try await f.store.receipt(commandID: "answer:request:claude:toolu_q")?.status == .accepted)

        // Answered twice: sent once.
        try await recovery.answerByMessage(
            session: f.id, requestID: "request:claude:toolu_q", answers: ["q1": ["No"], "q2": ["README"]])
        #expect(f.runtime.sent.count == 1)
    }

    @Test("only a message-capability question is answered by message, and every question needs an answer")
    func answerByMessageRefusals() async throws {
        let f = try Fixture()
        let turn = try await f.startTurn()
        try await f.question("request:claude:toolu_live", turn: turn)
        f.runtime.set(f.id, .running)
        let recovery = f.recovery()
        await #expect(throws: AgentRuntimeRecoveryError.notAnswerableByMessage("request:claude:toolu_live")) {
            try await recovery.answerByMessage(session: f.id, requestID: "request:claude:toolu_live", answers: ["q1": ["Yes"]])
        }
        await #expect(throws: AgentRuntimeRecoveryError.requestNotFound("request:claude:nope")) {
            try await recovery.answerByMessage(session: f.id, requestID: "request:claude:nope", answers: [:])
        }
        let request = AgentRuntimeRequest(
            requestID: "r", turnID: turn, kind: .userInput, status: .pending, responseCapability: .message,
            createdAt: f.at,
            questions: [AgentRuntimeQuestion(id: "q1", question: "Ready?", multiSelect: false, options: [])])
        #expect(throws: AgentRuntimeRecoveryError.missingAnswer(question: "Ready?")) {
            _ = try Policy.answerText(for: request, answers: ["q1": ["  "]])
        }
        #expect(try Policy.answerText(for: request, answers: ["Ready?": ["Go"]]) == "Ready?\nGo")
        #expect(f.runtime.sent.isEmpty)
    }

    // MARK: - Ids

    @Test("a command id always gives the same name-based message UUID, and the continuation turn derives from it")
    func messageIDs() {
        let a = Policy.messageUUID(for: "restart-continuation:turn:claude:x")
        #expect(a == Policy.messageUUID(for: "restart-continuation:turn:claude:x"))
        #expect(a != Policy.messageUUID(for: "restart-continuation:turn:claude:y"))
        let text = a.uuidString.lowercased()
        #expect(Array(text)[14] == "5")
        #expect("89ab".contains(Array(text)[19]))
        #expect(Policy.continuationTurnID(cutTurnID: "turn:claude:x") == "turn:claude:\(text)")
    }

    @Test("startup only looks at sessions that may need it")
    func candidates() {
        let id = UUID()
        #expect(!AgentRuntimeRecovery.mayNeedRecovery(AgentSessionStatus(sessionID: id), pending: []))
        #expect(AgentRuntimeRecovery.mayNeedRecovery(AgentSessionStatus(sessionID: id, activeTurnID: "t"), pending: []))
        let live = AgentRuntimeRequest(
            requestID: "r", turnID: "t", kind: .command, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: "2026-12-08T00:00:00.000Z")
        var byMessage = live
        byMessage.responseCapability = .message
        #expect(AgentRuntimeRecovery.mayNeedRecovery(AgentSessionStatus(sessionID: id), pending: [live]))
        #expect(!AgentRuntimeRecovery.mayNeedRecovery(AgentSessionStatus(sessionID: id), pending: [byMessage]))
        #expect(AgentRuntimeRecovery.mayNeedRecovery(
            AgentSessionStatus(sessionID: id, runStatus: .failed, lastErrorClass: .transportError), pending: []))
        #expect(!AgentRuntimeRecovery.mayNeedRecovery(
            AgentSessionStatus(sessionID: id, runStatus: .failed, lastErrorClass: .usageLimit), pending: []))
    }
}
