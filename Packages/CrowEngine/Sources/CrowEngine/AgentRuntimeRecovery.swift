import CrowCore
import CrowPersistence
import Foundation

// Restart recovery for SDK sessions (crow#1625, ADR 0035).
//
// A crowd restart on its own changes nothing here. The runner outlives crowd,
// #1618's supervisor reattaches to it, and its turn, approvals and questions
// carry on live. Recovery is for a runner that is gone: it crashed, its
// `claude` took it down, the machine rebooted, or it was drained for an
// upgrade while crowd was down. Then:
//
// 1. **Settle what it left open**, in one event-store transaction: the open
//    items of its turn are interrupted, the turn fails with `transport_error`
//    and code `runner_exited` (ADR 0035: `interrupted` is only ever the
//    operator's doing), each pending approval expires as `not_resumable`, and
//    each pending question whose questions all have text stays pending with
//    `response_capability: message`, to be answered with an ordinary message.
// 2. **Resume the conversation by id** through the supervisor's `start`,
//    while the flag is on and the session is still on the SDK runtime. Never
//    `--continue`.
// 3. **Continue the cut turn** with a fixed prompt, at most 3 times in a
//    chain inside 5 minutes, or post a notice that says the session stopped.
//
// A session the crash limit stopped (#1618) gets only the first step and that
// notice, also when it stays on the SDK runtime (crow#2037): the operator's
// next message starts it, never recovery.
//
// Each decision is recorded through #1619's command receipts, so a second
// crowd restart in the middle neither sends the continuation twice nor drops
// it. The policy is pure functions over the projection rows
// (`AgentRuntimeRecoveryPolicy`); `AgentRuntimeRecovery` does the reads and
// writes.

/// What recovery decides, as pure functions of the projection rows, so it is
/// tested without a runner or a store.
public enum AgentRuntimeRecoveryPolicy {
    // MARK: - Words

    /// The turn input that continues a cut turn. It starts with "Continue
    /// where you left off." and warns that a step of the cut turn may have
    /// finished or may still be running.
    public static let continuePrompt = """
        Continue where you left off. The process running your previous turn exited before the turn \
        finished. A step you had started, such as a command or a file change, may have completed or may \
        still be in progress. Check the outcome of any step that changes state before you do it again. If \
        you can't determine whether it took effect, tell me instead of doing it again.
        """

    /// The notice when recovery doesn't continue the cut turn.
    public static let stoppedNotice = "Stopped when the runner exited. Send a message to continue."
    /// The notice when the session has no conversation id to resume.
    public static let noConversationNotice = "Could not resume: no conversation id"
    /// The notice when the runner couldn't be started again.
    public static func couldNotResumeNotice(_ why: String) -> String { "Could not resume: \(why)" }
    /// The notice beside a continuation, so the operator knows why the
    /// conversation shows a message they didn't send.
    public static let continuedNotice =
        "The runner exited during the last turn. Crow resumed the conversation and asked the agent to continue."

    /// Why an approval (or a question that can't be answered by message)
    /// expired.
    public static let notResumableReason = "The runner stopped before this request was answered."
    /// The failure of a turn the runner's exit cut short.
    public static let cutFailureCode = "runner_exited"
    public static let cutFailureMessage = "The runner exited during the turn."

    /// The `notice` codes recovery writes.
    public enum NoticeCode {
        /// The session stopped; the operator's next message continues it.
        public static let stopped = "runner_exited"
        /// The runner couldn't be started again.
        public static let resumeFailed = "resume_failed"
        /// The cut turn was continued.
        public static let continued = "restart_continuation"
    }

    // MARK: - Limits

    /// At most this many continuations chain from one turn inside `continuationWindow`.
    public static let maxContinuations = 3
    public static let continuationWindow: TimeInterval = 5 * 60
    /// A settled cut turn whose decision a crash interrupted is decided again
    /// only this soon after it ended, well inside the store's 7-day receipt
    /// retention, so a decision whose receipt was pruned is never taken twice.
    public static let decisionWindow: TimeInterval = 24 * 60 * 60

    // MARK: - Ids

    /// The receipt of a continuation: one per cut turn.
    public static func continuationCommandID(cutTurnID: String) -> String { "restart-continuation:\(cutTurnID)" }
    /// The receipt of the notice posted instead.
    public static func noticeCommandID(cutTurnID: String) -> String { "restart-notice:\(cutTurnID)" }
    /// The receipt of an answer sent by message.
    public static func answerCommandID(requestID: String) -> String { "answer:\(requestID)" }

    /// The message id the runner gets for `commandID`: a UUID derived from it
    /// (SHA-256, laid out as a name-based UUID), so a retry carries the same
    /// id and a runner that already took the message applies it once.
    public static func messageUUID(for commandID: String) -> UUID {
        let hex = Array(SHA256Digest.hex(Array(commandID.utf8)))
        var bytes = (0..<16).map { i in UInt8(String(hex[(i * 2)..<(i * 2 + 2)]), radix: 16) ?? 0 }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The turn the continuation of `cutTurnID` opens. A message's turn id
    /// derives from its id (`AgentRuntimeID.turn`), so this names it before it
    /// exists, and tells which turn a continuation continued.
    public static func continuationTurnID(cutTurnID: String) -> String {
        AgentRuntimeID.turn(
            userMessageUUID: messageUUID(for: continuationCommandID(cutTurnID: cutTurnID)).uuidString.lowercased())
    }

    // MARK: - Settling

    /// True when the store shows what only a live runner could finish: an
    /// active turn, or a request waiting on a live answer.
    public static func needsSettlement(_ view: AgentRecoveryView) -> Bool {
        view.status?.activeTurnID != nil
            || view.pendingRequests.contains { $0.responseCapability.type != .message }
    }

    /// A question whose every question has text can still be answered once
    /// the runner is gone: the answer goes to the agent as a message.
    public static func canAnswerByMessage(_ request: AgentRuntimeRequest) -> Bool {
        guard request.kind == .userInput, let questions = request.questions, !questions.isEmpty else { return false }
        return questions.allSatisfy { !$0.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The events that settle what a dead runner left open, in the order
    /// crowd writes them: the active turn's open items, the turn, then the
    /// requests. Each event id is fixed by what it settles, so a batch written
    /// twice is stored once. Empty when nothing is open.
    public static func settlement(_ view: AgentRecoveryView, at now: Date) -> [AgentEventInput] {
        let at = timestamp(now)
        var events: [AgentEventInput] = []
        func add(_ entity: String, _ body: AgentRuntimeEventBody) {
            events.append(AgentEventInput(
                eventID: eventID(view.sessionID, "settle", entity),
                event: AgentRuntimeEvent(sessionID: view.sessionID, at: at, body: body)))
        }
        if let active = view.status?.activeTurnID {
            // A task list stays `running` after its turn by design; the rest stop.
            for row in view.openItems where row.item.turnID == active && row.item.kind != .todoList {
                var item = row.item
                // A steer the turn never took was withdrawn, not cut off.
                item.status = item.kind == .userMessage ? .cancelled : .interrupted
                item.completedAt = item.completedAt ?? at
                add(item.itemID, .itemUpserted(item))
            }
            let started = view.recentTurns.first { $0.turnID == active }?.startedAt.flatMap(parseTimestamp)
            let duration = started.map { max(0, Int((now.timeIntervalSince($0) * 1000).rounded())) } ?? 0
            add(active, .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: active, status: .failed,
                failure: AgentRuntimeFailure(
                    failureClass: .transportError, message: cutFailureMessage, code: cutFailureCode, retryable: true),
                usage: AgentRuntimeTurnUsage(totalInputTokens: 0, outputTokens: 0), durationMs: duration)))
        }
        for request in view.pendingRequests where request.responseCapability.type != .message {
            var settled = request
            if canAnswerByMessage(request) {
                // Still pending: sent again with the capability it has now.
                settled.responseCapability = .message
                add(request.requestID, .requestOpened(settled))
            } else {
                settled.status = .expired
                settled.responseCapability = .notResumable(reason: notResumableReason)
                settled.resolvedAt = at
                add(request.requestID, .requestResolved(settled))
            }
        }
        return events
    }

    /// A turn the runner's exit cut short, as `settlement` closes it.
    public static func isCut(_ turn: AgentTurnProjection) -> Bool {
        turn.status == .failed && turn.failure?.code == cutFailureCode
    }

    /// Whether an approval or a question was open on the cut turn when its
    /// runner went: `requests` are the turn's, after settling, and only
    /// settling expires a request or makes it answerable by message.
    public static func requestWasOpenAtCut(_ requests: [AgentRuntimeRequest]) -> Bool {
        requests.contains { $0.status == .expired || $0.responseCapability.type == .message }
    }

    // MARK: - Continuing

    /// How many continuations already chain to the cut turn: walk back from
    /// it through the continuations that led to it, counting only those
    /// requested within `continuationWindow` before it ended.
    ///
    /// - Parameters:
    ///   - turnIDs: the session's recent turns.
    ///   - continuationRequestedAt: for each turn that was continued, when
    ///     its continuation was sent (its receipt's time).
    public static func chainLength(
        cutTurnID: String, cutEndedAt: Date, turnIDs: [String], continuationRequestedAt: [String: Date]
    ) -> Int {
        var continued: [String: String] = [:]
        for id in turnIDs { continued[continuationTurnID(cutTurnID: id)] = id }
        let cutoff = cutEndedAt.addingTimeInterval(-continuationWindow)
        var count = 0
        var current = cutTurnID
        while count < maxContinuations, let source = continued[current],
              let requested = continuationRequestedAt[source], requested >= cutoff {
            count += 1
            current = source
        }
        return count
    }

    /// What recovery knows when it decides whether to continue a turn.
    public struct ContinuationInput: Sendable, Equatable {
        /// The runner's exit cut the turn short: it didn't complete or fail,
        /// and the operator didn't interrupt it.
        public var cutShort: Bool
        /// An approval or question was open on the turn.
        public var requestOpen: Bool
        public var sessionStatus: SessionStatus
        /// The operator set the session aside with no end time
        /// (`Session.isHeld`).
        public var held: Bool
        public var flagEnabled: Bool
        public var continueAfterRestart: Bool
        /// Continuations already chained to the turn inside the window.
        public var priorContinuations: Int

        public init(
            cutShort: Bool, requestOpen: Bool, sessionStatus: SessionStatus, held: Bool = false, flagEnabled: Bool,
            continueAfterRestart: Bool, priorContinuations: Int
        ) {
            self.cutShort = cutShort
            self.requestOpen = requestOpen
            self.sessionStatus = sessionStatus
            self.held = held
            self.flagEnabled = flagEnabled
            self.continueAfterRestart = continueAfterRestart
            self.priorContinuations = priorContinuations
        }
    }

    /// Why recovery didn't continue a turn.
    public enum ContinuationRefusal: String, Sendable, Equatable {
        case notCutShort
        case requestOpen
        case sessionNotActive
        case held
        case flagOff
        case settingOff
        case chainLimit
    }

    public enum ContinuationDecision: Sendable, Equatable {
        case send
        case stop(ContinuationRefusal)
    }

    /// Continue only a turn the runner's exit cut short, with nothing open on
    /// it, in a session still at work (not completed, archived or held),
    /// with the flag and `continueAfterRestart` on, and fewer than
    /// `maxContinuations` already chained to it.
    public static func continuation(_ input: ContinuationInput) -> ContinuationDecision {
        guard input.cutShort else { return .stop(.notCutShort) }
        guard !input.requestOpen else { return .stop(.requestOpen) }
        switch input.sessionStatus {
        case .completed, .archived, .paused: return .stop(.sessionNotActive)
        case .active, .inReview: break
        }
        guard !input.held else { return .stop(.held) }
        guard input.flagEnabled else { return .stop(.flagOff) }
        guard input.continueAfterRestart else { return .stop(.settingOff) }
        guard input.priorContinuations < maxContinuations else { return .stop(.chainLimit) }
        return .send
    }

    // MARK: - Answering by message

    /// The turn input that answers `request` by message: one
    /// `question\nanswer` block per question, in the request's order, joined
    /// by blank lines. An answer is looked up by the question's id, then by
    /// its text; several chosen labels are joined with ", ".
    public static func answerText(for request: AgentRuntimeRequest, answers: [String: [String]]) throws -> String {
        let questions = request.questions ?? []
        guard !questions.isEmpty else { throw AgentRuntimeRecoveryError.notAnswerableByMessage(request.requestID) }
        return try questions.map { question in
            let chosen = try answer(to: question, in: answers)
            return "\(question.question)\n\(chosen)"
        }.joined(separator: "\n\n")
    }

    /// `answers` keyed by question id, as a resolved request stores them.
    static func answersByID(for request: AgentRuntimeRequest, answers: [String: [String]]) -> [String: [String]] {
        var byID: [String: [String]] = [:]
        for question in request.questions ?? [] {
            if let chosen = answers[question.id] ?? answers[question.question] { byID[question.id] = chosen }
        }
        return byID
    }

    private static func answer(to question: AgentRuntimeQuestion, in answers: [String: [String]]) throws -> String {
        let chosen = (answers[question.id] ?? answers[question.question] ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !chosen.isEmpty else { throw AgentRuntimeRecoveryError.missingAnswer(question: question.question) }
        return chosen.joined(separator: ", ")
    }

    // MARK: - Helpers

    /// An id for an event recovery writes, unique across the store and fixed
    /// by what it is about.
    static func eventID(_ session: UUID, _ kind: String, _ entity: String) -> String {
        "crowd:recovery:\(session.uuidString.lowercased()):\(kind):\(entity)"
    }

    /// ISO-8601 in UTC with milliseconds, as the contract writes times.
    public static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    public static func parseTimestamp(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

public enum AgentRuntimeRecoveryError: Error, LocalizedError, Equatable {
    /// No pending request with this id.
    case requestNotFound(String)
    /// The request isn't a question answerable by message (its runner is
    /// still waiting for a live answer, or it has no questions).
    case notAnswerableByMessage(String)
    /// A question has no answer.
    case missingAnswer(question: String)

    public var errorDescription: String? {
        switch self {
        case .requestNotFound(let id): "No pending request \(id)."
        case .notAnswerableByMessage(let id): "Request \(id) can't be answered by message."
        case .missingAnswer(let question): "No answer for “\(question)”."
        }
    }
}

/// Settles, resumes and continues SDK sessions whose runner is gone
/// (crow#1625). crowd runs `recoverAll` once after the supervisor's startup
/// scan, and `runnerExited` when the supervisor sees a runner exit it didn't
/// ask for, after its crash-loop accounting. Recovery of one session runs one
/// pass at a time.
public actor AgentRuntimeRecovery {
    /// What recovery reads from Crow's sessions and settings.
    public struct Environment: Sendable {
        public var session: @Sendable (UUID) async -> Session?
        /// `AppConfig.sdkRuntime.enabled`.
        public var flagEnabled: @Sendable () async -> Bool
        /// `AppConfig.sdkRuntime.continueAfterRestart`.
        public var continueAfterRestart: @Sendable () async -> Bool
        public var now: @Sendable () -> Date
        public var log: @Sendable (String) -> Void

        public init(
            session: @escaping @Sendable (UUID) async -> Session?,
            flagEnabled: @escaping @Sendable () async -> Bool,
            continueAfterRestart: @escaping @Sendable () async -> Bool,
            now: @escaping @Sendable () -> Date = { Date() },
            log: @escaping @Sendable (String) -> Void = { _ in }
        ) {
            self.session = session
            self.flagEnabled = flagEnabled
            self.continueAfterRestart = continueAfterRestart
            self.now = now
            self.log = log
        }
    }

    private typealias Policy = AgentRuntimeRecoveryPolicy

    private let store: AgentEventStore
    private let runtime: any AgentRuntimeControl
    private let environment: Environment
    /// Gets what recovery stored, so the browsers that follow the session see
    /// it live (crow#1620).
    private let published: @Sendable (UUID, [AgentStoredEvent]) async -> Void
    private var recovering: Set<UUID> = []
    private var again: Set<UUID> = []
    /// Sessions whose last unexpected exit reached the crash limit.
    private var crashLooped: Set<UUID> = []

    public init(
        store: AgentEventStore, runtime: any AgentRuntimeControl, environment: Environment,
        published: @escaping @Sendable (UUID, [AgentStoredEvent]) async -> Void = { _, _ in }
    ) {
        self.store = store
        self.runtime = runtime
        self.environment = environment
        self.published = published
    }

    /// At startup, after the supervisor reattached to every live runner:
    /// recover each session the store shows mid-turn, waiting on a request,
    /// or with a cut turn not yet decided.
    public func recoverAll() async {
        let cold: AgentEventStoreColdState
        do {
            cold = try await store.coldLoad()
        } catch {
            environment.log("agent runtime recovery: can't read the event store (\(error))")
            return
        }
        for row in cold.rows where Self.mayNeedRecovery(row.status, pending: cold.pendingRequests[row.status.sessionID] ?? []) {
            await recover(session: row.status.sessionID)
        }
    }

    /// The supervisor saw this session's runner exit without being asked to.
    /// `crashLooped`: that exit reached the crash limit, so the session stays
    /// stopped until the operator starts it, whichever runtime it is on. An
    /// exit below the limit clears that: somebody started it again since.
    public func runnerExited(session: UUID, crashLooped looped: Bool = false) async {
        if looped { crashLooped.insert(session) } else { crashLooped.remove(session) }
        await recover(session: session)
    }

    /// One session's recovery. A call while a pass for the session runs makes
    /// that pass run once more when it ends.
    public func recover(session id: UUID) async {
        if recovering.contains(id) {
            again.insert(id)
            return
        }
        recovering.insert(id)
        defer { recovering.remove(id) }
        repeat {
            again.remove(id)
            do {
                try await recoverOnce(id)
            } catch {
                environment.log("agent runtime recovery for \(id.uuidString) failed: \(error)")
            }
        } while again.contains(id)
    }

    /// Answer a question whose runner is gone (`response_capability:
    /// message`) by sending the answers as a turn input, queued behind a
    /// running turn. The request is then resolved. Answering twice sends once:
    /// the receipt `answer:<request id>` records it.
    public func answerByMessage(session id: UUID, requestID: String, answers: [String: [String]]) async throws {
        let commandID = Policy.answerCommandID(requestID: requestID)
        if let receipt = try await store.receipt(commandID: commandID), receipt.status == .accepted { return }
        guard let request = try await store.pendingRequests(session: id).first(where: { $0.requestID == requestID }) else {
            throw AgentRuntimeRecoveryError.requestNotFound(requestID)
        }
        guard request.responseCapability.type == .message else {
            throw AgentRuntimeRecoveryError.notAnswerableByMessage(requestID)
        }
        let text = try Policy.answerText(for: request, answers: answers)
        if await runtime.status(session: id).state == .stopped {
            _ = try await runtime.start(session: id)
        }
        try await runtime.send(
            session: id, content: [.text(text)], commandID: Policy.messageUUID(for: commandID), mode: .queue)
        var answered = request
        answered.status = .resolved
        answered.resolvedAt = Policy.timestamp(environment.now())
        answered.answers = Policy.answersByID(for: request, answers: answers)
        try await append(
            id, [event(id, "answer", requestID, .requestResolved(answered))],
            command: AgentCommand(id: commandID, type: "answer", sessionID: id))
    }

    // MARK: - One pass

    /// True for a status row recovery may have to act on.
    static func mayNeedRecovery(_ status: AgentSessionStatus, pending: [AgentRuntimeRequest]) -> Bool {
        status.activeTurnID != nil
            || pending.contains { $0.responseCapability.type != .message }
            || (status.runStatus == .failed && status.lastErrorClass == .transportError)
    }

    private func recoverOnce(_ id: UUID) async throws {
        // A deleted session's rows go with the store's retention; an archived
        // one is left as it is. A completed one is settled, since the
        // operator's messages run turns on it (crow#1685), but never resumed
        // on its own (`decide`).
        guard let session = await environment.session(id), session.status != .archived else { return }
        var view = try await store.recoveryView(session: id)
        // A live runner (reattached, or still being replaced) keeps its turn
        // and its requests: nothing is settled while it runs.
        if await runtime.status(session: id).state == .stopped, Policy.needsSettlement(view) {
            let events = Policy.settlement(view, at: environment.now())
            if !events.isEmpty {
                try await append(id, events)
                environment.log("agent runtime recovery for \(id.uuidString): the runner is gone; settled "
                    + "\(view.status?.activeTurnID == nil ? "no turn" : "the turn") and "
                    + "\(view.pendingRequests.count) request(s)")
            }
            view = try await store.recoveryView(session: id)
        }
        guard let cut = view.latestTurn, Policy.isCut(cut) else { return }
        let now = environment.now()
        let endedAt = cut.endedAt.flatMap(Policy.parseTimestamp) ?? now
        guard now.timeIntervalSince(endedAt) <= Policy.decisionWindow else { return }
        try await decide(session, cut: cut, endedAt: endedAt, view: view)
    }

    /// Resume the session and continue its cut turn, or say why not. Runs
    /// until a receipt records the outcome, so a pass a restart interrupted is
    /// finished by the next one, and a finished one is never repeated.
    private func decide(_ session: Session, cut: AgentTurnProjection, endedAt: Date, view: AgentRecoveryView) async throws {
        let id = session.id
        if try await store.receipt(commandID: Policy.noticeCommandID(cutTurnID: cut.turnID)) != nil { return }
        if try await store.receipt(commandID: Policy.continuationCommandID(cutTurnID: cut.turnID)) != nil { return }
        // Back on the terminal (#1618's crash-loop fallback, or #1624's flip):
        // that runtime resumes the conversation, never this one.
        guard session.agentRuntime == .sdk else { return }
        // The crash limit stopped it, and it stayed on the SDK runtime: an
        // OpenCode session (crow#2037), or a review whose clone can't be made
        // safe for a terminal. The notice's receipt keeps a later crowd from
        // resuming it too.
        if crashLooped.contains(id) {
            environment.log("agent runtime recovery for \(id.uuidString): the crash limit stopped it; not resuming it")
            try await postNotice(id, cut: cut, code: Policy.NoticeCode.stopped, text: Policy.stoppedNotice)
            return
        }
        // A completed session's runner isn't started again for it: the
        // operator's next message does that (crow#1685).
        if session.status == .completed {
            environment.log("agent runtime recovery for \(id.uuidString): the session is completed; not resuming it")
            try await postNotice(id, cut: cut, code: Policy.NoticeCode.stopped, text: Policy.stoppedNotice)
            return
        }
        let flagEnabled = await environment.flagEnabled()
        guard flagEnabled else {
            // #1624 flips the session back to the terminal by id.
            try await postNotice(id, cut: cut, code: Policy.NoticeCode.stopped, text: Policy.stoppedNotice)
            return
        }
        guard let conversation = session.harnessConversationID, !conversation.isEmpty else {
            try await postNotice(id, cut: cut, code: Policy.NoticeCode.resumeFailed, text: Policy.noConversationNotice)
            return
        }
        if await runtime.status(session: id).state == .stopped {
            do {
                // The supervisor's start resumes by the session's conversation id.
                _ = try await runtime.start(session: id)
                environment.log("agent runtime recovery for \(id.uuidString): resumed conversation \(conversation)")
            } catch {
                try await postNotice(
                    id, cut: cut, code: Policy.NoticeCode.resumeFailed,
                    text: Policy.couldNotResumeNotice(error.localizedDescription))
                return
            }
        }
        let prior = try await priorContinuations(id, cut: cut, endedAt: endedAt, turns: view.recentTurns)
        let decision = Policy.continuation(Policy.ContinuationInput(
            cutShort: true, requestOpen: Policy.requestWasOpenAtCut(view.latestTurnRequests),
            sessionStatus: session.status, held: session.isHeld, flagEnabled: flagEnabled,
            continueAfterRestart: await environment.continueAfterRestart(), priorContinuations: prior))
        switch decision {
        case .send:
            try await sendContinuation(id, cut: cut)
        case .stop(let why):
            environment.log("agent runtime recovery for \(id.uuidString): not continuing (\(why.rawValue))")
            try await postNotice(id, cut: cut, code: Policy.NoticeCode.stopped, text: Policy.stoppedNotice)
        }
    }

    private func priorContinuations(
        _ id: UUID, cut: AgentTurnProjection, endedAt: Date, turns: [AgentTurnProjection]
    ) async throws -> Int {
        var requested: [String: Date] = [:]
        for turn in turns where turn.turnID != cut.turnID {
            let commandID = Policy.continuationCommandID(cutTurnID: turn.turnID)
            if let receipt = try await store.receipt(commandID: commandID), receipt.status == .accepted {
                requested[turn.turnID] = receipt.acceptedAt
            }
        }
        return Policy.chainLength(
            cutTurnID: cut.turnID, cutEndedAt: endedAt, turnIDs: turns.map(\.turnID),
            continuationRequestedAt: requested)
    }

    /// Send the continue prompt, queued as the next turn, then record its
    /// receipt. A restart between the two sends it again with the same
    /// message id, which a runner that already took it applies once.
    private func sendContinuation(_ id: UUID, cut: AgentTurnProjection) async throws {
        let commandID = Policy.continuationCommandID(cutTurnID: cut.turnID)
        do {
            try await runtime.send(
                session: id, content: [.text(Policy.continuePrompt)],
                commandID: Policy.messageUUID(for: commandID), mode: .queue)
        } catch {
            environment.log("agent runtime recovery for \(id.uuidString): the continuation wasn't sent (\(error))")
            try await postNotice(id, cut: cut, code: Policy.NoticeCode.stopped, text: Policy.stoppedNotice)
            return
        }
        let notice = AgentRuntimeNotice(
            level: .info, code: Policy.NoticeCode.continued, text: Policy.continuedNotice, turnID: cut.turnID,
            data: .object(["continuation_turn_id": .string(Policy.continuationTurnID(cutTurnID: cut.turnID))]))
        try await append(
            id, [event(id, "continued", cut.turnID, .notice(notice))],
            command: AgentCommand(id: commandID, type: "restart_continuation", sessionID: id))
        environment.log("agent runtime recovery for \(id.uuidString): asked the agent to continue \(cut.turnID)")
    }

    private func postNotice(_ id: UUID, cut: AgentTurnProjection, code: String, text: String) async throws {
        let notice = AgentRuntimeNotice(level: .warning, code: code, text: text, turnID: cut.turnID)
        try await append(
            id, [event(id, "notice", cut.turnID, .notice(notice))],
            command: AgentCommand(id: Policy.noticeCommandID(cutTurnID: cut.turnID), type: "restart_notice", sessionID: id))
    }

    /// Stores `events`, then hands what was stored to `published`.
    private func append(_ id: UUID, _ events: [AgentEventInput], command: AgentCommand? = nil) async throws {
        let result = try await store.append(session: id, events: events, command: command)
        if !result.stored.isEmpty { await published(id, result.stored) }
    }

    private func event(_ id: UUID, _ kind: String, _ entity: String, _ body: AgentRuntimeEventBody) -> AgentEventInput {
        AgentEventInput(
            eventID: Policy.eventID(id, kind, entity),
            event: AgentRuntimeEvent(sessionID: id, at: Policy.timestamp(environment.now()), body: body))
    }
}
