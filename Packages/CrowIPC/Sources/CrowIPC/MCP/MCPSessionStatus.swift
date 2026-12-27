import CrowCore
import Foundation

/// `set_session_status` (CROW-1564): move a work session along the board,
/// under `sessions:status`.
///
/// ADR 0019's "session writes over MCP" amendment (CROW-1561, decision 2) is
/// the spec. Like `send_prompt`, the tool only shapes arguments: it builds the
/// RPC params from a fixed set of keys and always adds `mcp_origin`, which puts
/// `set-status` or `mark-in-review` in its MCP mode. crowd then applies the
/// guards at the point of the write (`EngineMCPGuard.setSessionStatus`): the
/// audit line (3a), the session's `mcpWritesBlocked` opt-out (3d), no Manager
/// session, and only `active`, `paused` or `inReview`. No rate limit (3c) and
/// no remote marker: no text reaches an agent.
///
/// The status set is the decision, not a convenience. `completed` and
/// `archived` are what the retention reaper deletes
/// (`SessionCompletionController.sessionsEligibleForCleanup`), so setting one
/// over MCP would schedule a deletion nobody can take back. They are refused
/// here and again in crowd.
extension MCPToolCatalog {

    /// The statuses `set_session_status` may set, in the order the schema lists them.
    static let settableSessionStatuses: [SessionStatus] = [.active, .paused, .inReview]

    static let setSessionStatus = MCPTool(
        name: "set_session_status",
        title: "Set a Crow session's status",
        description: """
            Move a work session on Crow's board: active (working on it), paused \
            (set aside: Crow snoozes it with no end time) or inReview (waiting on \
            review). active also ends a snooze. With status inReview and \
            move_ticket true, Crow also moves the session's ticket to In Review on \
            GitHub, GitLab or Jira, a change people outside Crow see; without \
            move_ticket only the Crow session moves. No agent is prompted. Refused \
            for completed and archived (Crow deletes those sessions later, so they \
            stay with the operator), for Manager sessions, and for sessions the \
            operator blocked from MCP writes. Crow logs every call. Takes the \
            session UUID from list_sessions.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "session_id": .object([
                    "type": .string("string"),
                    "description": .string("Session UUID, as returned by list_sessions."),
                ]),
                "status": .object([
                    "type": .string("string"),
                    "enum": .array(settableSessionStatuses.map { .string($0.rawValue) }),
                    "description": .string("The new status: active, paused or inReview."),
                ]),
                "move_ticket": .object([
                    "type": .string("boolean"),
                    "default": .bool(false),
                    "description": .string(
                        "Only with status inReview: also move the session's ticket to In Review on its "
                            + "GitHub, GitLab or Jira board. Defaults to false."),
                ]),
            ]),
            "required": .array([.string("session_id"), .string("status")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsStatus,
        backingMethods: ["set-status", "mark-in-review"],
        runAs: { arguments, invoke, caller in
            let call = try setSessionStatusCall(arguments, caller: caller)
            let result = try await invoke(call.method, call.params)
            var out = pick(result, ["session_id", "status", "warning", "snoozed_until"])
            out["ticket_moved"] = .bool(call.method == "mark-in-review" && result["warning"] == nil)
            return .object(out)
        })

    /// Validate `set_session_status` arguments and pick the RPC:
    /// `mark-in-review` when `status` is `inReview` and `move_ticket` is true,
    /// `set-status` otherwise. crowd re-checks the status and the session; this
    /// layer gives the model a message without a "daemon error" prefix.
    static func setSessionStatusCall(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> (method: String, params: [String: JSONValue]) {
        let sessionID = try promptSessionID(arguments)
        guard sessionID != primaryManagerID else {
            throw MCPToolInputError("set_session_status can't change the primary Manager: Managers have no board status.")
        }
        guard let rawStatus = arguments["status"]?.stringValue, !rawStatus.isEmpty else {
            throw MCPToolInputError("status is required: active, paused or inReview")
        }
        let status = SessionStatus(rawValue: rawStatus)
        if status == .completed || status == .archived {
            throw MCPToolInputError(
                "set_session_status can't set \(rawStatus): Crow deletes \(rawStatus) sessions after the "
                    + "retention period, so only the operator sets it. Use active, paused or inReview.")
        }
        guard let status, settableSessionStatuses.contains(status) else {
            throw MCPToolInputError("status must be active, paused or inReview (got \"\(rawStatus)\")")
        }
        var moveTicket = false
        if let raw = arguments["move_ticket"], raw != .null {
            guard let value = raw.boolValue else { throw MCPToolInputError("move_ticket must be true or false") }
            moveTicket = value
        }
        if moveTicket, status != .inReview {
            throw MCPToolInputError("move_ticket applies only to status inReview")
        }
        let origin = MCPWriteOrigin(caller: caller, tool: "set_session_status").json
        if moveTicket {
            return ("mark-in-review", [
                "session_id": .string(sessionID),
                MCPWriteOrigin.paramKey: origin,
            ])
        }
        return ("set-status", [
            "session_id": .string(sessionID),
            "status": .string(status.rawValue),
            MCPWriteOrigin.paramKey: origin,
        ])
    }
}
