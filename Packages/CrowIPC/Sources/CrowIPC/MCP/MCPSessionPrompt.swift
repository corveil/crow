import CrowCore
import Foundation

/// `send_prompt` and `answer_question` (CROW-1562): type into a session's
/// running agent, under `sessions:prompt`.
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
            Type one line into a session's running coding agent and press Enter, as \
            if the operator had typed it. The agent runs with the operator's \
            permissions, so send only what the operator asked for. Crow prefixes the \
            text with [via MCP: <client> <id>] and logs the call. One line: no \
            newlines or other control characters, at most \(MCPPromptText.maxLength) \
            characters. Refused for the primary Manager, for completed or archived \
            sessions, for sessions the operator blocked from MCP writes, when the \
            agent isn't running in its pane, and while the agent waits on a \
            permission prompt or question (use answer_question for a question). \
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
                    "description": .string("The prompt, one line. Crow presses Enter after it."),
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
        guard let text = raw.stringValue else { throw MCPToolInputError("text must be a string") }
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
            (delivered is then fallback). Crow prefixes free text with [via MCP: \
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
            "required": .array([.string("session_id"), .string("tool_id"), .string("answers")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsPrompt,
        backingMethods: ["answer-question"],
        runAs: { arguments, invoke, caller in
            let params = try answerQuestionParams(arguments, caller: caller)
            let result = try await invoke("answer-question", params)
            return .object(pick(result, ["delivered", "reason"]))
        })

    /// Validate `answer_question` arguments and build the `answer-question`
    /// params. The answers pass through as given (`selected`, `other`); crowd
    /// checks them against the question in the transcript, not this copy.
    static func answerQuestionParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        let sessionID = try promptSessionID(arguments)
        guard let toolID = arguments["tool_id"]?.stringValue?.trimmingCharacters(in: .whitespaces),
              !toolID.isEmpty else {
            throw MCPToolInputError("tool_id is required: pending_question.tool_id from get_session_activity")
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
        return [
            "session_id": .string(sessionID),
            "tool_id": .string(toolID),
            "answers": .array(answers),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "answer_question").json,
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
