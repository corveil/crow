import CrowCore
import Foundation

/// How a tool reaches the daemon: the same `(method, params) -> result` shape
/// `CommandRouter.Handler` has, so the daemon can pass its router straight in and
/// the CLI can pass a Unix-socket round trip.
public typealias MCPInvoke = @Sendable (String, [String: JSONValue]) async throws -> [String: JSONValue]

/// One MCP tool.
public struct MCPTool: Sendable {
    public let name: String
    public let title: String
    public let description: String
    public let inputSchema: JSONValue
    /// The single scope a caller must hold to see *or* call this tool.
    public let scope: MCPScope
    /// Every RPC method this tool calls. Gated against `ParityLedger` by
    /// `MCPLedgerExportTests`, so a tool cannot quietly start calling a method
    /// nobody approved for export, or call a write under a read scope.
    public let backingMethods: Set<String>
    /// The tool body. Most tools ignore the caller; a guarded write
    /// (`sessions:prompt`, CROW-1562; `sessions:status`, CROW-1564;
    /// `sessions:spawn`, CROW-1563) forwards it
    /// to crowd as `mcp_origin`.
    let body: @Sendable ([String: JSONValue], @escaping MCPInvoke, MCPCaller) async throws -> JSONValue

    /// A tool that doesn't need to know who is calling.
    public init(
        name: String, title: String, description: String, inputSchema: JSONValue,
        scope: MCPScope, backingMethods: Set<String>,
        run: @escaping @Sendable ([String: JSONValue], @escaping MCPInvoke) async throws -> JSONValue
    ) {
        self.init(
            name: name, title: title, description: description, inputSchema: inputSchema,
            scope: scope, backingMethods: backingMethods,
            runAs: { arguments, invoke, _ in try await run(arguments, invoke) })
    }

    /// A tool that acts on the caller's behalf: crowd's MCP write guard needs
    /// the authenticated caller for its audit line, remote marker and rate
    /// limit (CROW-1562, ADR 0019 CROW-1561).
    public init(
        name: String, title: String, description: String, inputSchema: JSONValue,
        scope: MCPScope, backingMethods: Set<String>,
        runAs: @escaping @Sendable ([String: JSONValue], @escaping MCPInvoke, MCPCaller) async throws -> JSONValue
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.scope = scope
        self.backingMethods = backingMethods
        self.body = runAs
    }

    /// Run the tool. `caller` defaults to a local stdio caller.
    public func run(
        _ arguments: [String: JSONValue], _ invoke: @escaping MCPInvoke, caller: MCPCaller = .stdio
    ) async throws -> JSONValue {
        try await body(arguments, invoke, caller)
    }

    public var definitionJSON: JSONValue {
        .object([
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
        ])
    }
}

/// An input the model got wrong — surfaced as a tool execution error
/// (`isError: true`) rather than a protocol error, so the model can self-correct.
public struct MCPToolInputError: Error {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// The **closed allowlist** of everything MCP can reach (CROW-1004).
///
/// This is the security boundary, and it is an allowlist by construction: there is
/// no passthrough tool, no "call any RPC" escape hatch, and no way to name a method
/// from the wire. A caller can invoke exactly the methods named in some tool's
/// `backingMethods`, with parameters this file builds.
///
/// That is what keeps the local-only RPCs (`gateway-*`, `web-password-*`,
/// `run-setup`, `hook-event`, `open-in-vscode`/`open-terminal`) unreachable over MCP
/// on **both** transports — including the stdio bridge, which speaks to the daemon
/// over the Unix socket and therefore bypasses
/// `RPCWebSocketHandler.localOnlyDenial` entirely. The gate there is this list, not
/// the transport.
///
/// Reads by default; writes only by name. Every tool reads except `add_todo`,
/// which adds a Scratch item under `todos:write` (CROW-1491); `send_prompt`
/// and `answer_question`, which type into a running agent under
/// `sessions:prompt` (CROW-1562), and `approve_request` and
/// `interrupt_session`, which answer an SDK session's approval and stop its
/// turn under the same scope (crow#1623); `set_session_status`, which moves a work
/// session along the board under `sessions:status` (CROW-1564), and
/// `retry_auto_merge`, which clears the auto-merge watcher's latches on a
/// stuck PR under the same scope (CROW-1793); `set_merge_setting`, which sets
/// a session's PR to Ship, Ask me or Hold under `sessions:merge`; and
/// `create_manager`, `start_work` and `start_review`, which start a new agent
/// under `sessions:spawn` (CROW-1563), as do `explore_todo` and `ticket_todo`
/// on a Scratch item (#1496) and `spawn_child`, a session's child that owns
/// one PR (crow#1823), each under its ADR 0019 amendment.
/// `MCPLedgerExportTests` fails the build if a write method is exported without
/// `.write(scope:)` at a write scope, and pins the exported write set, so a second
/// write tool is a reviewed edit to that test as well as to this file.
public enum MCPToolCatalog {

    /// Every tool, in a stable order. The spec asks for deterministic ordering so
    /// clients can cache the list and prompt caches stay warm.
    public static let all: [MCPTool] = [
        boardSummary, listSessions, getSession, listStuckSessions,
        // CROW-1716, sessions:read. Defined in MCPDecisionPages.swift.
        listPages, getPage,
        listTickets, listReviews,
        listTodos, getTodo, addTodo,
        // CROW-1559, transcripts:read. Defined in MCPSessionActivity.swift.
        getSessionActivity,
        // CROW-1562 and crow#1623, sessions:prompt. Defined in MCPSessionPrompt.swift.
        sendPrompt, answerQuestion, approveRequest, interruptSession,
        // CROW-1564, sessions:status. Defined in MCPSessionStatus.swift.
        setSessionStatus,
        // CROW-1793, sessions:status. Defined in MCPAutoMergeRetry.swift.
        retryAutoMerge,
        // CROW-1563 and #1496, sessions:spawn. Defined in MCPSessionSpawn.swift.
        createManager, startWork, startReview, exploreTodo, ticketTodo,
        // crow#1823, sessions:spawn. Defined in MCPSpawnChild.swift.
        spawnChild,
        // sessions:merge. Defined in MCPMergeSetting.swift.
        setMergeSetting,
    ]

    /// The tools a caller holding `scopes` may see and call.
    ///
    /// This filters `tools/list`, not just `tools/call` — a deny-after-call still
    /// teaches the model that a tool exists, which is the leak the ticket is closing.
    /// The spec explicitly permits varying the set by authorization: credentials are
    /// per-request input, not connection state.
    public static func tools(for scopes: Set<MCPScope>) -> [MCPTool] {
        all.filter { scopes.contains($0.scope) }
    }

    /// Look up a tool the caller is allowed to use. Returns nil both when the tool
    /// does not exist and when the caller's scopes do not cover it — deliberately
    /// indistinguishable, so probing `tools/call` cannot enumerate what is hidden.
    public static func tool(named name: String, scopes: Set<MCPScope>) -> MCPTool? {
        tools(for: scopes).first { $0.name == name }
    }

    /// Every method reachable through some tool — the export set the ledger gates.
    public static var exportedMethods: Set<String> {
        all.reduce(into: Set<String>()) { $0.formUnion($1.backingMethods) }
    }

    // MARK: - Tools

    static let boardSummary = MCPTool(
        name: "get_board_summary",
        title: "Crow board summary",
        description: """
            Counts of Crow sessions by status (active, inReview, completed, \
            archived), with the session names under each, and by where the sidebar \
            shows them (by_state: needs_you waits on the operator, working is every \
            other open session, later is snoozed, done is finished). Start here to \
            get the shape of the board before drilling into a specific session.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "include_managers": .object([
                    "type": .string("boolean"),
                    "description": .string(
                        "Include Manager sessions in the counts. Defaults to false — a Manager is Crow's own orchestrator, not a unit of work."),
                ]),
            ]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsRead,
        backingMethods: ["list-sessions"],
        run: { arguments, invoke in
            let includeManagers = arguments["include_managers"]?.boolValue ?? false
            let rows = try await sessionRows(invoke)
                .filter { includeManagers || $0["kind"]?.stringValue != "manager" }

            var byStatus: [String: [JSONValue]] = [:]
            var byState: [String: Int] = [:]
            for row in rows {
                if let state = row["state"]?.stringValue { byState[state, default: 0] += 1 }
                let status = row["status"]?.stringValue ?? "unknown"
                byStatus[status, default: []].append(.string(row["name"]?.stringValue ?? ""))
            }
            var counts: [String: JSONValue] = [:]
            var names: [String: JSONValue] = [:]
            for (status, sessionNames) in byStatus {
                counts[status] = .int(sessionNames.count)
                names[status] = .array(sessionNames)
            }
            return .object([
                "total": .int(rows.count),
                "counts": .object(counts),
                "names": .object(names),
                "by_state": .object(byState.mapValues { .int($0) }),
            ])
        })

    static let listSessions = MCPTool(
        name: "list_sessions",
        title: "List Crow sessions",
        description: """
            Crow sessions with their status, agent, linked ticket and worktree, and \
            what each one needs the operator for (needs_you). Filter by status, \
            state or kind. Use get_session for one session's full detail.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "status": .object([
                    "type": .string("string"),
                    "enum": .array(sessionStatuses.map { .string($0) }),
                    "description": .string(
                        "Only sessions in this status. paused is an older name for a snoozed session, and matches those."),
                ]),
                "state": .object([
                    "type": .string("string"),
                    "enum": .array(SessionState.allCases.map { .string($0.rawValue) }),
                    "description": .string(
                        "Only sessions here in the sidebar: needs_you, working, later (snoozed) or done."),
                ]),
                "kind": .object([
                    "type": .string("string"),
                    "enum": .array(sessionKinds.map { .string($0) }),
                    "description": .string("Only sessions of this kind."),
                ]),
                "limit": limitSchema(default: 50),
            ]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsRead,
        backingMethods: ["list-sessions"],
        run: { arguments, invoke in
            let status = try optionalEnum(arguments, "status", allowed: sessionStatuses)
            let state = try optionalEnum(arguments, "state", allowed: SessionState.allCases.map(\.rawValue))
            let kind = try optionalEnum(arguments, "kind", allowed: sessionKinds)
            let limit = try limit(from: arguments, default: 50)

            let rows = try await sessionRows(invoke)
                .filter { status == nil || matches($0, status: status) }
                .filter { state == nil || $0["state"]?.stringValue == state }
                .filter { kind == nil || $0["kind"]?.stringValue == kind }

            let trimmed = rows.prefix(limit).map { row in
                JSONValue.object(scrubRuntimeFields(pick(row, sessionSummaryFields)))
            }
            return .object([
                "sessions": .array(Array(trimmed)),
                "returned": .int(trimmed.count),
                "total_matching": .int(rows.count),
            ])
        })

    static let getSession = MCPTool(
        name: "get_session",
        title: "Get one Crow session",
        description: """
            One session in full: status, agent, linked ticket, timestamps, org goal, \
            and which workspace gateway it launches with, plus its links (the PR among \
            them), its worktrees' repo and branch, and its PR's checks, review and \
            auto-merge / auto-rebase state. Takes the session UUID from list_sessions.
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
        scope: .sessionsRead,
        // `get-session` has the ticket but not the PR, the branch or the checks
        // (CROW-1560). Those live in three other payloads, joined here.
        backingMethods: ["get-session", "list-links", "list-worktrees", "list-sessions-live"],
        run: { arguments, invoke in
            guard let sessionID = arguments["session_id"]?.stringValue, !sessionID.isEmpty else {
                throw MCPToolInputError("session_id is required")
            }
            guard let uuid = UUID(uuidString: sessionID) else {
                throw MCPToolInputError(
                    "session_id must be a UUID (got \"\(sessionID)\") — use the id from list_sessions, not the session name")
            }
            // `get-session` is already written to be safe for a remote reader: it
            // reports `gateway_set` plus a base URL and never the gateway header
            // values, which stay behind the local-only `gateway-get`. It is the one
            // call that can fail the tool (an unknown session).
            let result = scrubRuntimeFields(
                try await invoke("get-session", ["session_id": .string(sessionID)]))

            // The side calls are best-effort: each one that throws just leaves its
            // field out. `list-sessions-live` is keyed by the canonical (upper-case)
            // UUID string, so look the row up by that, not by what the caller typed.
            let canonicalID = uuid.uuidString
            let params: [String: JSONValue] = ["session_id": .string(canonicalID)]
            async let links = try? invoke("list-links", params)
            async let worktrees = try? invoke("list-worktrees", params)
            async let live = try? liveSessions(invoke)
            let extras = sessionDetailExtras(
                links: await links,
                worktrees: await worktrees,
                live: (await live)?[canonicalID]?.objectValue)
            // The `get-session` fields win any collision, so they stay exactly
            // what `crow get-session` prints.
            return .object(result.merging(extras, uniquingKeysWith: { existing, _ in existing }))
        })

    /// The fields `get_session` adds on top of `get-session`, built from the three
    /// side payloads. Each argument is nil when its call failed (or, for `live`,
    /// when this session has no row), and its fields are then left out.
    ///
    /// Nothing here may carry an absolute path, which a remote reader has no use
    /// for and which names the operator's home directory: worktrees give repo and
    /// branch only, a link to a local file is dropped, and any path inside a free
    /// text field (an auto-rebase message quotes git's stderr) is replaced with
    /// `<path>`.
    static func sessionDetailExtras(
        links: [String: JSONValue]?,
        worktrees: [String: JSONValue]?,
        live: [String: JSONValue]?
    ) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]

        let linkRows = (links?["links"]?.arrayValue ?? []).compactMap(\.objectValue)
            .filter { link in link["url"]?.stringValue.map { !isLocalReference($0) } ?? false }
            .map { JSONValue.object(pick($0, ["label", "url", "type", "role"])) }
        if !linkRows.isEmpty { out["links"] = .array(linkRows) }

        let worktreeRows = (worktrees?["worktrees"]?.arrayValue ?? []).compactMap(\.objectValue)
            .map { pick($0, ["repo", "branch"]) }
            .filter { !$0.isEmpty }
            .map { JSONValue.object($0) }
        if !worktreeRows.isEmpty { out["worktrees"] = .array(worktreeRows) }

        if let live {
            // Every live row has a `pr`; `{has_pr: false}` means Crow has no PR
            // status for the session, which is the same as having nothing to add.
            if let pr = live["pr"], pr.objectValue?["has_pr"]?.boolValue == true {
                out["pr"] = pr
            }
            for key in ["auto_merge_state", "auto_rebase_state"] {
                if let state = live[key], state.objectValue != nil { out[key] = state }
            }
        }
        return out.mapValues(redactingPaths)
    }

    /// A link that points at this machine rather than at a web page.
    static func isLocalReference(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("\\") { return true }
        return trimmed.lowercased().hasPrefix("file:")
    }

    /// Paths inside free text, tried left to right, first alternative wins:
    ///
    /// 1. A non-`file:` URL (`https://…`), the only capture group, kept whole, so a
    ///    `/` inside it (`?next=/dashboard`) is never taken for a path.
    /// 2. A quoted path (git quotes them), up to its closing quote.
    /// 3. An unquoted path that starts a word, through the end of its line. Paths
    ///    can hold spaces (`git -C /Users/Example Name/dev status`, which is how a
    ///    failed git command reaches an auto-rebase message), and nothing marks
    ///    where such a path ends, so the rest of the line goes with it.
    ///
    /// A path is a `/` or `~/` followed by a non-space, or a `file:/…` URL. A `/`
    /// that does not start a word (`feature/x`, `and/or`) or stands alone
    /// (`ci / test`) is left alone.
    private static let pathPattern = [
        #"(\b(?!(?i:file):)[A-Za-z][A-Za-z0-9+.\-]*://[^\s'"`<>]*)"#,
        #"(?<=')(?:(?i:file:)(?=/)|~/|/(?=\S))[^'\n]*(?=')"#,
        #"(?<=")(?:(?i:file:)(?=/)|~/|/(?=\S))[^"\n]*(?=")"#,
        #"(?:^|(?<=[\s'"`(\[=]))(?:(?i:file:)(?=/)|~/|/(?=\S))[^\n]*"#,
    ].joined(separator: "|")

    /// `value` with every path in every string replaced by `<path>`.
    static func redactingPaths(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text):
            guard text.contains("/") || text.lowercased().contains("file:") else { return value }
            // Built per call rather than held in a `static let`:
            // `NSRegularExpression` is not `Sendable` on every platform this
            // package builds for. Fails closed: a pattern that does not compile
            // hides the whole string rather than passing a path through.
            guard let regex = try? NSRegularExpression(pattern: pathPattern) else {
                return .string("<path>")
            }
            let ns = NSString(string: text)
            var out = ""
            var cursor = 0
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                out += match.range(at: 1).location != NSNotFound
                    ? ns.substring(with: match.range)
                    : "<path>"
                cursor = match.range.location + match.range.length
            }
            out += ns.substring(from: cursor)
            return .string(out)
        case .array(let items):
            return .array(items.map(redactingPaths))
        case .object(let fields):
            return .object(fields.mapValues(redactingPaths))
        case .int, .double, .bool, .null:
            return value
        }
    }

    static let listStuckSessions = MCPTool(
        name: "list_stuck_sessions",
        title: "List stuck Crow sessions",
        description: """
            Sessions that need a human: waiting on input, failing checks, auto-merge \
            blocked or stalled, auto-rebase stuck, or idle beyond a threshold. Each \
            row explains why, so this is the tool to reach for when asked what needs \
            attention. Once an auto_merge_stuck row's blocker is fixed, \
            retry_auto_merge (sessions:status) has Crow try the merge again.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "min_idle_minutes": .object([
                    "type": .string("integer"),
                    "minimum": .int(0),
                    "description": .string(
                        "How long a session must have been waiting on input before it also counts as idle_too_long. Defaults to 60."),
                ]),
                "include_managers": .object([
                    "type": .string("boolean"),
                    "description": .string("Include Manager sessions. Defaults to false."),
                ]),
            ]),
            "additionalProperties": .bool(false),
        ]),
        scope: .sessionsRead,
        // A genuine join: the two payloads are disjoint. `list-sessions` carries
        // activity/attention; `list-sessions-live` carries pr/auto_merge_state/
        // auto_rebase_state. Neither alone can answer "what is stuck".
        backingMethods: ["list-sessions", "list-sessions-live"],
        run: { arguments, invoke in
            let idleMinutes = try nonNegativeInt(arguments, "min_idle_minutes", default: 60)
            let includeManagers = arguments["include_managers"]?.boolValue ?? false

            let rows = try await sessionRows(invoke)
            let live = try await liveSessions(invoke)
            let now = Date()

            var stuck: [JSONValue] = []
            for row in rows {
                guard includeManagers || row["kind"]?.stringValue != "manager" else { continue }
                // A finished session cannot be stuck; it is finished.
                let status = row["status"]?.stringValue ?? ""
                guard status != "completed", status != "archived" else { continue }
                guard let id = row["id"]?.stringValue else { continue }

                let entry = live[id]?.objectValue ?? [:]
                let reasons = stuckReasons(row: row, live: entry, idleMinutes: idleMinutes, now: now)
                guard !reasons.isEmpty else { continue }

                var out = scrubRuntimeFields(pick(row, sessionSummaryFields))
                out["reasons"] = .array(reasons.map { .object($0) })
                stuck.append(.object(out))
            }
            return .object([
                "sessions": .array(stuck),
                "returned": .int(stuck.count),
                "min_idle_minutes": .int(idleMinutes),
            ])
        })

    static let listTickets = MCPTool(
        name: "list_tickets",
        title: "List the Crow ticket board",
        description: """
            Open issues on the Crow ticket board, with their repo, state, labels, PR \
            link and check status. A row whose linked_session_id is null is one \
            nothing is working yet.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "unassigned_only": .object([
                    "type": .string("boolean"),
                    "description": .string(
                        "Only issues with no Crow session working them (linked_session_id is null). Defaults to false."),
                ]),
                "limit": limitSchema(default: 50),
            ]),
            "additionalProperties": .bool(false),
        ]),
        scope: .boardRead,
        backingMethods: ["list-tickets"],
        run: { arguments, invoke in
            let limit = try limit(from: arguments, default: 50)
            let unassignedOnly = arguments["unassigned_only"]?.boolValue ?? false

            let result = try await invoke("list-tickets", [:])
            var issues = (result["issues"]?.arrayValue ?? []).compactMap(\.objectValue)
            if unassignedOnly {
                issues = issues.filter { $0["linked_session_id"] ?? .null == .null }
            }
            // `body` is the one unbounded field in this payload — a single long
            // issue body can dominate the model's context and crowd out the rest of
            // the board. Everything else is a scalar, so dropping just this keeps
            // the tool usable at 50 rows.
            let trimmed = issues.prefix(limit).map { JSONValue.object(pick($0, ticketFields)) }
            return .object([
                "issues": .array(Array(trimmed)),
                "returned": .int(trimmed.count),
                "total_matching": .int(issues.count),
                "counts": result["counts"] ?? .object([:]),
                "done_last_24h": result["done_last_24h"] ?? .int(0),
                "loading": result["loading"] ?? .bool(false),
                "note": .string("Issue bodies are omitted; open the url for the full text."),
            ])
        })

    static let listReviews = MCPTool(
        name: "list_reviews",
        title: "List the Crow reviews board",
        description: """
            Pull requests on the Crow reviews board, grouped as in_review, \
            not_approved_yet, waiting_on_author, or recently_completed. Every field is \
            bounded, so this is safe to call unfiltered. While `loaded` is false, Crow \
            hasn't read the reviews since it started, so an empty list says nothing yet.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "group": .object([
                    "type": .string("string"),
                    "enum": .array(reviewGroups.map { .string($0) }),
                    "description": .string("Only reviews in this board group."),
                ]),
                "limit": limitSchema(default: 50),
            ]),
            "additionalProperties": .bool(false),
        ]),
        scope: .boardRead,
        backingMethods: ["list-reviews"],
        run: { arguments, invoke in
            let group = try optionalEnum(arguments, "group", allowed: reviewGroups)
            let limit = try limit(from: arguments, default: 50)

            let result = try await invoke("list-reviews", [:])
            var reviews = (result["reviews"]?.arrayValue ?? []).compactMap(\.objectValue)
            if let group {
                reviews = reviews.filter { $0["group"]?.stringValue == group }
            }
            let trimmed = reviews.prefix(limit).map { JSONValue.object($0) }
            return .object([
                "reviews": .array(Array(trimmed)),
                "returned": .int(trimmed.count),
                "total_matching": .int(reviews.count),
                "group_counts": result["group_counts"] ?? .object([:]),
                "group_order": result["group_order"] ?? .array([]),
                "hidden_by_filters": result["hidden_by_filters"] ?? .int(0),
                "loading": result["loading"] ?? .bool(false),
                "loaded": result["loaded"] ?? .bool(false),
            ])
        })

    static let listTodos = MCPTool(
        name: "list_todos",
        title: "List Crow Scratch items",
        description: """
            Items captured in Crow Scratch. Filter by state or tag. \
            Each row includes its provenance trail (explore session, filed ticket, PR).
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "state": .object([
                    "type": .string("string"),
                    "enum": .array(todoStates.map { .string($0) }),
                    "description": .string("Only items in this state."),
                ]),
                "tag": .object([
                    "type": .string("string"),
                    "description": .string("Only items carrying this tag."),
                ]),
                "limit": limitSchema(default: 50),
            ]),
            "additionalProperties": .bool(false),
        ]),
        scope: .todosRead,
        backingMethods: ["todo-list"],
        run: { arguments, invoke in
            let state = try optionalEnum(arguments, "state", allowed: todoStates)
            let tag = arguments["tag"]?.stringValue
            let limit = try limit(from: arguments, default: 50)

            var params: [String: JSONValue] = [:]
            if let state { params["state"] = .string(state) }
            if let tag, !tag.isEmpty { params["tag"] = .string(tag) }
            let result = try await invoke("todo-list", params)
            let todos = (result["todos"]?.arrayValue ?? []).compactMap(\.objectValue)
            let trimmed = todos.prefix(limit).map { JSONValue.object(pick($0, todoFields)) }
            return .object([
                "todos": .array(Array(trimmed)),
                "returned": .int(trimmed.count),
                "total_matching": .int(todos.count),
            ])
        })

    static let getTodo = MCPTool(
        name: "get_todo",
        title: "Get one Crow Scratch item",
        description: """
            One Scratch item in full: text, note, tags, state, and the provenance \
            trail of sessions, tickets and PRs. Takes the id from list_todos.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "todo_id": .object([
                    "type": .string("string"),
                    "description": .string("Todo UUID, as returned by list_todos."),
                ]),
            ]),
            "required": .array([.string("todo_id")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .todosRead,
        backingMethods: ["todo-get"],
        run: { arguments, invoke in
            guard let todoID = arguments["todo_id"]?.stringValue, !todoID.isEmpty else {
                throw MCPToolInputError("todo_id is required")
            }
            guard UUID(uuidString: todoID) != nil else {
                throw MCPToolInputError(
                    "todo_id must be a UUID (got \"\(todoID)\") — use the id from list_todos, not the item text")
            }
            let result = try await invoke("todo-get", ["todo_id": .string(todoID)])
            return .object(result)
        })

    /// Capture only (CROW-1491): it calls `todo-add` and nothing else, so it
    /// cannot edit, drop, or start Explore/Ticket/Work on an item. Explore and
    /// Ticket launch a Manager, so they are `sessions:spawn` tools
    /// (`explore_todo`, `ticket_todo`, #1496); Work and Talk stay unexported.
    ///
    /// The params are built here from a fixed set of keys. In particular
    /// `from_session` is never forwarded: an MCP caller is not a Crow session, and
    /// letting it name one would let it borrow that Manager's workspace and agent.
    static let addTodo = MCPTool(
        name: "add_todo",
        title: "Add a Crow Scratch item",
        description: """
            Capture one item on the Crow Scratch list, where the operator triages it \
            later. Use it for an idea, bug or follow-up worth keeping, not for work \
            that should start now. The item lands in the captured state; it does not \
            start a session. workspace defaults to the operator's Manager workspace. \
            Returns the created item.
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "text": .object([
                    "type": .string("string"),
                    "minLength": .int(1),
                    "maxLength": .int(maxTodoTextLength),
                    "description": .string("The item itself, one line. Required."),
                ]),
                "note": .object([
                    "type": .string("string"),
                    "maxLength": .int(maxTodoNoteLength),
                    "description": .string("Longer context: where it came from, links, detail."),
                ]),
                "tags": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "maxItems": .int(maxTodoTags),
                    "description": .string("Free-form tags, e.g. [\"bug\", \"web\"]."),
                ]),
                "priority": .object([
                    "type": .string("string"),
                    "enum": .array(TodoItem.validPriorities.map { .string($0) }),
                    "description": .string("p1 (most urgent) to p4. Omit when unknown."),
                ]),
                "workspace": .object([
                    "type": .string("string"),
                    "description": .string(
                        "Crow workspace name (case-insensitive) or UUID. Defaults to the operator's Manager workspace."),
                ]),
                "agent_kind": .object([
                    "type": .string("string"),
                    "description": .string(
                        "Coding agent to use when the item is later explored or worked, e.g. claude-code. Defaults to the Manager agent."),
                ]),
            ]),
            "required": .array([.string("text")]),
            "additionalProperties": .bool(false),
        ]),
        scope: .todosWrite,
        backingMethods: ["todo-add"],
        run: { arguments, invoke in
            let params = try addTodoParams(arguments)
            let result = try await invoke("todo-add", params)
            let todo = result["todo"]?.objectValue ?? [:]
            return .object(["todo": .object(pick(todo, todoFields))])
        })

    /// Validate `add_todo` arguments and build the `todo-add` params.
    ///
    /// The daemon validates too; this layer exists so a model gets an actionable
    /// message without a "daemon error" prefix, and so the size caps hold on the
    /// remote path. The caps are generous for a human-sized note and exist only to
    /// keep a misbehaving client from bloating `store.json` one item at a time.
    static func addTodoParams(_ arguments: [String: JSONValue]) throws -> [String: JSONValue] {
        guard let raw = arguments["text"] else { throw MCPToolInputError("text is required") }
        guard let text = raw.stringValue else { throw MCPToolInputError("text must be a string") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MCPToolInputError("text is required") }
        guard trimmed.count <= maxTodoTextLength else {
            throw MCPToolInputError(
                "text is \(trimmed.count) characters; the limit is \(maxTodoTextLength), so put the detail in note")
        }
        var params: [String: JSONValue] = ["text": .string(trimmed)]

        if let note = try optionalString(arguments, "note") {
            guard note.count <= maxTodoNoteLength else {
                throw MCPToolInputError("note must be at most \(maxTodoNoteLength) characters")
            }
            params["note"] = .string(note)
        }
        if let rawTags = arguments["tags"], rawTags != .null {
            guard let items = rawTags.arrayValue else {
                throw MCPToolInputError("tags must be an array of strings")
            }
            let tags = items.compactMap(\.stringValue)
            guard tags.count == items.count else {
                throw MCPToolInputError("tags must be an array of strings")
            }
            guard tags.count <= maxTodoTags else {
                throw MCPToolInputError("at most \(maxTodoTags) tags")
            }
            params["tags"] = .array(tags.map { .string($0) })
        }
        if let priority = try optionalString(arguments, "priority") {
            do {
                if let normalized = try TodoItem.normalizePriority(priority) {
                    params["priority"] = .string(normalized)
                }
            } catch {
                throw MCPToolInputError(TodoItem.invalidPriorityMessage)
            }
        }
        for key in ["workspace", "agent_kind"] {
            if let value = try optionalString(arguments, key) { params[key] = .string(value) }
        }
        return params
    }

    static let maxTodoTextLength = 1_000
    static let maxTodoNoteLength = 20_000
    static let maxTodoTags = 20

    /// An optional string argument: nil when absent, null or blank.
    private static func optionalString(_ arguments: [String: JSONValue], _ key: String) throws -> String? {
        guard let raw = arguments[key], raw != .null else { return nil }
        guard let value = raw.stringValue else { throw MCPToolInputError("\(key) must be a string") }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Shared vocabulary

    /// Mirrors `SessionStatus` / `SessionKind`. Restated rather than derived from
    /// the enums so the JSON Schema shown to a model stays stable if a case is ever
    /// added for internal use — and `MCPToolCatalogTests` pins them equal, so this
    /// cannot drift silently.
    static let sessionStatuses = ["active", "paused", "inReview", "completed", "archived"]
    static let sessionKinds = ["work", "review", "job", "manager"]
    static let reviewGroups = [
        "in_review", "not_approved_yet", "waiting_on_author", "recently_completed",
    ]
    static let todoStates = [
        "captured", "exploring", "ticketed", "working", "done", "parked", "dropped",
    ]

    /// The subset of a `list-sessions` row worth handing a model. Drops the
    /// browser-only rendering fields (`agent_display_name`, `ticket_badge`,
    /// `can_set_project_status`, `labels`, `links`).
    static let sessionSummaryFields = [
        "id", "name", "status", "kind", "agent_kind", "agent_runtime", "locked", "auto_merge",
        "ticket_title", "ticket_url", "ticket_state", "provider", "review_author",
        "org_goal", "repo", "branch", "worktree_path", "activity", "attention",
        "attention_since", "is_explore", "is_cascade",
        // The session that spawned it (crow#1820); null when none was recorded.
        "parent_session_id",
        // Readiness for input (CROW-1475).
        "agent_state", "last_prompt_at", "agent_terminal_id",
        // Context size and cache state (CROW-1493).
        "context",
        // SDK-runtime sessions only (#1621): their rows carry these, terminal
        // sessions' rows don't, and `pick` copies only what a row has.
        "pending_request", "doing_now", "running_subagents", "background_tasks", "last_error_class",
        "working_since", "latest_run_completed_at", "unseen_completion",
        // The session's snooze (crow#1828): every kind's row carries these.
        "snoozed_until", "snoozed_at", "snooze_wake_on", "last_snooze_wake_at", "last_snooze_wake_reason",
        "snooze_woke", "snoozed_for_idle",
        // Where the sidebar shows it, and what it needs the operator for
        // (crow#1987).
        "state", "needs_you",
        // Why a review ended without a verdict (crow#1921); null otherwise.
        "review_failure",
        // Crow stopped prompting about its review (crow#1919); null otherwise.
        "review_prompt_stop",
        // The merge setting (ship, ask or hold), where it came from, and what
        // an approved Ask me PR asks the operator (crow#1977).
        "autonomy", "autonomy_source", "merge_ask",
    ]

    /// Every `list-tickets` field except `body`.
    static let ticketFields = [
        "id", "number", "title", "state", "url", "repo", "provider", "pr_number",
        "pr_url", "updated_at", "project_status", "labels", "author", "created_at",
        "comments_count", "pr_state", "checks", "linked_session_id",
        "linked_session_is_explore",
        // Epics (CROW-1609); the epic's state (CROW-1721).
        "parent_key", "parent_summary", "parent_url", "parent_state", "parent_progress",
        "sub_issues", "is_epic",
    ]

    static let todoFields = [
        "id", "text", "note", "tags", "priority", "state", "links", "workspace", "agent_kind",
        "created_at", "updated_at",
    ]

    // MARK: - Helpers

    private static func sessionRows(_ invoke: @escaping MCPInvoke) async throws -> [[String: JSONValue]] {
        let result = try await invoke("list-sessions", [:])
        return (result["sessions"]?.arrayValue ?? []).compactMap(\.objectValue)
    }

    /// Whether a row is in `status`. No row is `paused` any more: the word
    /// names the snoozed ones (crow#1987).
    static func matches(_ row: [String: JSONValue], status: String?) -> Bool {
        if status == SessionStatus.paused.rawValue { return row["snoozed_until"]?.stringValue != nil }
        return row["status"]?.stringValue == status
    }

    /// `list-sessions-live`'s rows, keyed by upper-case session UUID. Every session
    /// is in it, so a caller picks out the row it needs and nothing else.
    private static func liveSessions(_ invoke: @escaping MCPInvoke) async throws -> [String: JSONValue] {
        (try await invoke("list-sessions-live", [:]))["sessions"]?.objectValue ?? [:]
    }

    /// An SDK session's runtime fields that carry agent-written text
    /// (`doing_now` can be a TodoWrite `activeForm` or a file name,
    /// `pending_request` names a tool, and a `background_tasks` description
    /// can be a subagent's progress) go through the scrubber
    /// `get_session_activity` applies to the same fields (#1621, crow#1696),
    /// whichever tool hands them out. Terminal sessions' rows don't have them.
    static func scrubRuntimeFields(_ row: [String: JSONValue]) -> [String: JSONValue] {
        let scrub = ActivityScrubber(localPath: nil)
        var out = row
        for key in ["doing_now", "pending_request", "needs_you"] {
            if let value = out[key] { out[key] = scrub.clean(value) }
        }
        if let tasks = out["background_tasks"] {
            out["background_tasks"] = scrubBackgroundTasks(tasks.arrayValue ?? [], scrub: scrub)
        }
        return out
    }

    /// Keep only `fields`, and only those actually present — so an absent optional
    /// stays absent rather than becoming an explicit null the model has to reason
    /// about.
    static func pick(_ object: [String: JSONValue], _ fields: [String]) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for field in fields {
            if let value = object[field] { out[field] = value }
        }
        return out
    }

    static func limitSchema(default value: Int) -> JSONValue {
        .object([
            "type": .string("integer"),
            "minimum": .int(1),
            "maximum": .int(maxLimit),
            "description": .string("Maximum rows to return. Defaults to \(value), capped at \(maxLimit)."),
        ])
    }

    static let maxLimit = 200

    static func limit(from arguments: [String: JSONValue], default value: Int) throws -> Int {
        guard let raw = arguments["limit"] else { return value }
        guard let n = raw.intValue else {
            throw MCPToolInputError("limit must be an integer")
        }
        guard n >= 1 else { throw MCPToolInputError("limit must be at least 1") }
        return min(n, maxLimit)
    }

    static func nonNegativeInt(
        _ arguments: [String: JSONValue], _ key: String, default value: Int
    ) throws -> Int {
        guard let raw = arguments[key] else { return value }
        guard let n = raw.intValue, n >= 0 else {
            throw MCPToolInputError("\(key) must be a non-negative integer")
        }
        return n
    }

    /// Validate an optional enum argument here rather than letting it silently match
    /// nothing downstream — "no sessions are inReviewww" is a much worse answer than
    /// "inReviewww is not a status".
    static func optionalEnum(
        _ arguments: [String: JSONValue], _ key: String, allowed: [String]
    ) throws -> String? {
        guard let raw = arguments[key] else { return nil }
        guard let value = raw.stringValue else {
            throw MCPToolInputError("\(key) must be a string")
        }
        guard allowed.contains(value) else {
            throw MCPToolInputError("\(key) must be one of: \(allowed.joined(separator: ", "))")
        }
        return value
    }

    /// Why one session counts as stuck. Empty means it doesn't.
    static func stuckReasons(
        row: [String: JSONValue],
        live: [String: JSONValue],
        idleMinutes: Int,
        now: Date
    ) -> [[String: JSONValue]] {
        var reasons: [[String: JSONValue]] = []

        let activity = row["activity"]?.stringValue
        let attention = row["attention"]?.stringValue
        if activity == "waiting" || (attention?.isEmpty == false) {
            var reason: [String: JSONValue] = [
                "reason": .string("waiting_on_input"),
                "detail": .string(attention ?? "agent is waiting"),
            ]
            if let since = row["attention_since"]?.stringValue {
                reason["since"] = .string(since)
            }
            reasons.append(reason)

            // Idle is a *duration* on top of waiting, not a separate condition —
            // reported only when we know when the wait started. `attention_since`
            // rides on `list-sessions`; without it there is nothing to measure and
            // claiming "idle" would be a guess.
            if let since = row["attention_since"]?.stringValue,
               let waitingSince = ISO8601DateFormatter().date(from: since),
               now.timeIntervalSince(waitingSince) >= Double(idleMinutes) * 60 {
                let minutes = Int(now.timeIntervalSince(waitingSince) / 60)
                reasons.append([
                    "reason": .string("idle_too_long"),
                    "detail": .string("waiting for \(minutes) minutes"),
                    "since": .string(since),
                ])
            }
        }

        // Crow stopped prompting the agent about a review (crow#1919). An open
        // request above already says the session waits on the operator.
        if reasons.isEmpty, let stop = row["review_prompt_stop"]?.objectValue {
            var reason: [String: JSONValue] = ["reason": .string("waiting_on_input")]
            reason["detail"] = stop["message"]
            reason["since"] = stop["since"]
            reasons.append(reason)
        }

        // An approved PR set to Ask me waits for the operator to pick Ship or
        // Hold (crow#1977).
        if let ask = row["merge_ask"]?.objectValue {
            var reason: [String: JSONValue] = ["reason": .string("waiting_on_input")]
            reason["detail"] = ask["message"]
            reason["since"] = ask["since"]
            reasons.append(reason)
        }

        if let pr = live["pr"]?.objectValue, pr["has_pr"]?.boolValue == true {
            let failed = (pr["failed_checks"]?.arrayValue ?? []).compactMap(\.stringValue)
            if pr["checks"]?.stringValue == "failing" || !failed.isEmpty {
                reasons.append([
                    "reason": .string("checks_failing"),
                    "detail": .string(
                        failed.isEmpty ? "checks are failing" : "failing: \(failed.joined(separator: ", "))"),
                ])
            }
        }

        // `AutoMergeState.Phase` has enabled/merged/blocked/stalled/off; only the
        // last two mean nothing is moving. `AutoRebaseState.Phase` has only
        // stalled/blocked — silence there means fine.
        if let reason = watcherReason(live["auto_merge_state"], kind: "auto_merge_stuck",
                                      stuckPhases: ["blocked", "stalled"]) {
            reasons.append(reason)
        }
        if let reason = watcherReason(live["auto_rebase_state"], kind: "auto_rebase_stuck",
                                      stuckPhases: ["blocked", "stalled"]) {
            reasons.append(reason)
        }
        return reasons
    }

    private static func watcherReason(
        _ state: JSONValue?, kind: String, stuckPhases: [String]
    ) -> [String: JSONValue]? {
        guard let state = state?.objectValue,
              let phase = state["phase"]?.stringValue,
              stuckPhases.contains(phase)
        else { return nil }
        var reason: [String: JSONValue] = ["reason": .string(kind), "phase": .string(phase)]
        if let message = state["message"]?.stringValue, !message.isEmpty {
            reason["detail"] = .string(message)
        } else if let why = state["reason"]?.stringValue, !why.isEmpty {
            reason["detail"] = .string(why)
        }
        if let permanent = state["permanent"]?.boolValue {
            reason["permanent"] = .bool(permanent)
        }
        return reason
    }
}
