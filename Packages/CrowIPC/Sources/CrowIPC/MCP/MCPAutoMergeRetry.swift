import CrowCore
import Foundation

/// `retry_auto_merge` (CROW-1793): clear the auto-merge watcher's latches on a
/// session's PR and re-evaluate it, under `sessions:status`.
///
/// `list_stuck_sessions` reports `auto_merge_stuck` for a PR the watcher gave
/// up on, and the watcher remembers that until crowd restarts. Once someone
/// fixed the blocker, this is the way back without merging by hand.
///
/// It sits under `sessions:status` with `set_session_status`, for the same
/// reasons: no agent runs and no text reaches one, so ADR 0019's amendment
/// asks only for the audit line (3a) and the per-session opt-out (3d), no rate
/// limit. It can lead to a merge, but only of a PR someone already labeled
/// `crow:merge`, and only through the watcher's own gates on a fresh fetch:
/// the call takes no argument that loosens one. Like `set_session_status`,
/// the tool only shapes arguments; crowd applies the guards
/// (`EngineMCPGuard.retryAutoMerge`).
extension MCPToolCatalog {

    static let retryAutoMerge = MCPTool(
        name: "retry_auto_merge",
        title: "Retry auto-merge on a Crow session's PR",
        description: """
            For a session list_stuck_sessions reports as auto_merge_stuck, once its \
            blocker is fixed (conflicts resolved, a repo setting changed, a review \
            in): clears what Crow's auto-merge watcher remembers about the PR and \
            re-evaluates it now. The PR must still carry the crow:merge label, and \
            every merge gate runs again on fresh PR data, so this merges nothing the \
            watcher wouldn't. Returns what was cleared, the attempt started \
            (dispatch: none, enable, updateBranch or directMerge) and the verdict \
            before and after; a warning means nothing will merge it. Refused for \
            Manager and review sessions, sessions without a PR, sessions the \
            operator blocked from MCP writes, and while Crow is mid-attempt on the \
            PR. Crow logs every call. Takes the session UUID from list_sessions.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "session_id": .object([
                    "type": .string("string"),
                    "description": .string("Session UUID, as returned by list_sessions or list_stuck_sessions."),
                ]),
            ]),
            "required": .array([.string("session_id")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsStatus,
        backingMethods: ["retry-auto-merge"],
        runAs: { arguments, invoke, caller in
            let params = try retryAutoMergeParams(arguments, caller: caller)
            let result = try await invoke("retry-auto-merge", params)
            return .object(pick(result, [
                "session_id", "pr_url", "cleared", "dispatch", "previous_state", "auto_merge_state", "warning",
            ]))
        })

    /// Validate `retry_auto_merge` arguments and build the RPC params. crowd
    /// re-checks the session; this layer gives the model a message without a
    /// "daemon error" prefix.
    static func retryAutoMergeParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        let sessionID = try promptSessionID(arguments)
        guard sessionID != primaryManagerID else {
            throw MCPToolInputError("retry_auto_merge can't target the primary Manager: Managers have no PR.")
        }
        return [
            "session_id": .string(sessionID),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "retry_auto_merge").json,
        ]
    }
}
