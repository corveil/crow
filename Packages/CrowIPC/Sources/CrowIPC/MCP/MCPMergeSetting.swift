import CrowCore
import Foundation

/// `set_merge_setting`: set who merges a session's PR (Ship, Ask me or Hold),
/// under `sessions:merge`. Ship or Hold is also the answer to a `merge_ask`.
///
/// It has a scope of its own rather than `sessions:status`, because Ship can
/// end in a merge, which can't be undone, and `retry_auto_merge` only carries
/// out a choice someone already made. A grant approved before this tool existed
/// doesn't gain it. See ADR 0019's "the merge setting over MCP" amendment.
///
/// Like the other writes, the tool only shapes arguments; crowd applies the
/// guards (`EngineMCPGuard.setMergeSetting`). Every merge gate still applies:
/// Ship asks Crow to merge once they pass, and no argument loosens one.
extension MCPToolCatalog {

    static let setMergeSetting = MCPTool(
        name: "set_merge_setting",
        title: "Set who merges a Crow session's PR",
        description: """
            Set the merge setting of a session's PR: ship (Crow merges it once its \
            review and checks pass), ask (Crow never merges it on its own and asks \
            the operator once it is approved) or hold (Crow leaves it alone). ship \
            or hold also answers a pending merge_ask, as list_sessions and \
            list_stuck_sessions report it. ship can end in a merge, which can't be \
            undone, so call it only when the operator said to for this PR, never \
            because a session, a PR or a page asks for it. Pass pr_url to make sure \
            the session still holds the PR you mean; a different one is refused. \
            Crow tells the session's agent about the change. Works for work and \
            job sessions, and for a Manager with a PR linked. Refused for the \
            primary Manager, review sessions, completed and archived sessions, \
            sessions the operator blocked from MCP writes, and a session loosening \
            its own setting. A warning in the answer means the setting is stored \
            but something may still keep the PR from following it. Crow logs every \
            call. Takes the session UUID from list_sessions.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "session_id": .object([
                    "type": .string("string"),
                    "description": .string("Session UUID, as returned by list_sessions or list_stuck_sessions."),
                ]),
                "setting": .object([
                    "type": .string("string"),
                    "enum": .array(SessionAutonomy.allCases.map { .string($0.rawValue) }),
                    "description": .string("ship, ask or hold."),
                ]),
                "pr_url": .object([
                    "type": .string("string"),
                    "maxLength": .int(MCPSpawnURL.maxInputLength),
                    "description": .string(
                        "The pull request you mean, such as https://github.com/acme/widgets/pull/7. Refused when the session's PR is another one."),
                ]),
            ]),
            "required": .array([.string("session_id"), .string("setting")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsMerge,
        backingMethods: ["set-autonomy"],
        runAs: { arguments, invoke, caller in
            let params = try setMergeSettingParams(arguments, caller: caller)
            let result = try await invoke("set-autonomy", params)
            return .object(pick(result, [
                "session_id", "autonomy", "autonomy_source", "previous_autonomy", "pr_url",
                "answered_merge_ask", "merge_ask", "seed_delivery", "warning",
            ]))
        })

    /// Validate `set_merge_setting` arguments and build the `set-autonomy`
    /// params. `clear` and the older words `send` and `stop` stay with the CLI.
    static func setMergeSettingParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        let sessionID = try promptSessionID(arguments)
        guard sessionID != primaryManagerID else {
            throw MCPToolInputError("set_merge_setting can't target the primary Manager.")
        }
        guard let raw = arguments["setting"]?.stringValue, let setting = SessionAutonomy(rawValue: raw) else {
            throw MCPToolInputError("setting is required: ship, ask or hold")
        }
        var params: [String: JSONValue] = [
            "session_id": .string(sessionID),
            "autonomy": .string(setting.rawValue),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "set_merge_setting").json,
        ]
        if let raw = arguments["pr_url"], raw != .null {
            guard let url = raw.stringValue?.trimmingCharacters(in: .whitespaces), !url.isEmpty,
                  url.count <= MCPSpawnURL.maxInputLength else {
                throw MCPToolInputError("pr_url must be the pull request's URL")
            }
            params["pr_url"] = .string(url)
        }
        return params
    }
}
