import CrowCore
import CrowIPC
import Foundation

/// `approve` and `interrupt` (crow#1623): answer an SDK session's approval,
/// and stop its running turn, through the session's input route. And
/// `stop-agent-task` (crow#1697): stop one of its tasks, or all of them,
/// while the session goes on. It is the operator's: it has no MCP tool.
///
/// Both work on SDK sessions only. A terminal session's agent asks for
/// approval in its own TUI, and is interrupted there. Both have an MCP mode
/// (`approve_request`, `interrupt_session`, under `sessions:prompt`) entered
/// when the params carry `mcp_origin`, with the ADR 0019 guards and an audit
/// line. Widening the agent's permissions (`accept-for-session`) and killing
/// its process (`force`) stay with the operator: the MCP mode refuses both.
///
/// `interrupt` takes `with_children` (crow#1831, behind the
/// `threads.children` trial flag): the session's live children's running
/// turns stop too. `childrenEnabled` reads the flag.
@MainActor
func makeEngineAgentInputHandlers(
    inputRouter: AgentInputRouter,
    // The SDK message queue a Stop holds (crow#1631).
    queue: AgentMessageQueue? = nil,
    mcpRateLimiter: MCPRateLimiter = .shared,
    childrenEnabled: @escaping @Sendable () async -> Bool = { false }
) -> [String: CommandRouter.Handler] {
    let router = inputRouter
    let appState = inputRouter.appState
    let handlers: [String: CommandRouter.Handler] = [
        "approve": { @Sendable params in
            try await approveRequest(params: params, appState: appState, router: router, limiter: mcpRateLimiter)
        },

        "interrupt": { @Sendable params in
            try await interruptTurn(
                params: params, appState: appState, router: router, queue: queue, limiter: mcpRateLimiter,
                childrenEnabled: childrenEnabled)
        },

        "stop-agent-task": { @Sendable params in
            try await stopAgentTask(params: params, router: router)
        },
    ]
    return handlers
}

// MARK: - approve

/// The decision names `approve` takes: the CLI's (`always`,
/// `accept-for-session`) and the runtime contract's (`accept_for_session`,
/// `acceptForSession`).
func parseApprovalDecision(_ raw: String) -> AgentRequestDecision? {
    switch raw {
    case "accept": .accept
    case "always", "accept-for-session", "accept_for_session", "acceptForSession": .acceptForSession
    case "decline": .decline
    case "cancel": .cancel
    default: nil
    }
}

/// What `approve` says for a decision it doesn't know.
let approvalDecisionError = "decision must be one of accept, always (accept-for-session), decline, cancel"

/// The caller's id for one answer (`command_id`): a UUID, lowercased.
/// Nil when absent.
func parseAnswerCommandID(_ params: [String: JSONValue]) throws -> String? {
    try parseAgentCommandID(params["command_id"])?.uuidString.lowercased()
}

private func approveRequest(
    params: [String: JSONValue], appState: AppState, router: AgentInputRouter, limiter: MCPRateLimiter
) async throws -> [String: JSONValue] {
    guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr) else {
        throw RPCError.invalidParams("session_id required")
    }
    guard let rawDecision = params["decision"]?.stringValue, let decision = parseApprovalDecision(rawDecision) else {
        throw RPCError.invalidParams(approvalDecisionError)
    }
    let requestID = (params["request_id"]?.stringValue?.trimmingCharacters(in: .whitespaces))
        .flatMap { $0.isEmpty ? nil : $0 }
    // `feedback` is the web view's name for it, `message` the CLI's.
    if params["message"] != nil, params["feedback"] != nil {
        throw RPCError.invalidParams("give message or feedback, not both")
    }
    let message = ((params["message"] ?? params["feedback"])?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines))
        .flatMap { $0.isEmpty ? nil : $0 }
    if message != nil, decision != .decline {
        throw RPCError.invalidParams("message goes only with decision decline: it tells the agent what to do instead")
    }
    // An MCP server's form (crow#1873): what fills it in, with accept only.
    let answers = try parseFormAnswers(params["answers"])
    if answers != nil, decision != .accept {
        throw RPCError.invalidParams("answers go only with decision accept: they fill in the form it approves")
    }
    let commandID = try parseAnswerCommandID(params)
    let origin: MCPWriteOrigin?
    do { origin = try MCPWriteOrigin.from(params: params) } catch {
        throw RPCError.invalidParams(error.localizedDescription)
    }
    // A repeat of `command_id` gets the first answer and changes nothing.
    return try await router.answerOnce(commandID: commandID, sessionID: sessionID) {
        try await applyApproval(
            sessionID: sessionID, decision: decision, requestID: requestID, message: message, answers: answers,
            commandID: commandID, origin: origin, appState: appState, router: router, limiter: limiter)
    }
}

/// `approve`'s `answers` (crow#1873): question id → the chosen option labels,
/// or the text typed, as a string or a list of strings. Blank labels are
/// dropped, but a field whose answer is empty stays, as `[]`: the operator
/// emptied it, so it is sent empty, not with its default. Nil when no field
/// is named. The runner checks them against the form (a choice it offers, a
/// number where it wants one, every field it needs).
func parseFormAnswers(_ value: JSONValue?) throws -> [String: [String]]? {
    guard let value else { return nil }
    if case .null = value { return nil }
    let shape = "answers maps each question id to a string or a list of strings"
    guard case .object(let raw) = value else { throw RPCError.invalidParams(shape) }
    var answers: [String: [String]] = [:]
    for (id, answer) in raw {
        let given: [JSONValue]
        switch answer {
        case .string: given = [answer]
        case .array(let list): given = list
        default: throw RPCError.invalidParams(shape)
        }
        let labels = try given.map { item -> String in
            guard let text = item.stringValue else { throw RPCError.invalidParams(shape) }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        answers[id] = labels
    }
    return answers.isEmpty ? nil : answers
}

private func applyApproval(
    sessionID: UUID, decision: AgentRequestDecision, requestID: String?, message: String?,
    answers: [String: [String]]? = nil, commandID: String?,
    origin: MCPWriteOrigin?, appState: AppState, router: AgentInputRouter, limiter: MCPRateLimiter
) async throws -> [String: JSONValue] {
    var message = message
    var extra: [(String, String)] = [("rpc", "approve"), ("decision", decision.rawValue)]
    do {
        try await MainActor.run {
            let session: Session
            if let origin {
                // Counts against the rate limit first, refused or not.
                session = try EngineMCPGuard.admit(
                    origin: origin, scope: .sessionsPrompt, sessionID: sessionID, appState: appState, limiter: limiter)
                try EngineMCPGuard.refuseClosedOrPrimary(session, tool: "approve_request")
                if decision == .acceptForSession {
                    throw EngineMCPGuard.Refusal(message:
                        "approve_request can't allow a tool for the rest of the session: widening the agent's "
                            + "permissions stays with the operator. Use accept for this one call.")
                }
            } else {
                guard let found = appState.sessions.first(where: { $0.id == sessionID }) else {
                    throw RPCError.applicationError("Session not found")
                }
                session = found
            }
            guard session.agentRuntime == .sdk else {
                throw RPCError.applicationError(
                    AgentInputError.terminalSession(name: session.name, verb: "approve").localizedDescription
                        + " Its agent asks for approval in its own terminal.")
            }
            if origin != nil {
                try EngineMCPGuard.runtimeRefusal(
                    session: session, router: router, tool: "approve_request", answering: true)
            }
        }
        let pending: [AgentRuntimeRequest]
        do { pending = try await router.pendingRequests(sessionID: sessionID) } catch {
            throw RPCError.applicationError(error.localizedDescription)
        }
        let held = await MainActor.run { router.runnerInfo(sessionID).pendingRequests }
        let request = try pickApproval(pending, requestID: requestID, runnerHeld: held)
        extra.append(("request", request.requestID))
        if let refusal = await MainActor.run(body: { router.answerRefusal(request, sessionID: sessionID) }) {
            throw RPCError.applicationError(refusal)
        }
        if decision == .acceptForSession, request.offeredDecisions?.contains(.acceptForSession) != true {
            throw RPCError.applicationError(
                "Request \(request.requestID) doesn't offer accept-for-session (Always allow). Use accept for this one call.")
        }
        if let answers {
            // Only a form has questions to answer; each answer names one of them.
            let ids = (request.questions ?? []).map(\.id)
            guard !ids.isEmpty else {
                throw RPCError.applicationError(
                    "Request \(request.requestID) has no form to fill in: answers go with an MCP server's form.")
            }
            if let unknown = answers.keys.sorted().first(where: { !ids.contains($0) }) {
                throw RPCError.invalidParams(
                    "Request \(request.requestID) has no question \(unknown). Its questions: \(ids.joined(separator: ", ")).")
            }
            extra.append(("answers", String(answers.count)))
        }
        if let origin, let text = message { message = MCPRemoteMarker.mark(text, caller: origin.caller) }
        do {
            try await router.respond(
                sessionID: sessionID, requestID: request.requestID,
                response: AgentRuntimeResponse(decision: decision, feedback: message, answers: answers),
                // A decision on an approval, a form's answers or not.
                touch: .approval, origin: origin == nil ? .operatorSend : .mcp, commandID: commandID)
        } catch {
            throw RPCError.applicationError(error.localizedDescription)
        }
        if let origin {
            EngineMCPGuard.audit(origin, sessionID: sessionID, text: message, outcome: "applied", extra: extra)
        }
        return [
            "session_id": .string(sessionID.uuidString),
            "request_id": .string(request.requestID),
            "decision": .string(decision.rawValue),
        ]
    } catch {
        if let origin {
            EngineMCPGuard.audit(
                origin, sessionID: sessionID, text: message, outcome: EngineMCPGuard.refusedOutcome(error), extra: extra)
        }
        throw error
    }
}

/// The approval `approve` answers: the one named, or the session's only open
/// approval.
/// What to say when the runner holds requests the event store hasn't
/// recorded: Crow can't answer a request it has no details for, but the
/// operator can still stop the turn. Empty when every request the runner
/// holds is recorded.
func unrecordedRequestsNote(_ pending: [AgentRuntimeRequest], runnerHeld: [String]) -> String {
    let recorded = Set(pending.map(\.requestID))
    let unrecorded = runnerHeld.filter { !recorded.contains($0) }
    guard !unrecorded.isEmpty else { return "" }
    return " The runner is waiting on \(unrecorded.joined(separator: ", ")), whose details haven't reached "
        + "Crow's event store, so Crow can't answer it. Stop the turn with crow interrupt instead."
}

func pickApproval(
    _ pending: [AgentRuntimeRequest], requestID: String?, runnerHeld: [String] = []
) throws -> AgentRuntimeRequest {
    let note = unrecordedRequestsNote(pending, runnerHeld: runnerHeld)
    if let requestID {
        guard let request = pending.first(where: { $0.requestID == requestID }) else {
            throw RPCError.applicationError(
                "Request \(requestID) isn't pending in this session: it was answered, or it ended with its turn."
                    + note)
        }
        guard request.kind.isApproval else {
            throw RPCError.applicationError(
                "Request \(requestID) is a question, not an approval: answer it with crow answer-question.")
        }
        return request
    }
    let approvals = pending.filter { $0.kind.isApproval }
    switch approvals.count {
    case 0:
        throw RPCError.applicationError("The session has no open approval." + note)
    case 1:
        return approvals[0]
    default:
        throw RPCError.applicationError(
            "The session has \(approvals.count) open approvals: \(approvals.map(\.requestID).joined(separator: ", ")). "
                + "Name one with --request.")
    }
}

// MARK: - answer-question (SDK sessions)

/// `answer-question` for an SDK session: the question is a pending request
/// in the session's projection, and the answers go back through the runtime
/// as data (`answers` keyed by question id). No keys are pressed.
func answerRuntimeQuestion(
    sessionID: UUID, toolID: String?, requestID: String?, answers: [AskUserQuestionPicker.Answer],
    commandID: String? = nil,
    origin: MCPWriteOrigin?, appState: AppState, router: AgentInputRouter, limiter: MCPRateLimiter
) async throws -> [String: JSONValue] {
    // A repeat of `command_id` gets the first answer and changes nothing.
    try await router.answerOnce(commandID: commandID, sessionID: sessionID) {
        try await applyRuntimeAnswer(
            sessionID: sessionID, toolID: toolID, requestID: requestID, answers: answers, commandID: commandID,
            origin: origin, appState: appState, router: router, limiter: limiter)
    }
}

private func applyRuntimeAnswer(
    sessionID: UUID, toolID: String?, requestID: String?, answers: [AskUserQuestionPicker.Answer],
    commandID: String?,
    origin: MCPWriteOrigin?, appState: AppState, router: AgentInputRouter, limiter: MCPRateLimiter
) async throws -> [String: JSONValue] {
    let audit = EngineMCPGuard.answerAuditFields(answers)
    do {
        if let origin {
            try await MainActor.run {
                let session = try EngineMCPGuard.admit(
                    origin: origin, scope: .sessionsPrompt, sessionID: sessionID, appState: appState, limiter: limiter)
                try EngineMCPGuard.runtimeRefusal(
                    session: session, router: router, tool: "answer_question", answering: true)
            }
        }
        let pending: [AgentRuntimeRequest]
        do { pending = try await router.pendingRequests(sessionID: sessionID) } catch {
            throw RPCError.applicationError(error.localizedDescription)
        }
        let held = await MainActor.run { router.runnerInfo(sessionID).pendingRequests }
        let request = try pickQuestion(
            pending, requestID: requestID ?? toolID.map { AgentRuntimeID.request(toolUseID: $0) }, runnerHeld: held)
        if let refusal = await MainActor.run(body: { router.answerRefusal(request, sessionID: sessionID) }) {
            throw RPCError.applicationError(refusal)
        }
        let marked = origin.map { EngineMCPGuard.marking(answers, caller: $0.caller) } ?? answers
        let keyed: [String: [String]]
        do { keyed = try runtimeAnswers(marked, for: request.questions ?? []) } catch let problem as AnswerProblem {
            throw RPCError.invalidParams(problem.message)
        }
        do {
            try await router.respond(
                sessionID: sessionID, requestID: request.requestID,
                response: AgentRuntimeResponse(decision: .accept, answers: keyed),
                touch: .answer, origin: origin == nil ? .operatorSend : .mcp, commandID: commandID)
        } catch {
            throw RPCError.applicationError(error.localizedDescription)
        }
        let result: [String: JSONValue] = [
            "delivered": .string("runtime"),
            "request_id": .string(request.requestID),
        ]
        if let origin {
            EngineMCPGuard.audit(
                origin, sessionID: sessionID, text: audit.text, outcome: "delivered:runtime", extra: audit.extra)
        }
        return result
    } catch {
        if let origin {
            EngineMCPGuard.audit(
                origin, sessionID: sessionID, text: audit.text,
                outcome: EngineMCPGuard.refusedOutcome(error), extra: audit.extra)
        }
        throw error
    }
}

/// The question `answer-question` answers: the one named, or the session's
/// only open question.
func pickQuestion(
    _ pending: [AgentRuntimeRequest], requestID: String?, runnerHeld: [String] = []
) throws -> AgentRuntimeRequest {
    let note = unrecordedRequestsNote(pending, runnerHeld: runnerHeld)
    if let requestID {
        guard let request = pending.first(where: { $0.requestID == requestID }) else {
            if !note.isEmpty {
                throw RPCError.applicationError("Request \(requestID) isn't recorded in this session." + note)
            }
            throw RPCError.applicationError(
                "Request \(requestID) isn't pending in this session: it was answered, or it ended with its turn. "
                    + "Answer with crow send instead.")
        }
        guard !request.kind.isApproval else {
            throw RPCError.applicationError(
                "Request \(requestID) is an approval, not a question: answer it with crow approve.")
        }
        return request
    }
    let questions = pending.filter { !$0.kind.isApproval }
    switch questions.count {
    case 0:
        throw RPCError.applicationError("The session has no open question." + note)
    case 1:
        return questions[0]
    default:
        throw RPCError.applicationError(
            "The session has \(questions.count) open questions: \(questions.map(\.requestID).joined(separator: ", ")). "
                + "Name one with --request.")
    }
}

struct AnswerProblem: Error {
    let message: String
}

/// `answers` (one per question, in order) as the runtime takes them:
/// question id → the chosen option labels, then the free text. Checked with
/// the picker's rules: one answer per question, options that exist, none
/// twice, exactly one answer for a single-select question.
func runtimeAnswers(
    _ answers: [AskUserQuestionPicker.Answer], for questions: [AgentRuntimeQuestion]
) throws -> [String: [String]] {
    guard !questions.isEmpty else { throw AnswerProblem(message: "The request holds no questions.") }
    let chat = questions.map { q in
        ChatQuestion(
            question: q.question, header: q.header ?? "", multiSelect: q.multiSelect,
            options: q.options.map { ChatQuestion.Option(label: $0.label, description: $0.description ?? "") })
    }
    if let problem = AskUserQuestionPicker.validate(answers, for: chat) { throw AnswerProblem(message: problem) }
    var keyed: [String: [String]] = [:]
    for (question, answer) in zip(questions, answers) {
        var labels = answer.selected.map { question.options[$0].label }
        if let other = AskUserQuestionPicker.cleanedOther(answer.other) { labels.append(other) }
        keyed[question.id] = labels
    }
    return keyed
}

// MARK: - interrupt

private func interruptTurn(
    params: [String: JSONValue], appState: AppState, router: AgentInputRouter, queue: AgentMessageQueue?,
    limiter: MCPRateLimiter, childrenEnabled: @Sendable () async -> Bool
) async throws -> [String: JSONValue] {
    guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr) else {
        throw RPCError.invalidParams("session_id required")
    }
    let force = params["force"]?.boolValue == true
    let withChildren: Bool
    do { withChildren = try ChildSpawn.withChildren(params) } catch let refusal as ChildSpawnRefusal {
        throw RPCError.invalidParams(refusal.message)
    }
    // The caller's id for this stop (crow#1631): a repeat is applied once.
    let commandID = try parseAnswerCommandID(params)
    let origin: MCPWriteOrigin?
    do { origin = try MCPWriteOrigin.from(params: params) } catch {
        throw RPCError.invalidParams(error.localizedDescription)
    }
    let extra: [(String, String)] = [("rpc", "interrupt"), ("force", force ? "true" : "false")]
    do {
        try await MainActor.run {
            if let origin {
                let session = try EngineMCPGuard.admit(
                    origin: origin, scope: .sessionsPrompt, sessionID: sessionID, appState: appState, limiter: limiter)
                try EngineMCPGuard.refuseClosedOrPrimary(session, tool: "interrupt_session")
                if force {
                    throw EngineMCPGuard.Refusal(message:
                        "interrupt_session has no force stop: killing the agent's process stays with the operator.")
                }
                if withChildren {
                    throw EngineMCPGuard.Refusal(message:
                        "interrupt_session stops one session: stopping its children too stays with the operator.")
                }
            }
        }
        if withChildren, !(await childrenEnabled()) {
            throw RPCError.applicationError(ChildSpawn.withChildrenFlagOff)
        }
        let outcome: AgentInterruptOutcome
        do {
            outcome = try await stopTurn(
                sessionID: sessionID, force: force, origin: origin == nil ? .operatorSend : .mcp,
                commandID: commandID, router: router, queue: queue)
        } catch {
            throw RPCError.applicationError(error.localizedDescription)
        }
        if let origin {
            EngineMCPGuard.audit(origin, sessionID: sessionID, text: nil, outcome: outcome.rawValue, extra: extra)
        }
        var result: [String: JSONValue] = [
            "session_id": .string(sessionID.uuidString),
            "outcome": .string(outcome.rawValue),
            "interrupted": .bool(outcome != .idle),
            "force": .bool(force),
        ]
        if withChildren {
            result["children"] = .array(
                await interruptChildren(of: sessionID, force: force, appState: appState, router: router, queue: queue))
        }
        return result
    } catch {
        if let origin {
            EngineMCPGuard.audit(
                origin, sessionID: sessionID, text: nil, outcome: EngineMCPGuard.refusedOutcome(error), extra: extra)
        }
        throw error
    }
}

/// Stop one SDK session's running turn, holding its message queue first:
/// nothing queued starts on its own after a Stop or Force stop. The hold
/// goes on first, so a turn that ends by itself while the stop is on its way
/// doesn't send the next message either. A session with nothing running
/// keeps its queue as it was.
private func stopTurn(
    sessionID: UUID, force: Bool, origin: AgentInputOrigin, commandID: String?, router: AgentInputRouter,
    queue: AgentMessageQueue?
) async throws -> AgentInterruptOutcome {
    // A repeat of a stop already applied (Stop all sends its Stop again): the
    // queue stays as later input left it.
    if let earlier = await MainActor.run(body: { router.appliedStop(sessionID: sessionID, commandID: commandID) }) {
        return earlier
    }
    let held = await MainActor.run { () -> Bool in
        guard let queue, !queue.state(sessionID).paused else { return false }
        queue.hold(sessionID: sessionID, reason: "stopped")
        return queue.state(sessionID).paused
    }
    let outcome: AgentInterruptOutcome
    do {
        outcome = try await router.interrupt(sessionID: sessionID, force: force, origin: origin, commandID: commandID)
    } catch {
        if held { await MainActor.run { queue?.resume(sessionID: sessionID) } }
        throw error
    }
    if outcome == .idle, held, let queue {
        // Nothing was running: the queue is as it was.
        await MainActor.run { queue.resume(sessionID: sessionID) }
        await queue.pump(sessionID)
    }
    return outcome
}

/// `with_children` (crow#1831): stop the running turn of each of the
/// parent's live children `spawn-child` started
/// (``ChildSpawn/spawnedLiveChildren(of:in:)``) on the SDK
/// runtime, as the operator's own Stop would. A child with no turn running
/// is left alone (`idle`), even with `force`; a terminal child is `skipped`.
/// One child's failure doesn't stop the others: each gets `{session_id,
/// name, outcome}`, with `error` when its stop failed or was skipped.
private func interruptChildren(
    of parentID: UUID, force: Bool, appState: AppState, router: AgentInputRouter, queue: AgentMessageQueue?
) async -> [JSONValue] {
    let children = await MainActor.run { ChildSpawn.spawnedLiveChildren(of: parentID, in: appState.sessions) }
    var out: [JSONValue] = []
    for child in children {
        var row: [String: JSONValue] = ["session_id": .string(child.id.uuidString), "name": .string(child.name)]
        guard child.agentRuntime == .sdk else {
            // `interrupt` stops SDK sessions only; a terminal child is left to its pane.
            row["outcome"] = .string("skipped")
            row["error"] = .string("it runs in a terminal: Stop applies to SDK sessions only")
            out.append(.object(row))
            continue
        }
        let running = await MainActor.run { router.runnerInfo(child.id).turnState == "running" }
        guard running else {
            row["outcome"] = .string(AgentInterruptOutcome.idle.rawValue)
            out.append(.object(row))
            continue
        }
        do {
            let outcome = try await stopTurn(
                sessionID: child.id, force: force, origin: .operatorSend, commandID: nil, router: router, queue: queue)
            row["outcome"] = .string(outcome.rawValue)
        } catch {
            row["outcome"] = .string("error")
            row["error"] = .string(error.localizedDescription)
        }
        out.append(.object(row))
    }
    CrowLog.info("[AgentInput] stopped the children of \(parentID.uuidString) with it: "
        + out.compactMap { $0.objectValue?["outcome"]?.stringValue }.joined(separator: ","))
    return out
}

// MARK: - stop-agent-task

/// `stop-agent-task` (crow#1697): stop one task of an SDK session
/// (`task_id`), or every live task that isn't housekeeping (`all: true`),
/// without stopping the session. Answers once each task has ended or the
/// runner's wait ran out: `{session_id, task_id, stopped, status?, reason?,
/// error?}` for one, `{session_id, all, stopped, tasks: [those]}` for all,
/// where `stopped` says every task was. `command_id` names the stop: a
/// repeat gets the first answer.
private func stopAgentTask(params: [String: JSONValue], router: AgentInputRouter) async throws -> [String: JSONValue] {
    guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr) else {
        throw RPCError.invalidParams("session_id required")
    }
    let taskID = (params["task_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines))
        .flatMap { $0.isEmpty ? nil : $0 }
    if let all = params["all"], all != .null, all.boolValue == nil {
        throw RPCError.invalidParams("all must be true or false")
    }
    let all = params["all"]?.boolValue == true
    if taskID != nil && all {
        throw RPCError.invalidParams("give task_id or all: true, not both")
    }
    guard taskID != nil || all else {
        throw RPCError.invalidParams("give task_id (one task) or all: true (every running task)")
    }
    let commandID = try parseAnswerCommandID(params)
    return try await router.answerOnce(commandID: commandID, sessionID: sessionID) {
        let outcomes: [AgentTaskStopOutcome]
        do {
            outcomes = try await router.stopTask(
                sessionID: sessionID, taskID: taskID, origin: .operatorSend, commandID: commandID)
        } catch {
            throw RPCError.applicationError(error.localizedDescription)
        }
        var result: [String: JSONValue] = ["session_id": .string(sessionID.uuidString)]
        if let taskID {
            let outcome = outcomes.first(where: { $0.taskID == taskID })
                ?? AgentTaskStopOutcome(taskID: taskID, stopped: false, reason: AgentTaskStopOutcome.Reason.unknownTask)
            result.merge(outcome.json) { _, new in new }
        } else {
            result["all"] = .bool(true)
            result["stopped"] = .bool(outcomes.allSatisfy(\.stopped))
            result["tasks"] = .array(outcomes.map { .object($0.json) })
        }
        return result
    }
}
