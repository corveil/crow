import CrowCore
import Foundation

/// `spawn_child` (crow#1823): start a ticketless child session that owns one
/// PR, under `sessions:spawn`.
///
/// Like the other spawn tools it only shapes arguments: a fixed set of keys,
/// `task` checked as a prompt is, `pr_url` re-parsed and rebuilt from its
/// parts, and `mcp_origin`. crowd's MCP mode of `spawn-child`
/// (`EngineMCPGuard.spawnChild`) applies the guards: the shared hourly budget,
/// the audit line, the `[via MCP: …] ` marker on `task`, a pull request a
/// configured workspace tracks, and the parent's `mcpWritesBlocked` opt-out.
/// A stdio caller inside a Crow session that names no parent spawns a child
/// of its own session.
extension MCPToolCatalog {
    static let spawnChild = MCPTool(
        name: "spawn_child",
        title: "Start a work session with no ticket",
        description: """
            Start a work session on a repo from a task, with no ticket: it owns \
            one pull request. A parent is optional. Without one it is a top-level \
            session, so name its workspace; with one it is that session's child. \
            Crow's automation watches one PR per session, so when work needs a \
            second PR, hand it to a child instead of opening it in the same \
            session. Pass repo and task for new work: the child gets a worktree \
            on feature/<slug> off the repo's default branch and task as its \
            first message, behind [via MCP: <client> <id>]. Or pass pr_url, an \
            open GitHub pull request (https://github.com/<owner>/<repo>/pull/<n>) \
            in a repository a workspace tracks, not from a fork and not already \
            another live session's PR: the child checks out its branch, holds it \
            as its PR, and is told to keep it green and answer reviews. The \
            parent is parent_session_id, or the session this server runs in, or \
            none for a token or connector that names none. \
            The child runs Claude Code on Crow's SDK runtime with the parent's \
            model and effort. Crow tells the parent with a message when the \
            child's run ends, its PR merges or closes, or it needs a person; \
            notify false turns that off. Refused when the SDK runtime is off for \
            work sessions, the parent already has 5 live children started this \
            way, or the operator blocked the parent from MCP writes. Rate limited to 3 starts an hour per grant, shared \
            with every sessions:spawn tool. Returns the child's session_id, \
            name, worktree_path and branch.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "task": .object([
                    "type": .string("string"),
                    "minLength": .int(1),
                    "description": .string(
                        "What the child should do, as its first message. Needs repo. Up to \(MCPSpawnGuard.maxPromptBytes) bytes."),
                ]),
                "repo": .object([
                    "type": .string("string"),
                    "maxLength": .int(256),
                    "description": .string("The workspace repo the child works in, such as widgets. Goes with task."),
                ]),
                "pr_url": .object([
                    "type": .string("string"),
                    "maxLength": .int(MCPSpawnURL.maxInputLength),
                    "description": .string(
                        "An open pull request for the child to own, such as https://github.com/acme/widgets/pull/7. Instead of task."),
                ]),
                "workspace": .object([
                    "type": .string("string"),
                    "maxLength": .int(MCPSpawnGuard.maxWorkspaceLength),
                    "description": .string("Workspace name. Omitted: the parent's. Needed for a task with no parent."),
                ]),
                "name": .object([
                    "type": .string("string"),
                    "maxLength": .int(Validation.maxSessionNameLength),
                    "description": .string("Sidebar name. Omitted: the worktree folder's name."),
                ]),
                "base_branch": .object([
                    "type": .string("string"),
                    "maxLength": .int(256),
                    "description": .string("Branch a task starts from. Omitted: the repo's default branch."),
                ]),
                "parent_session_id": .object([
                    "type": .string("string"),
                    "description": .string("The parent session's UUID. Omitted: the session this server runs in, or none, which starts a top-level session."),
                ]),
                "notify": .object([
                    "type": .string("boolean"),
                    "description": .string(
                        "Tell the parent when the child's run ends, its PR merges or closes, or it needs a person. Omitted: true."),
                ]),
            ]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsSpawn,
        backingMethods: ["spawn-child"],
        runAs: { arguments, invoke, caller in
            let params = try spawnChildParams(arguments, caller: caller)
            let result = try await invoke("spawn-child", params)
            return .object(pick(result, [
                "session_id", "name", "worktree_path", "branch", "workspace", "repo", "parent_session_id",
                "notify_parent", "permission_mode", "took_over_worktree", "pr_url", "pr_number", "pr_link_id", "agent_started",
                "marked_as", "warning",
            ]))
        })

    /// Validate `spawn_child` arguments and build the `spawn-child` params:
    /// exactly one of `task` (with `repo`) or `pr_url` (canonical, never the
    /// caller's string), and the optional `workspace`, `name`, `base_branch`,
    /// `parent_session_id` and `notify`. crowd re-checks all of it and marks `task`.
    static func spawnChildParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "spawn_child").json,
        ]
        let task = try spawnChildString(arguments, "task")
        let prURL = try spawnChildString(arguments, "pr_url")
        let repo = try spawnChildString(arguments, "repo")
        let baseBranch = try spawnChildString(arguments, "base_branch")
        switch (task, prURL) {
        case (nil, nil):
            throw MCPToolInputError("pass repo and task for new work, or pr_url for an open pull request")
        case (.some, .some):
            throw MCPToolInputError("pass task or pr_url, not both: a child owns one PR")
        case (let task?, nil):
            if let problem = MCPSpawnGuard.promptProblem(task) { throw MCPToolInputError("task: " + problem) }
            guard let repo, !repo.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw MCPToolInputError("task needs repo: the workspace repo the child works in")
            }
            if repo.unicodeScalars.contains(where: MCPPromptText.isControl) {
                throw MCPToolInputError("repo can't contain control characters")
            }
            params["task"] = .string(task)
            params["repo"] = .string(repo)
        case (nil, let raw?):
            if repo != nil { throw MCPToolInputError("repo goes with task; a pull request names its own repo") }
            if baseBranch != nil { throw MCPToolInputError("base_branch goes with task") }
            do {
                params["pr_url"] = .string(try MCPSpawnURL.parse(raw, expecting: .pullRequest).canonical)
            } catch let error as MCPSpawnURL.Refusal {
                throw MCPToolInputError(error.message.replacingOccurrences(of: "url must", with: "pr_url must"))
            }
        }
        if let workspace = try spawnChildString(arguments, "workspace") {
            if let problem = MCPSpawnGuard.workspaceProblem(workspace) { throw MCPToolInputError(problem) }
            params["workspace"] = .string(workspace)
        }
        if let name = try spawnChildString(arguments, "name") {
            guard Validation.isValidSessionName(name) else {
                throw MCPToolInputError(
                    "name must be 1 to \(Validation.maxSessionNameLength) characters, with no control characters")
            }
            params["name"] = .string(name)
        }
        if let baseBranch {
            if baseBranch.unicodeScalars.contains(where: MCPPromptText.isControl) {
                throw MCPToolInputError("base_branch can't contain control characters")
            }
            params["base_branch"] = .string(baseBranch)
        }
        if let parent = try spawnChildString(arguments, "parent_session_id") {
            guard let id = UUID(uuidString: parent) else {
                throw MCPToolInputError("parent_session_id must be a session UUID (got \"\(parent)\")")
            }
            params["parent_session_id"] = .string(id.uuidString)
        }
        if let raw = arguments["notify"], raw != .null {
            guard let notify = raw.boolValue else { throw MCPToolInputError("notify must be true or false") }
            params["notify"] = .bool(notify)
        }
        return params
    }

    private static func spawnChildString(_ arguments: [String: JSONValue], _ key: String) throws -> String? {
        guard let raw = arguments[key], raw != .null else { return nil }
        guard let value = raw.stringValue else { throw MCPToolInputError("\(key) must be a string") }
        return value
    }
}
