import CrowCore
import Foundation

/// `create_manager`, `start_work` and `start_review` (CROW-1563), and
/// `explore_todo` and `ticket_todo` (#1496): start new agents, under
/// `sessions:spawn`.
///
/// ADR 0019's "session writes over MCP" amendment (CROW-1561) is the spec. As
/// with `sessions:prompt` (``MCPToolCatalog/sendPrompt``), these tools only
/// shape arguments: each builds its RPC params from a fixed set of keys and
/// adds `mcp_origin`, which puts the RPC in its MCP mode. crowd then applies
/// the guards at the point of the spawn (`EngineMCPGuard`):
///
/// - the audit line in `crowd.log` (3a);
/// - `create_manager`'s `[via MCP: <label> <id>] ` marker at the start of the
///   caller's prompt (3b);
/// - 3 calls an hour per grant, shared by every spawn tool, `spawn_child`
///   (crow#1823, MCPSpawnChild.swift) included (3c);
/// - for `start_work`, the primary Manager's `mcpWritesBlocked` opt-out (3d);
/// - for `start_work` and `start_review`, only issue and pull request URLs a
///   configured workspace tracks, rebuilt from their validated parts (3g);
/// - for `explore_todo` and `ticket_todo` (decision 4(b)), the Scratch item's
///   text, note and tags behind the marker in the brief (3b), and, when the item's
///   Manager is already running, that Manager's opt-out (3d) and agent-pane
///   check before the one-line pointer is typed.
///
/// `create_manager` never forwards `from_session`, so a remote caller cannot
/// borrow a Manager's workspace tag; crowd refuses it in MCP mode too.
///
/// A stdio caller running inside a Crow session carries that session in
/// `mcp_origin` (``MCPCaller/sessionID``, crow#1820). crowd records it as the
/// parent of the session a spawn tool creates, and uses it for nothing else.
extension MCPToolCatalog {

    /// The agent kinds a caller may name. Crow registers no others.
    static let spawnAgentKinds = ["claude-code", "codex", "cursor", "opencode", "antigravity", "grok", "muse"]

    static let createManager = MCPTool(
        name: "create_manager",
        title: "Start a Crow Manager",
        description: """
            Start a new Crow Manager: a coding agent at the dev root, with the \
            operator's permissions, that reads prompt as its first message. Use it \
            to hand a question or a piece of orchestration to a fresh agent with \
            its own context and sidebar row. Crow puts its workspace brief first \
            and the prompt after it, prefixed with [via MCP: <client> <id>], and \
            logs the call. The Manager is tagged with workspace, or the operator's \
            default workspace. Rate limited to 3 starts an hour per grant, shared \
            with every sessions:spawn tool. Returns the new session_id.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "prompt": .object([
                    "type": .string("string"),
                    "minLength": .int(1),
                    "description": .string(
                        "The Manager's first message: what to look into or do. Up to \(MCPSpawnGuard.maxPromptBytes) bytes; newlines are fine."),
                ]),
                "name": .object([
                    "type": .string("string"),
                    "maxLength": .int(Validation.maxSessionNameLength),
                    "description": .string("Sidebar name, such as ios-keyboard-cursor. Omitted: Manager <N>."),
                ]),
                "workspace": .object([
                    "type": .string("string"),
                    "maxLength": .int(MCPSpawnGuard.maxWorkspaceLength),
                    "description": .string("Workspace name to tag the Manager with. Omitted: the operator's default."),
                ]),
                "agent_kind": .object([
                    "type": .string("string"),
                    "enum": .array(spawnAgentKinds.map { .string($0) }),
                    "description": .string("Coding agent to run. Omitted: the operator's default."),
                ]),
            ]),
            "required": .array([.string("prompt")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsSpawn,
        backingMethods: ["create-manager"],
        runAs: { arguments, invoke, caller in
            let params = try createManagerParams(arguments, caller: caller)
            let result = try await invoke("create-manager", params)
            return .object(pick(result, ["session_id", "name", "workspace_name", "seeded", "marked_as", "warning"]))
        })

    /// Validate `create_manager` arguments and build the `create-manager`
    /// params: `prompt`, `name`, `workspace` and `agent_kind`, and never
    /// `from_session`. crowd re-checks the prompt and marks it.
    static func createManagerParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        guard let raw = arguments["prompt"], raw != .null else { throw MCPToolInputError("prompt is required") }
        guard let prompt = raw.stringValue else { throw MCPToolInputError("prompt must be a string") }
        if let problem = MCPSpawnGuard.promptProblem(prompt) { throw MCPToolInputError(problem) }
        var params: [String: JSONValue] = [
            "prompt": .string(prompt),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "create_manager").json,
        ]
        if let name = try optionalArgument(arguments, "name") {
            do { _ = try ManagerCreation.validatedName(name) } catch let error as ManagerCreation.InvalidRequest {
                throw MCPToolInputError(error.description.replacingOccurrences(of: "--name", with: "name"))
            }
            params["name"] = .string(name)
        }
        if let workspace = try optionalArgument(arguments, "workspace") {
            if let problem = MCPSpawnGuard.workspaceProblem(workspace) { throw MCPToolInputError(problem) }
            params["workspace"] = .string(workspace)
        }
        if let kind = try optionalArgument(arguments, "agent_kind") {
            guard spawnAgentKinds.contains(kind) else {
                throw MCPToolInputError(
                    "agent_kind must be one of \(spawnAgentKinds.joined(separator: ", ")) (got \"\(kind)\")")
            }
            params["agent_kind"] = .string(kind)
        }
        return params
    }

    static let startWork = MCPTool(
        name: "start_work",
        title: "Start work on an issue",
        description: """
            Start a Crow work session on an issue: Crow sets up a worktree and a \
            coding agent for it. With explore, it starts a read-only exploration \
            instead. Takes a GitHub \
            (https://github.com/<owner>/<repo>/issues/<n>), GitLab \
            (…/<group>/<project>/-/issues/<n>) or Jira (…/browse/<KEY>-<n>) issue \
            URL in a repository or project one of the operator's workspaces \
            tracks; Crow rebuilds the URL from its parts, so a query or fragment is \
            dropped. Refused when the operator blocked the primary Manager from \
            MCP writes. Returns once the setup is under way; the new session \
            appears in list_sessions when it is done, and a setup that fails opens \
            a Manager to finish it. Rate \
            limited to 3 starts an hour per grant, shared with every \
            sessions:spawn tool.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "url": .object([
                    "type": .string("string"),
                    "maxLength": .int(MCPSpawnURL.maxInputLength),
                    "description": .string("The issue URL, such as https://github.com/acme/widgets/issues/42."),
                ]),
                "explore": .object([
                    "type": .string("boolean"),
                    "description": .string("Start a read-only exploration session instead of implementing it."),
                ]),
            ]),
            "required": .array([.string("url")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsSpawn,
        backingMethods: ["work-on-issue"],
        runAs: { arguments, invoke, caller in
            let params = try startWorkParams(arguments, caller: caller)
            let result = try await invoke("work-on-issue", params)
            return .object(pick(result, ["ok", "url", "explore"]))
        })

    /// Validate `start_work` arguments and build the `work-on-issue` params,
    /// with the canonical URL, never the caller's string.
    static func startWorkParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        let url = try spawnURL(arguments, expecting: .issue)
        var explore = false
        if let raw = arguments["explore"], raw != .null {
            guard let value = raw.boolValue else { throw MCPToolInputError("explore must be true or false") }
            explore = value
        }
        return [
            "url": .string(url.canonical),
            "explore": .bool(explore),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "start_work").json,
        ]
    }

    static let startReview = MCPTool(
        name: "start_review",
        title: "Start a review of a pull request",
        description: """
            Start a Crow review session on a GitHub pull request \
            (https://github.com/<owner>/<repo>/pull/<n>) in a repository one of \
            the operator's workspaces tracks: Crow clones it and starts a review \
            agent. Crow rebuilds the URL from its parts, so a query, fragment or \
            /files suffix is dropped. Rate limited to 3 starts an hour per grant, \
            shared with every sessions:spawn tool. \
            Returns the review's session_id; if a review of that pull request is \
            already open, that session's id. runtime picks where the review agent \
            runs: terminal (a tmux pane) or sdk (Crow's SDK runtime, which loads \
            none of the pull request's own .claude/ config); omitted, the \
            operator's default for reviews applies.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "url": .object([
                    "type": .string("string"),
                    "maxLength": .int(MCPSpawnURL.maxInputLength),
                    "description": .string("The pull request URL, such as https://github.com/acme/widgets/pull/7."),
                ]),
                "runtime": .object([
                    "type": .string("string"),
                    "enum": .array([.string("terminal"), .string("sdk")]),
                    "description": .string(
                        "terminal or sdk. sdk needs the SDK runtime turned on and Claude Code as the review agent."),
                ]),
            ]),
            "required": .array([.string("url")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsSpawn,
        backingMethods: ["start-review"],
        runAs: { arguments, invoke, caller in
            let params = try startReviewParams(arguments, caller: caller)
            let result = try await invoke("start-review", params)
            return .object(pick(result, ["session_id", "url"]))
        })

    /// Validate `start_review` arguments and build the `start-review` params,
    /// with the canonical URL, never the caller's string.
    static func startReviewParams(
        _ arguments: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        let url = try spawnURL(arguments, expecting: .pullRequest)
        var params: [String: JSONValue] = [
            "url": .string(url.canonical),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "start_review").json,
        ]
        // crow#1635. Only the two values pass; the daemon checks an `sdk`
        // against the flag and the review agent.
        switch arguments["runtime"] {
        case nil, .null?: break
        case .string(let raw)? where raw == "terminal" || raw == "sdk": params["runtime"] = .string(raw)
        default: throw MCPToolInputError("runtime must be terminal or sdk")
        }
        return params
    }

    static let exploreTodo = MCPTool(
        name: "explore_todo",
        title: "Explore a Crow Scratch item",
        description: """
            Explore a Scratch item: Crow opens a Manager, a coding agent at the dev \
            root with the operator's permissions, briefed to read the item, look \
            at the related code and report what it means and a next step, without \
            filing a ticket or starting work. The Manager uses the item's own \
            workspace and agent. If the item's Manager is already running, Crow \
            rewrites its brief and types a one-line pointer to it instead, and \
            refuses when that agent isn't at its prompt or the operator blocked \
            it from MCP writes. The brief shows the item's text, note and tags \
            behind [via MCP: <client> <id>]. Rate limited to 3 starts an hour per \
            grant, shared with every sessions:spawn tool. Takes the id from \
            list_todos.
            """,
        inputSchema: todoDispatchSchema,
        scope: .sessionsSpawn,
        backingMethods: ["todo-explore"],
        runAs: { arguments, invoke, caller in
            let params = try todoDispatchParams(arguments, caller: caller, tool: "explore_todo")
            return .object(todoDispatchResult(try await invoke("todo-explore", params)))
        })

    static let ticketTodo = MCPTool(
        name: "ticket_todo",
        title: "Turn a Crow Scratch item into a ticket",
        description: """
            Ticket a Scratch item: Crow opens a Manager, a coding agent at the dev \
            root with the operator's permissions, that runs /crow-diagnose on the \
            item and files the ticket or epic it should be (or parks or drops it \
            with a reason), then links what it filed back to the item. The \
            Manager uses the item's own workspace and agent. Refused when the \
            item already has a ticket; a second call within 15 minutes returns \
            already_dispatched and opens nothing. If the item's Manager is \
            already running, Crow points it at the new brief instead, under the \
            same conditions as explore_todo. The brief shows the item's text, \
            note and tags behind [via MCP: <client> <id>]. Rate limited to 3 \
            starts an hour per grant, shared with every sessions:spawn tool. \
            Takes the id from list_todos.
            """,
        inputSchema: todoDispatchSchema,
        scope: .sessionsSpawn,
        backingMethods: ["todo-ticket"],
        runAs: { arguments, invoke, caller in
            let params = try todoDispatchParams(arguments, caller: caller, tool: "ticket_todo")
            return .object(todoDispatchResult(try await invoke("todo-ticket", params)))
        })

    static let todoDispatchSchema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "todo_id": .object([
                "type": .string("string"),
                "description": .string("Todo UUID, as returned by list_todos."),
            ]),
        ]),
        "required": .array([.string("todo_id")]),
        "additionalProperties": .bool(false),
    ])

    /// `explore_todo` / `ticket_todo` params: the item id and the caller, and
    /// nothing else. The RPCs' one-launch `workspace` and `agent_kind`
    /// overrides aren't offered; crowd's MCP mode ignores them too.
    static func todoDispatchParams(
        _ arguments: [String: JSONValue], caller: MCPCaller, tool: String
    ) throws -> [String: JSONValue] {
        guard let raw = arguments["todo_id"], raw != .null else { throw MCPToolInputError("todo_id is required") }
        guard let todoID = raw.stringValue else { throw MCPToolInputError("todo_id must be a string") }
        guard let id = UUID(uuidString: todoID) else {
            throw MCPToolInputError(
                "todo_id must be a UUID (got \"\(todoID)\") — use the id from list_todos, not the item text")
        }
        return [
            "todo_id": .string(id.uuidString),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: tool).json,
        ]
    }

    static func todoDispatchResult(_ result: [String: JSONValue]) -> [String: JSONValue] {
        var out = pick(result, [
            "session_id", "name", "workspace_name", "seeded", "marked_as", "warning", "already_dispatched",
        ])
        if let todo = result["todo"]?.objectValue { out["todo"] = .object(pick(todo, todoFields)) }
        return out
    }

    private static func spawnURL(
        _ arguments: [String: JSONValue], expecting kind: MCPSpawnURL.Kind
    ) throws -> MCPSpawnURL {
        guard let raw = arguments["url"], raw != .null else { throw MCPToolInputError("url is required") }
        guard let url = raw.stringValue else { throw MCPToolInputError("url must be a string") }
        do {
            return try MCPSpawnURL.parse(url, expecting: kind)
        } catch let error as MCPSpawnURL.Refusal {
            throw MCPToolInputError(error.message)
        }
    }

    /// An optional string argument: nil when absent or null, an error when it
    /// is some other type.
    private static func optionalArgument(_ arguments: [String: JSONValue], _ key: String) throws -> String? {
        guard let raw = arguments[key], raw != .null else { return nil }
        guard let value = raw.stringValue else { throw MCPToolInputError("\(key) must be a string") }
        return value
    }
}

/// The rules `sessions:spawn` puts on what a caller sends (ADR 0019, CROW-1561),
/// shared by the tool layer and crowd's MCP mode of `create-manager`.
public enum MCPSpawnGuard {
    /// Room for the `[via MCP: …] ` marker inside `create-manager`'s own cap.
    public static let maxPromptBytes = ManagerCreation.maxPromptBytes - 512
    public static let maxWorkspaceLength = 256

    /// Why `prompt` can't start a Manager, or nil. Newlines and tabs are fine, as
    /// for `send_prompt` (crow#1792): the prompt reaches the agent as one argv
    /// string, never pasted. Other control characters (NUL, escape sequences)
    /// are not.
    public static func promptProblem(_ prompt: String) -> String? {
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "prompt is required" }
        let bytes = prompt.utf8.count
        if bytes > maxPromptBytes {
            return "prompt is \(bytes) bytes; the limit is \(maxPromptBytes)"
        }
        if prompt.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && MCPPromptText.isControl($0) }) {
            return "prompt can't contain control characters other than newlines and tabs"
        }
        return nil
    }

    public static func workspaceProblem(_ workspace: String) -> String? {
        if workspace.trimmingCharacters(in: .whitespaces).isEmpty { return "workspace must not be blank" }
        if workspace.count > maxWorkspaceLength { return "workspace is longer than \(maxWorkspaceLength) characters" }
        if workspace.unicodeScalars.contains(where: MCPPromptText.isControl) {
            return "workspace can't contain control characters"
        }
        return nil
    }

    /// `create-manager`'s params in its MCP mode: `prompt` (required, checked,
    /// and marked with the caller), `name`, `workspace` and `agent_kind`, and
    /// nothing else. `from_session` is refused rather than dropped, so a caller
    /// that tries to borrow a Manager's workspace hears why it can't.
    public static func createManagerParams(
        _ params: [String: JSONValue], caller: MCPCaller
    ) throws -> [String: JSONValue] {
        if let from = params["from_session"], from != .null {
            throw Refusal(message: "create_manager can't borrow another session's workspace: from_session isn't accepted over MCP")
        }
        guard let prompt = params["prompt"]?.stringValue else {
            throw Refusal(message: "create_manager needs a prompt")
        }
        if let problem = promptProblem(prompt) { throw Refusal(message: problem) }
        var out: [String: JSONValue] = ["prompt": .string(MCPRemoteMarker.mark(prompt, caller: caller))]
        for key in ["name", "workspace", "agent_kind"] {
            if let value = params[key], value != .null { out[key] = value }
        }
        return out
    }

    public struct Refusal: Error, LocalizedError {
        public let message: String
        public init(message: String) { self.message = message }
        public var errorDescription: String? { message }
    }
}

/// An issue or pull request URL a `sessions:spawn` tool will open (ADR 0019,
/// CROW-1561 3g), parsed into the parts it was validated from.
///
/// The page at the URL becomes a new agent's brief, and the URL an argument of
/// `setup.sh`. So a caller's string is never forwarded: ``parse(_:expecting:)`` checks the shape, ``trackingWorkspace(in:)``
/// checks that a configured workspace tracks the repository, and only
/// ``canonical``, rebuilt from scheme, host, repository and an integer number,
/// reaches the RPC. Userinfo and ports are refused; a query or fragment is
/// dropped. A host-and-path allowlist alone would still pass
/// `https://github.com/acme/widgets/issues/1?;id`.
public struct MCPSpawnURL: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case issue
        case pullRequest
    }

    public enum Provider: String, Sendable {
        case github, gitlab, jira
    }

    public static let maxInputLength = 2048
    static let githubHost = "github.com"

    public let provider: Provider
    public let kind: Kind
    /// Lowercased.
    public let host: String
    /// `owner/repo` on GitHub, `group/…/project` on GitLab, the project key on Jira.
    public let repo: String
    public let number: Int

    /// The URL rebuilt from the validated parts. Only `https`, the host, the
    /// repository's validated segments and the number: no userinfo, port,
    /// query or fragment, and no character a shell treats specially.
    public var canonical: String {
        switch provider {
        case .github:
            return "https://\(Self.githubHost)/\(repo)/\(kind == .issue ? "issues" : "pull")/\(number)"
        case .gitlab:
            return "https://\(host)/\(repo)/-/issues/\(number)"
        case .jira:
            return "https://\(host)/browse/\(repo)-\(number)"
        }
    }

    public struct Refusal: Error, LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// Parse and shape-check `raw`. Doesn't look at configuration: see
    /// ``trackingWorkspace(in:)``.
    public static func parse(_ raw: String, expecting kind: Kind) throws -> MCPSpawnURL {
        let shapes = kind == .issue
            ? "a GitHub issue (https://github.com/<owner>/<repo>/issues/<n>), a GitLab issue "
                + "(https://<host>/<group>/<project>/-/issues/<n>) or a Jira issue (https://<site>/browse/<KEY>-<n>)"
            : "a GitHub pull request (https://github.com/<owner>/<repo>/pull/<n>)"
        func refuse(_ why: String) -> Refusal { Refusal(message: "url must be \(shapes): \(why)") }

        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { throw Refusal(message: "url is required") }
        guard text.count <= maxInputLength else { throw refuse("it is longer than \(maxInputLength) characters") }
        guard !text.unicodeScalars.contains(where: { MCPPromptText.isControl($0) || $0.properties.isWhitespace }) else {
            throw refuse("it contains whitespace or control characters")
        }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host, !rawHost.isEmpty else {
            throw refuse("it isn't a well-formed URL")
        }
        guard scheme == "https" || scheme == "http" else { throw refuse("it isn't an http(s) URL") }
        guard components.user == nil, components.password == nil else { throw refuse("it carries a user name or password") }
        guard components.port == nil else { throw refuse("it names a port") }
        let host = rawHost.lowercased()
        guard host.range(of: #"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$"#,
                         options: .regularExpression) != nil else {
            throw refuse("its host isn't a plain domain name")
        }
        let path = components.percentEncodedPath
        guard !path.contains("%") else { throw refuse("its path is percent-encoded") }
        guard path.hasPrefix("/") else { throw refuse("it has no path") }
        var segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if segments.last == "" { segments.removeLast() }  // one trailing slash
        guard !segments.contains("") else { throw refuse("its path has an empty segment") }

        // GitHub: owner/repo/(issues|pull)/n, and for a pull request an
        // optional tab after the number, which is dropped.
        if host == githubHost {
            let marker = kind == .issue ? "issues" : "pull"
            let fits = segments.count == 4
                || (kind == .pullRequest && segments.count > 4 && isPullRequestTab(segments.dropFirst(4)))
            guard fits, segments[2] == marker else {
                throw refuse("the path isn't /<owner>/<repo>/\(marker)/<number>")
            }
            let owner = segments[0], repo = segments[1]
            guard isGitHubOwner(owner), isRepoSegment(repo) else {
                throw refuse("\(owner)/\(repo) isn't a valid owner/repo")
            }
            return MCPSpawnURL(provider: .github, kind: kind, host: host, repo: owner + "/" + repo,
                               number: try number(segments[3], refuse))
        }
        guard kind == .issue else { throw refuse("start_review takes GitHub pull requests only") }

        // Jira: /browse/KEY-n
        if segments.count == 2, segments[0] == "browse" {
            guard segments[1].range(of: #"^[A-Z][A-Z0-9]{1,19}-[0-9]+$"#, options: .regularExpression) != nil,
                  let dash = segments[1].lastIndex(of: "-") else {
                throw refuse("\(segments[1]) isn't a Jira issue key such as PROJ-123")
            }
            let key = String(segments[1][..<dash])
            let n = String(segments[1][segments[1].index(after: dash)...])
            return MCPSpawnURL(provider: .jira, kind: .issue, host: host, repo: key, number: try number(n, refuse))
        }

        // GitLab: /group[/subgroup…]/project/-/issues/n
        if segments.count >= 5, segments[segments.count - 3] == "-", segments[segments.count - 2] == "issues" {
            let repoParts = Array(segments[..<(segments.count - 3)])
            guard repoParts.count >= 2, repoParts.count <= 20, repoParts.allSatisfy(isRepoSegment) else {
                throw refuse("\(repoParts.joined(separator: "/")) isn't a valid group/project path")
            }
            return MCPSpawnURL(provider: .gitlab, kind: .issue, host: host, repo: repoParts.joined(separator: "/"),
                               number: try number(segments[segments.count - 1], refuse))
        }
        throw refuse("the path isn't an issue's")
    }

    /// What GitHub puts after a pull request's number: a tab (`/changes` is the
    /// Files changed page's address now, `/files` its older one), and on some a
    /// commit or a range of them. new-box.js and setup.sh's `link_url_key` know
    /// the same ones.
    private static func isPullRequestTab(_ rest: ArraySlice<String>) -> Bool {
        rest.joined(separator: "/").range(
            of: #"^(files|changes|commits|checks|conflicts)(/[0-9A-Za-z]+(\.{2,3}[0-9A-Za-z]+)?)?$"#,
            options: .regularExpression) != nil
    }

    /// Parse `raw`, then require a configured workspace to track it. What crowd
    /// runs in the MCP mode of `work-on-issue` and `start-review`.
    public static func tracked(_ raw: String, expecting kind: Kind, config: AppConfig) throws -> MCPSpawnURL {
        let url = try parse(raw, expecting: kind)
        guard url.trackingWorkspace(in: config) != nil else {
            let what = url.provider == .jira ? "Jira project \(url.repo) on \(url.host)" : "\(url.repo) on \(url.host)"
            throw Refusal(message:
                "\(what) isn't tracked by any Crow workspace. Over MCP, Crow opens only issues and pull requests "
                + "in repositories a workspace lists (Settings → Workspaces: always-include or auto-review repos), "
                + "or in a Jira workspace's project.")
        }
        return url
    }

    /// The first configured workspace that tracks this URL's repository, or nil.
    ///
    /// GitHub and GitLab: a workspace on that provider (and, for GitLab, that
    /// host) whose always-include or auto-review patterns match the repository,
    /// the same membership ``AppConfig/workspace(forRepoSlug:)`` uses. Jira: a
    /// workspace whose tasks are on Jira, whose site is this host, and whose
    /// project key is this one.
    public func trackingWorkspace(in config: AppConfig) -> WorkspaceInfo? {
        config.workspaces.first { workspace in
            switch provider {
            case .github:
                return workspace.provider.lowercased() == "github"
                    && repoMatchesPatterns(repo, patterns: workspace.alwaysInclude + workspace.autoReviewRepos)
            case .gitlab:
                return workspace.provider.lowercased() == "gitlab"
                    && Self.normalizedHost(workspace.host ?? "gitlab.com") == host
                    && repoMatchesPatterns(repo, patterns: workspace.alwaysInclude + workspace.autoReviewRepos)
            case .jira:
                return workspace.derivedTaskProvider.lowercased() == "jira"
                    && workspace.jiraSite.map(Self.normalizedHost) == host
                    && workspace.jiraProjectKey?.trimmingCharacters(in: .whitespaces).uppercased() == repo
            }
        }
    }

    /// `https://Acme.atlassian.net/` → `acme.atlassian.net`.
    public static func normalizedHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespaces).lowercased()
        for scheme in ["https://", "http://"] where host.hasPrefix(scheme) { host.removeFirst(scheme.count) }
        while host.hasSuffix("/") { host.removeLast() }
        return host
    }

    static func isGitHubOwner(_ s: String) -> Bool {
        s.range(of: #"^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$"#, options: .regularExpression) != nil
    }

    static func isRepoSegment(_ s: String) -> Bool {
        s != "." && s != ".." && s.range(of: #"^[A-Za-z0-9_.-]{1,100}$"#, options: .regularExpression) != nil
    }

    private static func number(_ s: String, _ refuse: (String) -> Refusal) throws -> Int {
        guard s.range(of: #"^[0-9]{1,10}$"#, options: .regularExpression) != nil,
              let n = Int(s), n > 0, n <= Int(Int32.max) else {
            throw refuse("\(s) isn't an issue or pull request number")
        }
        return n
    }
}
