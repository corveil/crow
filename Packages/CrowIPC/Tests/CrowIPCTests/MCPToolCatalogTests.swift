import CrowCore
import Foundation
import Testing

@testable import CrowIPC

@Suite("MCP stuck-session detection")
struct MCPStuckSessionTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func reasons(
        row: [String: JSONValue],
        live: [String: JSONValue] = [:],
        idleMinutes: Int = 60
    ) -> [String] {
        MCPToolCatalog.stuckReasons(row: row, live: live, idleMinutes: idleMinutes, now: now)
            .compactMap { $0["reason"]?.stringValue }
    }

    private func iso(_ minutesAgo: Int) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(minutesAgo) * 60))
    }

    @Test("A working session is not stuck")
    func workingIsNotStuck() {
        #expect(reasons(row: ["activity": .string("working")]).isEmpty)
        #expect(reasons(row: ["activity": .string("idle")]).isEmpty)
        #expect(reasons(row: [:]).isEmpty)
    }

    @Test("A waiting agent is stuck on input")
    func waitingOnInput() {
        #expect(reasons(row: ["activity": .string("waiting")]) == ["waiting_on_input"])
    }

    @Test("A pending attention notification counts even without a waiting activity")
    func attentionAlone() {
        // `attention` is set by the hook signal sources and can outlive the
        // activity transition; either one means a human is being asked for something.
        #expect(reasons(row: ["attention": .string("permission_prompt")]) == ["waiting_on_input"])
    }

    /// crow#1919: Crow stopped prompting about a review, so the session waits
    /// on the operator. It is one reason, never on top of an open request.
    @Test func aStoppedReviewPromptWaitsOnInput() {
        let stop = JSONValue.object(["message": .string("Crow has stopped asking."), "since": .string("2026-12-23T00:00:00Z")])
        #expect(reasons(row: ["activity": .string("done"), "review_prompt_stop": stop]) == ["waiting_on_input"])
        #expect(reasons(row: ["attention": .string("question"), "review_prompt_stop": stop]) == ["waiting_on_input"])
        #expect(reasons(row: ["activity": .string("done"), "review_prompt_stop": .null]).isEmpty)
        // An approved PR set to Ask me waits for the operator (crow#1977).
        let ask: JSONValue = .object([
            "message": .string("PR #7 is approved. Ship it?"), "since": .string("2026-12-20T10:00:00Z"),
        ])
        #expect(reasons(row: ["activity": .string("done"), "merge_ask": ask]) == ["waiting_on_input"])
        #expect(reasons(row: ["activity": .string("done"), "merge_ask": .null]).isEmpty)
    }

    @Test("An empty attention string does not count")
    func emptyAttentionIsIgnored() {
        #expect(reasons(row: ["attention": .string("")]).isEmpty)
    }

    @Test("Idle is reported on top of waiting once the threshold passes")
    func idleTooLong() {
        let row: [String: JSONValue] = [
            "activity": .string("waiting"),
            "attention_since": .string(iso(120)),
        ]
        #expect(reasons(row: row, idleMinutes: 60) == ["waiting_on_input", "idle_too_long"])
        #expect(reasons(row: row, idleMinutes: 180) == ["waiting_on_input"])
    }

    @Test("Without attention_since, idle is not claimed")
    func idleNeedsATimestamp() {
        // Claiming "idle" with nothing to measure would be a guess presented as a
        // fact, which is worse than omitting the reason.
        #expect(reasons(row: ["activity": .string("waiting")], idleMinutes: 0) == ["waiting_on_input"])
    }

    @Test("Failing checks are detected from either the summary or the failed list")
    func failingChecks() {
        let byState: [String: JSONValue] = [
            "pr": .object(["has_pr": .bool(true), "checks": .string("failing")]),
        ]
        #expect(reasons(row: [:], live: byState) == ["checks_failing"])

        let byList: [String: JSONValue] = [
            "pr": .object([
                "has_pr": .bool(true),
                "checks": .string("pending"),
                "failed_checks": .array([.string("build")]),
            ]),
        ]
        #expect(reasons(row: [:], live: byList) == ["checks_failing"])
    }

    @Test("A session with no PR is not check-stuck")
    func noPRNoCheckFailure() {
        #expect(reasons(row: [:], live: ["pr": .object(["has_pr": .bool(false)])]).isEmpty)
    }

    @Test("Passing checks are not stuck")
    func passingChecks() {
        let live: [String: JSONValue] = [
            "pr": .object([
                "has_pr": .bool(true), "checks": .string("passing"), "failed_checks": .array([]),
            ]),
        ]
        #expect(reasons(row: [:], live: live).isEmpty)
    }

    @Test("Blocked and stalled auto-merge count; enabled and merged do not")
    func autoMergePhases() {
        for phase in ["blocked", "stalled"] {
            let live: [String: JSONValue] = [
                "auto_merge_state": .object(["phase": .string(phase), "message": .string("why")]),
            ]
            #expect(reasons(row: [:], live: live) == ["auto_merge_stuck"])
        }
        for phase in ["enabled", "merged", "off"] {
            let live: [String: JSONValue] = ["auto_merge_state": .object(["phase": .string(phase)])]
            #expect(reasons(row: [:], live: live).isEmpty, "phase \(phase) should not be stuck")
        }
    }

    @Test("Auto-rebase stall is reported")
    func autoRebasePhases() {
        let live: [String: JSONValue] = [
            "auto_rebase_state": .object([
                "phase": .string("stalled"), "reason": .string("dirty-worktree"),
            ]),
        ]
        let detail = MCPToolCatalog.stuckReasons(row: [:], live: live, idleMinutes: 60, now: now)
        #expect(detail.first?["reason"]?.stringValue == "auto_rebase_stuck")
        // Falls back to `reason` when the watcher supplied no human message.
        #expect(detail.first?["detail"]?.stringValue == "dirty-worktree")
    }

    @Test("A session can be stuck for several reasons at once")
    func multipleReasons() {
        let row: [String: JSONValue] = ["activity": .string("waiting")]
        let live: [String: JSONValue] = [
            "pr": .object(["has_pr": .bool(true), "checks": .string("failing")]),
            "auto_rebase_state": .object(["phase": .string("blocked")]),
        ]
        #expect(reasons(row: row, live: live)
            == ["waiting_on_input", "checks_failing", "auto_rebase_stuck"])
    }

    @Test("The permanent flag rides along when the watcher set it")
    func permanentFlag() {
        let live: [String: JSONValue] = [
            "auto_merge_state": .object([
                "phase": .string("blocked"),
                "message": .string("repo disallows auto-merge"),
                "permanent": .bool(true),
            ]),
        ]
        let detail = MCPToolCatalog.stuckReasons(row: [:], live: live, idleMinutes: 60, now: now)
        #expect(detail.first?["permanent"]?.boolValue == true)
    }
}

@Suite("MCP tool argument validation")
struct MCPToolArgumentTests {

    @Test("limit defaults, floors and caps")
    func limits() throws {
        #expect(try MCPToolCatalog.limit(from: [:], default: 50) == 50)
        #expect(try MCPToolCatalog.limit(from: ["limit": .int(10)], default: 50) == 10)
        // Capped rather than rejected: a model asking for "everything" should get a
        // large page, not an error it has to reason about.
        #expect(try MCPToolCatalog.limit(from: ["limit": .int(99_999)], default: 50)
            == MCPToolCatalog.maxLimit)
        #expect(throws: MCPToolInputError.self) {
            try MCPToolCatalog.limit(from: ["limit": .int(0)], default: 50)
        }
        #expect(throws: MCPToolInputError.self) {
            try MCPToolCatalog.limit(from: ["limit": .string("ten")], default: 50)
        }
    }

    @Test("An unknown enum value is an error, not an empty result")
    func enumValidation() throws {
        // "No sessions are inReviewww" is a much worse answer than "inReviewww is
        // not a status" — the first looks like a fact about the board.
        #expect(try MCPToolCatalog.optionalEnum([:], "status", allowed: ["active"]) == nil)
        #expect(try MCPToolCatalog.optionalEnum(
            ["status": .string("active")], "status", allowed: ["active"]) == "active")
        #expect(throws: MCPToolInputError.self) {
            try MCPToolCatalog.optionalEnum(["status": .string("nope")], "status", allowed: ["active"])
        }
    }

    @Test("Non-negative integers reject negatives")
    func nonNegative() throws {
        #expect(try MCPToolCatalog.nonNegativeInt([:], "min_idle_minutes", default: 60) == 60)
        #expect(try MCPToolCatalog.nonNegativeInt(
            ["min_idle_minutes": .int(0)], "min_idle_minutes", default: 60) == 0)
        #expect(throws: MCPToolInputError.self) {
            try MCPToolCatalog.nonNegativeInt(
                ["min_idle_minutes": .int(-1)], "min_idle_minutes", default: 60)
        }
    }

    @Test("pick keeps only present fields")
    func pickOmitsAbsentFields() {
        let picked = MCPToolCatalog.pick(["a": .int(1), "z": .int(9)], ["a", "b"])
        #expect(picked == ["a": .int(1)])
        // An absent optional stays absent rather than becoming an explicit null the
        // model has to interpret.
        #expect(picked["b"] == nil)
    }
}

/// Records every daemon call a tool makes, and answers with a canned result.
private final class InvokeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(String, [String: JSONValue])] = []
    let reply: [String: JSONValue]

    init(reply: [String: JSONValue]) { self.reply = reply }

    var calls: [(String, [String: JSONValue])] {
        lock.withLock { _calls }
    }

    var invoke: MCPInvoke {
        { [self] method, params in
            lock.withLock { _calls.append((method, params)) }
            return reply
        }
    }
}

@Suite("MCP add_todo (CROW-1491)")
struct MCPAddTodoTests {
    static let created: [String: JSONValue] = [
        "todo": .object([
            "id": .string("1E643E4C-7389-40E9-BA2A-B35E0E346191"),
            "text": .string("mcp capture check"),
            "note": .string(""),
            "tags": .array([.string("mcp")]),
            "state": .string("captured"),
            "links": .array([]),
            "workspace": .string("corveil"),
            "agent_kind": .string("claude-code"),
            "created_at": .string("2026-11-20T00:00:00Z"),
            "updated_at": .string("2026-11-20T00:00:00Z"),
            "ticket_requested_at": .string("not for the model"),
        ]),
    ]

    private func run(_ arguments: [String: JSONValue], recorder: InvokeRecorder) async throws -> JSONValue {
        try await MCPToolCatalog.addTodo.run(arguments, recorder.invoke)
    }

    @Test("Happy path: calls todo-add with only the known params and returns the item")
    func happyPath() async throws {
        let recorder = InvokeRecorder(reply: Self.created)
        let result = try await run([
            "text": .string("  mcp capture check  "),
            "note": .string("from a Claude connector"),
            "tags": .array([.string("mcp")]),
            "priority": .string("P2"),
            "workspace": .string("corveil"),
            "agent_kind": .string("claude-code"),
        ], recorder: recorder)

        let calls = recorder.calls
        #expect(calls.count == 1)
        #expect(calls.first?.0 == "todo-add")
        #expect(calls.first?.1 == [
            "text": .string("mcp capture check"),
            "note": .string("from a Claude connector"),
            "tags": .array([.string("mcp")]),
            "priority": .string("p2"),
            "workspace": .string("corveil"),
            "agent_kind": .string("claude-code"),
        ])

        let todo = try #require(result.objectValue?["todo"]?.objectValue)
        #expect(todo["id"]?.stringValue == "1E643E4C-7389-40E9-BA2A-B35E0E346191")
        #expect(todo["text"]?.stringValue == "mcp capture check")
        #expect(todo["state"]?.stringValue == "captured")
        #expect(todo["workspace"]?.stringValue == "corveil")
        #expect(todo["agent_kind"]?.stringValue == "claude-code")
        // Trimmed to the same field set list_todos returns.
        #expect(todo["ticket_requested_at"] == nil)
    }

    @Test("Text alone is enough; optional fields are omitted, not sent blank")
    func minimal() async throws {
        let recorder = InvokeRecorder(reply: Self.created)
        _ = try await run(["text": .string("idea"), "note": .string("   "), "workspace": .null], recorder: recorder)
        #expect(recorder.calls.first?.1 == ["text": .string("idea")])
    }

    @Test("from_session is never forwarded, so a caller cannot borrow a Manager's workspace")
    func fromSessionIsDropped() async throws {
        let recorder = InvokeRecorder(reply: Self.created)
        _ = try await run([
            "text": .string("idea"),
            "from_session": .string("00000000-0000-0000-0000-000000000000"),
        ], recorder: recorder)
        #expect(recorder.calls.first?.1["from_session"] == nil)
    }

    @Test("Missing, blank or non-string text is an input error and calls nothing")
    func missingText() async {
        for arguments: [String: JSONValue] in [[:], ["text": .string("   ")], ["text": .int(3)]] {
            let recorder = InvokeRecorder(reply: Self.created)
            await #expect(throws: MCPToolInputError.self) {
                _ = try await run(arguments, recorder: recorder)
            }
            #expect(recorder.calls.isEmpty)
        }
    }

    @Test("Bad optional arguments are input errors")
    func badOptionals() {
        let bad: [[String: JSONValue]] = [
            ["text": .string("x"), "priority": .string("urgent")],
            ["text": .string("x"), "tags": .string("bug")],
            ["text": .string("x"), "tags": .array([.int(1)])],
            ["text": .string("x"), "workspace": .int(1)],
            ["text": .string(String(repeating: "a", count: MCPToolCatalog.maxTodoTextLength + 1))],
            ["text": .string("x"), "tags": .array(Array(
                repeating: .string("t"), count: MCPToolCatalog.maxTodoTags + 1))],
        ]
        for arguments in bad {
            #expect(throws: MCPToolInputError.self) { try MCPToolCatalog.addTodoParams(arguments) }
        }
    }

    @Test("A daemon refusal (e.g. no workspace resolves) comes back as isError with its message")
    func daemonErrorIsToolError() async throws {
        struct Refused: Error, LocalizedError {
            var errorDescription: String? { "No workspace resolved — pass workspace" }
        }
        let server = MCPServer(serverVersion: "test")
        let outcome = await server.handle(
            MCPRequest(id: .number(1), method: "tools/call", params: [
                "name": .string("add_todo"),
                "arguments": .object(["text": .string("idea")]),
            ]),
            scopes: [.todosWrite],
            invoke: { _, _ in throw Refused() })
        guard case .reply(let response) = outcome, case .result(let result) = response.payload else {
            Issue.record("expected a tool result, got \(outcome)"); return
        }
        #expect(result["isError"] == .bool(true))
        let text = result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
        #expect(text.contains("No workspace resolved"))
    }

    @Test("add_todo needs todos:write: hidden from tools/list and unknown to tools/call otherwise")
    func scopeFiltering() async throws {
        #expect(MCPToolCatalog.tools(for: [.todosRead]).map(\.name) == ["list_todos", "get_todo"])
        #expect(MCPToolCatalog.tools(for: [.todosWrite]).map(\.name) == ["add_todo"])
        #expect(MCPToolCatalog.tool(named: "add_todo", scopes: [.todosRead]) == nil)
        let readOnly = Set(MCPScope.allCases.filter { !$0.isWrite })
        #expect(!MCPToolCatalog.tools(for: readOnly).contains { $0.name == "add_todo" })

        let server = MCPServer(serverVersion: "test")
        let recorder = InvokeRecorder(reply: Self.created)
        let listed = await server.handle(
            MCPRequest(id: .number(1), method: "tools/list", params: [:]),
            scopes: [.todosRead], invoke: recorder.invoke)
        guard case .reply(let listResponse) = listed, case .result(let list) = listResponse.payload else {
            Issue.record("expected tools/list result"); return
        }
        let names = (list["tools"]?.arrayValue ?? []).compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(names == ["list_todos", "get_todo"])

        let called = await server.handle(
            MCPRequest(id: .number(2), method: "tools/call", params: [
                "name": .string("add_todo"), "arguments": .object(["text": .string("x")]),
            ]),
            scopes: [.todosRead], invoke: recorder.invoke)
        guard case .reply(let callResponse) = called, case .error(_, let message, _) = callResponse.payload else {
            Issue.record("expected a protocol error, got \(called)"); return
        }
        #expect(message.contains("Unknown tool"))
        #expect(recorder.calls.isEmpty, "a todos:read token must never reach todo-add")
    }
}

/// Answers each daemon method from a table, throws for the methods in `failing`,
/// and records what was asked.
private final class TableInvoke: @unchecked Sendable {
    struct Refused: Error {}

    private let lock = NSLock()
    private var _calls: [(String, [String: JSONValue])] = []
    let replies: [String: [String: JSONValue]]
    let failing: Set<String>

    init(_ replies: [String: [String: JSONValue]], failing: Set<String> = []) {
        self.replies = replies
        self.failing = failing
    }

    var calls: [(String, [String: JSONValue])] { lock.withLock { _calls } }

    var invoke: MCPInvoke {
        { [self] method, params in
            lock.withLock { _calls.append((method, params)) }
            if failing.contains(method) { throw Refused() }
            return replies[method] ?? [:]
        }
    }
}

@Suite("MCP get_session joins links, worktrees and the live row (CROW-1560)")
struct MCPGetSessionTests {
    // Synthetic ids, URLs and paths only.
    static let sessionID = "6F1C2B0A-3D4E-4F5A-8B9C-0D1E2F3A4B5C"
    static let otherID = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"

    static let session: [String: JSONValue] = [
        "id": .string(sessionID),
        "name": .string("example-1-widget"),
        "status": .string("active"),
        "kind": .string("work"),
        "ticket_url": .string("https://github.com/example/repo/issues/1"),
        "reviewing_by": .null,
    ]

    static let links: [String: JSONValue] = [
        "links": .array([
            .object([
                "id": .string("11111111-1111-4111-8111-111111111111"),
                "label": .string("Issue #1 (notes: file:///Users/example/notes.md)"),
                "url": .string("https://github.com/example/repo/issues/1"),
                "type": .string("ticket"),
            ]),
            .object([
                "id": .string("22222222-2222-4222-8222-222222222222"),
                "label": .string("PR #1"),
                "url": .string("https://github.com/example/repo/pull/1"),
                "type": .string("pr"),
                "role": .string("primary"),
            ]),
            // A secondary link (crow#1757) keeps its role; `pinned` is dropped.
            .object([
                "id": .string("33333333-3333-4333-8333-333333333333"),
                "label": .string("Results dashboard"),
                "url": .string("https://dash.example.com/run/7"),
                "type": .string("custom"),
                "role": .string("secondary"),
                "pinned": .bool(true),
            ]),
            // A custom link to a local file names the operator's home directory.
            .object([
                "id": .string("33333333-3333-4333-8333-333333333333"),
                "label": .string("Notes"),
                "url": .string("file:///Users/example/notes.md"),
                "type": .string("custom"),
            ]),
            .object([
                "id": .string("44444444-4444-4444-8444-444444444444"),
                "label": .string("Scratch"),
                "url": .string("/Users/example/scratch.txt"),
                "type": .string("custom"),
            ]),
        ]),
    ]

    static let worktrees: [String: JSONValue] = [
        "worktrees": .array([.object([
            "id": .string("55555555-5555-4555-8555-555555555555"),
            "repo": .string("repo"),
            "path": .string("/Users/example/dev/example/repo-1-widget"),
            "branch": .string("feature/repo-1-widget"),
            "primary": .bool(true),
        ])]),
    ]

    static let live: [String: JSONValue] = [
        "sessions": .object([
            sessionID: .object([
                "remote_control_active": .bool(false),
                "can_dispatch": .bool(true),
                "pr": .object([
                    "has_pr": .bool(true),
                    "checks": .string("failing"),
                    "review": .string("reviewRequired"),
                    "merge": .string("mergeable"),
                    "failed_checks": .array([.string("ci / test")]),
                    "reviewing_by": .null,
                ]),
                "pr_link": .object([
                    "label": .string("PR #1"),
                    "url": .string("https://github.com/example/repo/pull/1"),
                ]),
                "auto_merge_state": .object([
                    "phase": .string("enabled"),
                    "reason": .string("already-enabled"),
                    // Unquoted, with a space in the home directory: the shape
                    // `GitError.errorDescription` gives a failed git command.
                    "message": .string(
                        "Auto-merge is enabled. Last error: git -C /Users/Example Name/dev/repo status --porcelain"),
                    "permanent": .bool(false),
                ]),
                "auto_rebase_state": .object([
                    "phase": .string("blocked"),
                    "reason": .string("rebase-failed"),
                    "message": .string(
                        "Last error: fatal: Unable to create '/Users/example/dev/example/repo-1-widget/.git/index.lock': File exists."),
                    "permanent": .bool(true),
                ]),
            ]),
            otherID: .object([
                "pr": .object([
                    "has_pr": .bool(true),
                    "checks": .string("passing"),
                    "failed_checks": .array([.string("other-session-check")]),
                ]),
            ]),
        ]),
    ]

    static var allReplies: [String: [String: JSONValue]] {
        ["get-session": session, "list-links": links, "list-worktrees": worktrees, "list-sessions-live": live]
    }

    private func run(_ table: TableInvoke, id: String = sessionID) async throws -> [String: JSONValue] {
        let result = try await MCPToolCatalog.getSession.run(["session_id": .string(id)], table.invoke)
        return try #require(result.objectValue)
    }

    /// Every string anywhere in `value`.
    private func strings(in value: JSONValue) -> [String] {
        switch value {
        case .string(let s): return [s]
        case .array(let items): return items.flatMap(strings(in:))
        case .object(let fields): return fields.values.flatMap(strings(in:))
        default: return []
        }
    }

    @Test("A work session gets its links, worktrees and live PR state")
    func workSession() async throws {
        let table = TableInvoke(Self.allReplies)
        let out = try await run(table)

        #expect(Set(table.calls.map(\.0)) == ["get-session", "list-links", "list-worktrees", "list-sessions-live"])
        for (method, params) in table.calls where method == "list-links" || method == "list-worktrees" {
            #expect(params == ["session_id": .string(Self.sessionID)])
        }

        // The get-session fields are untouched.
        for (key, value) in Self.session { #expect(out[key] == value, "\(key) changed") }

        let links = try #require(out["links"]?.arrayValue)
        #expect(links == [
            .object([
                "label": .string("Issue #1 (notes: <path>"),
                "url": .string("https://github.com/example/repo/issues/1"),
                "type": .string("ticket"),
            ]),
            .object([
                "label": .string("PR #1"),
                "url": .string("https://github.com/example/repo/pull/1"),
                "type": .string("pr"),
                "role": .string("primary"),
            ]),
            .object([
                "label": .string("Results dashboard"),
                "url": .string("https://dash.example.com/run/7"),
                "type": .string("custom"),
                "role": .string("secondary"),
            ]),
        ])

        #expect(out["worktrees"] == .array([.object([
            "repo": .string("repo"),
            "branch": .string("feature/repo-1-widget"),
        ])]))

        let pr = try #require(out["pr"]?.objectValue)
        #expect(pr["checks"]?.stringValue == "failing")
        #expect(pr["failed_checks"] == .array([.string("ci / test")]))
        #expect(out["auto_merge_state"]?.objectValue?["phase"]?.stringValue == "enabled")
        #expect(out["auto_rebase_state"]?.objectValue?["phase"]?.stringValue == "blocked")
    }

    @Test("Only the requested session's live row is used")
    func onlyThisSessionsRow() async throws {
        let out = try await run(TableInvoke(Self.allReplies))
        let text = strings(in: .object(out))
        #expect(!text.contains("other-session-check"))
        #expect(!text.contains(Self.otherID))
        // Live-row fields the ticket did not ask for stay out.
        #expect(out["can_dispatch"] == nil)
        #expect(out["pr_link"] == nil)
        #expect(out["remote_control_active"] == nil)
    }

    @Test("No value in the output is an absolute path")
    func noAbsolutePaths() async throws {
        let out = try await run(TableInvoke(Self.allReplies))
        for text in strings(in: .object(out)) {
            #expect(!text.hasPrefix("/"), "absolute path in output: \(text)")
            #expect(!text.contains("/Users/"), "home path in output: \(text)")
            #expect(!text.contains("file:"), "file URL in output: \(text)")
        }
        // The git error survives, with the path taken out of it.
        let message = out["auto_rebase_state"]?.objectValue?["message"]?.stringValue
        #expect(message == "Last error: fatal: Unable to create '<path>': File exists.")
        #expect(out["auto_merge_state"]?.objectValue?["message"]?.stringValue
            == "Auto-merge is enabled. Last error: git -C <path>")
    }

    @Test("A lower-case session id still finds the live row")
    func lowercaseID() async throws {
        let table = TableInvoke(Self.allReplies)
        let out = try await run(table, id: Self.sessionID.lowercased())
        #expect(out["pr"] != nil)
        // get-session still gets what the caller typed, as before.
        let getSession = table.calls.first { $0.0 == "get-session" }
        #expect(getSession?.1 == ["session_id": .string(Self.sessionID.lowercased())])
    }

    @Test("A Manager with no links, worktrees or PR gets exactly the get-session payload")
    func managerWithNeither() async throws {
        let manager: [String: JSONValue] = [
            "id": .string(Self.sessionID),
            "name": .string("Manager"),
            "kind": .string("manager"),
            "status": .string("active"),
        ]
        let table = TableInvoke([
            "get-session": manager,
            "list-links": ["links": .array([])],
            "list-worktrees": ["worktrees": .array([])],
            // Every session has a live row; a Manager's has no PR status.
            "list-sessions-live": ["sessions": .object([
                Self.sessionID: .object(["pr": .object(["has_pr": .bool(false)])]),
            ])],
        ])
        #expect(try await run(table) == manager)
    }

    @Test("No live row: the live fields are left out, the rest is returned")
    func noLiveRow() async throws {
        var replies = Self.allReplies
        replies["list-sessions-live"] = ["sessions": .object([:])]
        let out = try await run(TableInvoke(replies))
        #expect(out["links"] != nil)
        #expect(out["worktrees"] != nil)
        #expect(out["pr"] == nil)
        #expect(out["auto_merge_state"] == nil)
        #expect(out["auto_rebase_state"] == nil)
    }

    @Test("Each side call fails on its own without failing the tool", arguments: [
        ("list-links", ["links"]),
        ("list-worktrees", ["worktrees"]),
        ("list-sessions-live", ["pr", "auto_merge_state", "auto_rebase_state"]),
    ])
    func sideCallFailure(method: String, dropped: [String]) async throws {
        let out = try await run(TableInvoke(Self.allReplies, failing: [method]))
        let expected: Set<String> = ["links", "worktrees", "pr", "auto_merge_state", "auto_rebase_state"]
        for key in expected {
            if dropped.contains(key) {
                #expect(out[key] == nil, "\(key) should be left out when \(method) fails")
            } else {
                #expect(out[key] != nil, "\(key) should survive a failing \(method)")
            }
        }
        // No null or empty placeholder for what failed.
        #expect(!out.values.contains(.array([])))
        for (key, value) in Self.session { #expect(out[key] == value) }
    }

    @Test("A failing get-session still fails the tool")
    func getSessionFailure() async {
        await #expect(throws: TableInvoke.Refused.self) {
            _ = try await run(TableInvoke(Self.allReplies, failing: ["get-session"]))
        }
    }

    @Test("A get-session field wins a name collision")
    func getSessionFieldsWin() async throws {
        var replies = Self.allReplies
        replies["get-session"] = Self.session.merging(["links": .string("from get-session")]) { $1 }
        let out = try await run(TableInvoke(replies))
        #expect(out["links"] == .string("from get-session"))
    }

    @Test("Path redaction leaves URLs, branches and plain text alone")
    func redaction() {
        func redact(_ s: String) -> String? { MCPToolCatalog.redactingPaths(.string(s)).stringValue }
        #expect(redact("https://github.com/example/repo/pull/1") == "https://github.com/example/repo/pull/1")
        #expect(redact("feature/repo-1-widget") == "feature/repo-1-widget")
        #expect(redact("ci / test") == "ci / test")
        #expect(redact("and/or") == "and/or")
        #expect(redact("/Users/example/x") == "<path>")
        #expect(redact("cd ~/dev/repo failed") == "cd <path>")
        #expect(redact("error: \"/tmp/example/a b\"") == "error: \"<path>\"")
        #expect(redact("in '/Users/Example Name/dev' and /opt/x") == "in '<path>' and <path>")
        // An unquoted path runs to the end of its line: nothing marks where a
        // path with a space in it ends (review on #1567).
        #expect(redact("see (/var/log/x)") == "see (<path>")
        #expect(redact("git -C /Users/example/dev/repo status --porcelain") == "git -C <path>")
        #expect(redact("git -C /Users/Example Name/dev/repo status --porcelain") == "git -C <path>")
        #expect(redact("first /Users/a b\nsecond line") == "first <path>\nsecond line")
        // A file URL is a path, quoted or not; other URLs are kept whole, query and all.
        #expect(redact("file:///Users/example/x") == "<path>")
        #expect(redact("open FILE:///Users/Example Name/x now") == "open <path>")
        #expect(redact("see 'file:///Users/example/x' here") == "see '<path>' here")
        #expect(redact("https://example.com/cb?next=/dashboard") == "https://example.com/cb?next=/dashboard")
        #expect(redact("PR https://github.com/example/repo/pull/1 then /tmp/x")
            == "PR https://github.com/example/repo/pull/1 then <path>")
        #expect(redact("could not read file: permission denied, a/b") == "could not read file: permission denied, a/b")
        #expect(MCPToolCatalog.redactingPaths(.int(3)) == .int(3))
    }

    @Test("Local links are recognised")
    func localReferences() {
        #expect(MCPToolCatalog.isLocalReference("/Users/example/a"))
        #expect(MCPToolCatalog.isLocalReference("~/a"))
        #expect(MCPToolCatalog.isLocalReference("FILE:///a"))
        #expect(!MCPToolCatalog.isLocalReference("https://example.com/a"))
    }
}
