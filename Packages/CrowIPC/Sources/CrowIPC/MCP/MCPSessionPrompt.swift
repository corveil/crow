import CrowCore
import Foundation

/// `send_prompt` and `answer_question` (CROW-1562): type into a session's
/// running agent, under `sessions:prompt`. `approve_request` and
/// `interrupt_session` (crow#1623) answer an SDK session's approval and stop
/// its turn, under the same scope and guards; widening permissions
/// (accept-for-session) and force stop stay with the operator.
///
/// ADR 0019's "session writes over MCP" amendment (CROW-1561) is the spec.
/// These tools only shape arguments: each builds its RPC params from a fixed set
/// of keys, never forwards anything else, and always adds `mcp_origin`, the
/// caller the transport authenticated. That param is what puts the RPC in its
/// MCP mode, where crowd applies every guard at the point of delivery:
///
/// - the audit line in `crowd.log` (3a);
/// - the `[via MCP: <label> <id>] ` marker on the text (3b);
/// - the per-grant and per-session rate limits (3c);
/// - the session's `mcpWritesBlocked` opt-out (3d);
/// - for `send_prompt`, no primary Manager (3e), no completed or archived
///   session, the agent terminal only, the agent (not a shell) in its pane,
///   and no escape rewrite or launch preparation (decision 2).
///
/// The guards run in crowd rather than here so that `crow mcp serve` and `POST
/// /mcp` meet the same checks, and so the agent-pane check happens next to the
/// paste instead of a round trip earlier.
extension MCPToolCatalog {

    static let primaryManagerID = "00000000-0000-0000-0000-000000000000"
    /// More answers than any `AskUserQuestion` has questions (it allows four).
    static let maxQuestionAnswers = 8

    static let sendPrompt = MCPTool(
        name: "send_prompt",
        title: "Send a prompt to a Crow session",
        description: """
            Type a prompt into a session's running coding agent and press Enter, as \
            if the operator had typed it. The agent runs with the operator's \
            permissions, so send only what the operator asked for. Crow prefixes the \
            text with [via MCP: <client> <id>] and logs the call. The text may span \
            several lines and contain tabs (steps, lists, code); it goes in as one \
            paste, and Crow presses Enter once after it. No other control characters \
            (escape sequences, a bare carriage return); at most \(MCPPromptText.maxLength) \
            characters. Refused for the primary Manager, for completed or archived \
            sessions, for sessions the operator blocked from MCP writes, when the \
            agent isn't running in its pane, and while the agent waits on a \
            permission prompt or question (use answer_question for a question). \
            For a session on the SDK runtime the text goes in as one message that \
            steers the running turn (or starts one); it is refused while the \
            session's runner isn't attached and while an approval or question is \
            open (approve_request, answer_question). \
            Rate limited per grant. Takes the session UUID from list_sessions.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "session_id": .object([
                    "type": .string("string"),
                    "description": .string("Session UUID, as returned by list_sessions."),
                ]),
                "text": .object([
                    "type": .string("string"),
                    "minLength": .int(1),
                    "maxLength": .int(MCPPromptText.maxLength),
                    "description": .string(
                        "The prompt. Newlines and tabs are fine; it goes in as one paste and Crow presses Enter after it."),
                ]),
            ]),
            "required": .array([.string("session_id"), .string("text")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsPrompt,
        backingMethods: ["send"],
        runAs: { arguments, invoke, caller in
            let params = try sendPromptParams(arguments, caller: caller)
            let result = try await invoke("send", params)
            return .object(pick(result, ["sent", "session_id", "agent_state", "marked_as"]))
        })

    /// Validate `send_prompt` arguments and build the `send` params. crowd
    /// re-checks the text with the same ``MCPPromptText`` rules; this layer
    /// gives the model a message without a "daemon error" prefix.
    static func sendPromptParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        let sessionID = try promptSessionID(arguments)
        guard sessionID != primaryManagerID else {
            throw MCPToolInputError(
                "send_prompt can't target the primary Manager. Ask the operator, or work in a work session or an extra Manager.")
        }
        guard let raw = arguments["text"] else { throw MCPToolInputError("text is required") }
        guard let given = raw.stringValue else { throw MCPToolInputError("text must be a string") }
        let text = MCPPromptText.normalized(given)
        if let problem = MCPPromptText.problem(text) { throw MCPToolInputError(problem) }
        // No `terminal_id`, no `raw`: in MCP mode crowd resolves the agent
        // terminal itself and never rewrites the text.
        return [
            "session_id": .string(sessionID),
            "text": .string(text),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "send_prompt").json,
        ]
    }

    static let answerQuestion = MCPTool(
        name: "answer_question",
        title: "Answer a Crow session's question",
        description: """
            Answer the question a Claude Code session is waiting on (its \
            AskUserQuestion). Get tool_id and the questions from \
            get_session_activity's pending_question, then give one answer per \
            question, in order: selected holds 0-based option indices, other holds \
            free text instead of (or, for a multi-select question, as well as) an \
            option. Crow picks the options in the agent's picker; if the picker \
            can't be driven it dismisses it and sends the answers as a message \
            (delivered is then fallback). For a session on the SDK runtime the \
            answers go to the agent as data (delivered is runtime): name the \
            question with tool_id or request_id, or give neither to answer its one \
            open question. Crow prefixes free text with [via MCP: \
            <client> <id>] and logs the call. Refused for sessions the operator \
            blocked from MCP writes, when the agent isn't running, or when the \
            question was already answered. Rate limited per grant.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "session_id": .object([
                    "type": .string("string"),
                    "description": .string("Session UUID, as returned by list_sessions."),
                ]),
                "tool_id": .object([
                    "type": .string("string"),
                    "description": .string("pending_question.tool_id from get_session_activity."),
                ]),
                "request_id": .object([
                    "type": .string("string"),
                    "description": .string(
                        "SDK sessions only: the question's request id (pending_request.id from get_session, "
                            + "or an id in agent_runner.pending_requests when several are open), instead of tool_id."),
                ]),
                "answers": .object([
                    "type": .string("array"),
                    "minItems": .int(1),
                    "maxItems": .int(maxQuestionAnswers),
                    "description": .string("One answer per question, in the order the questions were asked."),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "selected": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("integer"), "minimum": .int(0)]),
                                "description": .string("0-based indices into the question's options."),
                            ]),
                            "other": .object([
                                "type": .string("string"),
                                "maxLength": .int(AskUserQuestionPicker.maxOtherChars),
                                "description": .string("Free text, typed into the picker's Type something row."),
                            ]),
                        ]),
                        "additionalProperties": .bool(false),
                    ]),
                ]),
            ]),
            "required": .array([.string("session_id"), .string("answers")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsPrompt,
        backingMethods: ["answer-question"],
        runAs: { arguments, invoke, caller in
            let params = try answerQuestionParams(arguments, caller: caller)
            let result = try await invoke("answer-question", params)
            return .object(pick(result, ["delivered", "reason", "request_id"]))
        })

    /// Validate `answer_question` arguments and build the `answer-question`
    /// params. The answers pass through as given (`selected`, `other`); crowd
    /// checks them against the question in the transcript, not this copy.
    static func answerQuestionParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        let sessionID = try promptSessionID(arguments)
        let toolID = try optionalID(arguments, "tool_id")
        let requestID = try optionalID(arguments, "request_id")
        if toolID != nil, requestID != nil {
            throw MCPToolInputError("give tool_id or request_id, not both")
        }
        guard let rawAnswers = arguments["answers"]?.arrayValue, !rawAnswers.isEmpty else {
            throw MCPToolInputError("answers is required: one {selected, other} object per question")
        }
        guard rawAnswers.count <= maxQuestionAnswers else {
            throw MCPToolInputError("at most \(maxQuestionAnswers) answers")
        }
        let answers: [JSONValue] = try rawAnswers.enumerated().map { index, raw in
            let n = "answers[\(index)]"
            guard let o = raw.objectValue else { throw MCPToolInputError("\(n) must be an object") }
            var answer: [String: JSONValue] = [:]
            if let selected = o["selected"], selected != .null {
                guard let items = selected.arrayValue else {
                    throw MCPToolInputError("\(n).selected must be an array of option indices")
                }
                let indices = items.compactMap(\.intValue)
                guard indices.count == items.count, indices.allSatisfy({ $0 >= 0 }) else {
                    throw MCPToolInputError("\(n).selected must hold 0-based option indices")
                }
                answer["selected"] = .array(indices.map { .int($0) })
            } else {
                answer["selected"] = .array([])
            }
            if let other = o["other"], other != .null {
                guard let text = other.stringValue else { throw MCPToolInputError("\(n).other must be a string") }
                guard text.count <= AskUserQuestionPicker.maxOtherChars else {
                    throw MCPToolInputError(
                        "\(n).other is \(text.count) characters; the limit is \(AskUserQuestionPicker.maxOtherChars)")
                }
                answer["other"] = .string(text)
            }
            return .object(answer)
        }
        var params: [String: JSONValue] = [
            "session_id": .string(sessionID),
            "answers": .array(answers),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "answer_question").json,
        ]
        // Neither: crowd answers the session's one open question, or says
        // there is none (a terminal session needs tool_id).
        if let toolID { params["tool_id"] = .string(toolID) }
        if let requestID { params["request_id"] = .string(requestID) }
        return params
    }

    /// An optional id argument: absent, null or blank is nil; anything else
    /// must be a string.
    static func optionalID(_ arguments: [String: JSONValue], _ key: String) throws -> String? {
        guard let raw = arguments[key], raw != .null else { return nil }
        guard let text = raw.stringValue else { throw MCPToolInputError("\(key) must be a string") }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - approve_request, interrupt_session (crow#1623)

    /// The decisions `approve_request` takes. `accept-for-session` (Always
    /// allow) is left out: widening the agent's permissions stays with the
    /// operator.
    static let mcpApprovalDecisions = ["accept", "decline", "cancel"]

    static let approveRequest = MCPTool(
        name: "approve_request",
        title: "Answer a Crow SDK session's approval",
        description: """
            Answer an approval a session on the SDK runtime waits on: accept lets \
            this one tool call run, decline refuses it and the turn goes on (with \
            message, what the agent should do instead), cancel refuses it and stops \
            the turn. Name the request with request_id (pending_request.id from \
            get_session, or an id in its agent_runner.pending_requests when several \
            are open), or leave it out to answer the session's one open \
            approval. Allowing a tool for the rest of the session is not offered \
            here: that stays with the operator. Crow prefixes message with [via \
            MCP: <client> <id>] and logs the call. Refused for terminal sessions, \
            sessions the operator blocked from MCP writes, a request that is no \
            longer pending, and while the session's runner isn't attached. Rate \
            limited per grant.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "session_id": .object([
                    "type": .string("string"),
                    "description": .string("Session UUID, as returned by list_sessions."),
                ]),
                "request_id": .object([
                    "type": .string("string"),
                    "description": .string(
                        "pending_request.id from get_session (agent_runner.pending_requests lists every open one). "
                            + "Leave out to answer the one open approval."),
                ]),
                "decision": .object([
                    "type": .string("string"),
                    "enum": .array(mcpApprovalDecisions.map { .string($0) }),
                    "description": .string("accept, decline or cancel."),
                ]),
                "message": .object([
                    "type": .string("string"),
                    "maxLength": .int(MCPPromptText.maxLength),
                    "description": .string("With decline only: what the agent should do instead."),
                ]),
            ]),
            "required": .array([.string("session_id"), .string("decision")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsPrompt,
        backingMethods: ["approve"],
        runAs: { arguments, invoke, caller in
            let params = try approveRequestParams(arguments, caller: caller)
            let result = try await invoke("approve", params)
            return .object(pick(result, ["session_id", "request_id", "decision"]))
        })

    /// Validate `approve_request` arguments and build the `approve` params.
    static func approveRequestParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        let sessionID = try promptSessionID(arguments)
        guard let decision = arguments["decision"]?.stringValue else {
            throw MCPToolInputError("decision is required: accept, decline or cancel")
        }
        guard mcpApprovalDecisions.contains(decision) else {
            if ["accept-for-session", "accept_for_session"].contains(decision) {
                throw MCPToolInputError(
                    "approve_request can't allow a tool for the rest of the session: that stays with the operator. Use accept.")
            }
            throw MCPToolInputError("decision must be accept, decline or cancel")
        }
        var params: [String: JSONValue] = [
            "session_id": .string(sessionID),
            "decision": .string(decision),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "approve_request").json,
        ]
        if let requestID = try optionalID(arguments, "request_id") { params["request_id"] = .string(requestID) }
        if let raw = arguments["message"], raw != .null {
            guard let given = raw.stringValue else { throw MCPToolInputError("message must be a string") }
            guard decision == "decline" else { throw MCPToolInputError("message goes only with decline") }
            let message = MCPPromptText.normalized(given)
            if let problem = MCPPromptText.problem(message) { throw MCPToolInputError(problem) }
            params["message"] = .string(message)
        }
        return params
    }

    static let interruptSession = MCPTool(
        name: "interrupt_session",
        title: "Interrupt a Crow SDK session's turn",
        description: """
            Ask a session on the SDK runtime to stop its running turn, as the \
            operator's Stop does. Returns at once with outcome \
            interrupt_requested (the turn usually ends within about 10 seconds; \
            check get_session) or idle (no turn was running, nothing done). There \
            is no force stop here: killing the agent's process stays with the \
            operator. Crow logs the call. Refused for terminal sessions and \
            sessions the operator blocked from MCP writes. Rate limited per grant.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "session_id": .object([
                    "type": .string("string"),
                    "description": .string("Session UUID, as returned by list_sessions."),
                ]),
            ]),
            "required": .array([.string("session_id")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsPrompt,
        backingMethods: ["interrupt"],
        runAs: { arguments, invoke, caller in
            let params = try interruptSessionParams(arguments, caller: caller)
            let result = try await invoke("interrupt", params)
            return .object(pick(result, ["session_id", "outcome", "interrupted"]))
        })

    /// Validate `interrupt_session` arguments and build the `interrupt`
    /// params. Never `force`.
    static func interruptSessionParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        if arguments["force"].map({ $0 != .null }) == true {
            throw MCPToolInputError("interrupt_session has no force stop: that stays with the operator")
        }
        return [
            "session_id": .string(try promptSessionID(arguments)),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "interrupt_session").json,
        ]
    }

    /// The session id, canonicalized: crowd keys rate limits and the audit line
    /// on it, so two spellings of one UUID must not count as two sessions.
    /// Shared with `set_session_status` (CROW-1564).
    static func promptSessionID(_ arguments: [String: JSONValue]) throws -> String {
        guard let raw = arguments["session_id"]?.stringValue, !raw.isEmpty else {
            throw MCPToolInputError("session_id is required")
        }
        guard let uuid = UUID(uuidString: raw) else {
            throw MCPToolInputError(
                "session_id must be a UUID (got \"\(raw)\") — use the id from list_sessions, not the session name")
        }
        return uuid.uuidString
    }
}
