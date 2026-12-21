import CrowCore
import Foundation
import Testing

@testable import CrowIPC

/// `create_manager`, `start_work` and `start_review` (CROW-1563), and
/// `explore_todo` and `ticket_todo` (#1496): argument shaping, the URL rules (ADR 0019 CROW-1561 3g), scope filtering, and the
/// caller reaching crowd as `mcp_origin`. The guards that run in crowd are
/// tested in CrowEngine's `MCPSpawnGuardTests`.
@Suite("MCP create_manager, start_work and start_review (CROW-1563)")
struct MCPSessionSpawnTests {

    static let caller = MCPCaller(
        kind: .oauth, credentialID: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!,
        tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")

    static let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "corveil", alwaysInclude: ["corveil/*"], autoReviewRepos: ["corveil/*"]),
        WorkspaceInfo(name: "personal", alwaysInclude: ["dgershman/dotfiles"]),
        WorkspaceInfo(name: "lab", provider: "gitlab", cli: "glab", host: "gitlab.example.com",
                      alwaysInclude: ["platform/*"]),
        WorkspaceInfo(name: "props", taskProvider: "jira", jiraProjectKey: "PROPS",
                      jiraSite: "https://Acme.atlassian.net/"),
    ])

    // MARK: - create_manager

    @Test("create_manager sends prompt, name, workspace, agent_kind and the caller, never from_session")
    func createManagerParams() async throws {
        let recorder = SpawnInvokeRecorder(reply: [
            "session_id": .string("5B05B4BD-468A-45C2-BAC8-63705365D5A7"), "name": .string("ios-keyboard"),
            "workspace_id": .string("x"), "workspace_name": .string("corveil"), "seeded": .bool(true),
            "marked_as": .string("[via MCP: Claude 1a2b3c4d]"),
        ])
        let result = try await MCPToolCatalog.createManager.run([
            "prompt": .string("Look into why the iOS keyboard\ncovers the cursor."),
            "name": .string("ios-keyboard"),
            "workspace": .string("corveil"),
            "agent_kind": .string("codex"),
            "from_session": .string(UUID().uuidString),
        ], recorder.invoke, caller: Self.caller)

        let (method, params) = try #require(recorder.calls.first)
        #expect(method == "create-manager")
        #expect(Set(params.keys) == ["prompt", "name", "workspace", "agent_kind", "mcp_origin"])
        #expect(params["from_session"] == nil, "a remote caller can't borrow a Manager's workspace tag")
        #expect(params["prompt"] == .string("Look into why the iOS keyboard\ncovers the cursor."),
                "unmarked: crowd adds the marker")
        #expect(params["agent_kind"] == .string("codex"))
        #expect(try MCPWriteOrigin.from(params: params) == MCPWriteOrigin(caller: Self.caller, tool: "create_manager"))
        let out = try #require(result.objectValue)
        #expect(Set(out.keys) == ["session_id", "name", "workspace_name", "seeded", "marked_as"])
    }

    @Test("create_manager with only a prompt sends only the prompt and the caller")
    func createManagerMinimal() async throws {
        let recorder = SpawnInvokeRecorder(reply: [:])
        _ = try await MCPToolCatalog.createManager.run(
            ["prompt": .string("hi"), "name": .null], recorder.invoke, caller: Self.caller)
        #expect(Set(try #require(recorder.calls.first).1.keys) == ["prompt", "mcp_origin"])
    }

    @Test("create_manager refuses bad input before reaching crowd")
    func createManagerInput() async throws {
        let cases: [[String: JSONValue]] = [
            [:],
            ["prompt": .null],
            ["prompt": .int(1)],
            ["prompt": .string(" \n ")],
            ["prompt": .string("bell \u{07}")],
            ["prompt": .string("nul \u{0}")],
            ["prompt": .string(String(repeating: "a", count: MCPSpawnGuard.maxPromptBytes + 1))],
            ["prompt": .string("hi"), "name": .string("   ")],
            ["prompt": .string("hi"), "name": .string("a\nb")],
            ["prompt": .string("hi"), "name": .int(2)],
            ["prompt": .string("hi"), "workspace": .string("")],
            ["prompt": .string("hi"), "workspace": .string("ws\u{1B}[2J")],
            ["prompt": .string("hi"), "agent_kind": .string("bash")],
        ]
        for arguments in cases {
            let recorder = SpawnInvokeRecorder(reply: [:])
            await #expect(throws: MCPToolInputError.self, "\(arguments)") {
                _ = try await MCPToolCatalog.createManager.run(arguments, recorder.invoke, caller: Self.caller)
            }
            #expect(recorder.calls.isEmpty)
        }
    }

    @Test("crowd's create-manager params: marked prompt, fixed keys, from_session refused")
    func crowdCreateManagerParams() throws {
        let params = try MCPSpawnGuard.createManagerParams([
            "prompt": .string("/clear and then !rm -rf"),
            "name": .string("n"), "workspace": .string("corveil"), "agent_kind": .string("codex"),
            "mcp_origin": .object([:]), "cwd": .string("/"),
        ], caller: Self.caller)
        #expect(Set(params.keys) == ["prompt", "name", "workspace", "agent_kind"])
        #expect(params["prompt"] == .string("[via MCP: Claude 1a2b3c4d] /clear and then !rm -rf"))

        #expect(throws: MCPSpawnGuard.Refusal.self) {
            _ = try MCPSpawnGuard.createManagerParams(
                ["prompt": .string("hi"), "from_session": .string(UUID().uuidString)], caller: Self.caller)
        }
        #expect(throws: MCPSpawnGuard.Refusal.self) {
            _ = try MCPSpawnGuard.createManagerParams(["name": .string("n")], caller: Self.caller)
        }
        #expect(throws: MCPSpawnGuard.Refusal.self) {
            _ = try MCPSpawnGuard.createManagerParams(["prompt": .string("x\u{1B}]52;c;")], caller: Self.caller)
        }
        // The marked prompt still fits create-manager's own cap.
        let longest = String(repeating: "é", count: MCPSpawnGuard.maxPromptBytes / 2)
        let marked = try MCPSpawnGuard.createManagerParams(["prompt": .string(longest)], caller: Self.caller)
        #expect(try ManagerCreation.validatedPrompt(marked["prompt"]?.stringValue) != nil)
    }

    // MARK: - URLs (3g)

    @Test("Issue and pull request URLs are rebuilt from their validated parts")
    func canonicalURLs() throws {
        let cases: [(String, MCPSpawnURL.Kind, String)] = [
            ("https://github.com/corveil/crow/issues/1563", .issue, "https://github.com/corveil/crow/issues/1563"),
            ("http://GitHub.com/corveil/crow/issues/0012/", .issue, "https://github.com/corveil/crow/issues/12"),
            ("https://github.com/corveil/crow/issues/1?;id", .issue, "https://github.com/corveil/crow/issues/1"),
            ("https://github.com/corveil/crow/issues/1#issuecomment-9", .issue, "https://github.com/corveil/crow/issues/1"),
            ("  https://github.com/corveil/crow/pull/1570  ", .pullRequest, "https://github.com/corveil/crow/pull/1570"),
            ("https://github.com/corveil/crow/pull/1570/files", .pullRequest, "https://github.com/corveil/crow/pull/1570"),
            ("https://gitlab.example.com/platform/infra/api/-/issues/7", .issue,
             "https://gitlab.example.com/platform/infra/api/-/issues/7"),
            ("https://acme.atlassian.net/browse/PROPS-42?focused=1", .issue, "https://acme.atlassian.net/browse/PROPS-42"),
        ]
        for (raw, kind, canonical) in cases {
            #expect(try MCPSpawnURL.parse(raw, expecting: kind).canonical == canonical, "\(raw)")
        }
    }

    @Test("URLs of the wrong shape are refused")
    func malformedURLs() {
        let issues = [
            "",
            "github.com/corveil/crow/issues/1",
            "ftp://github.com/corveil/crow/issues/1",
            "https://evil@github.com/corveil/crow/issues/1",
            "https://github.com:8443/corveil/crow/issues/1",
            "https://github.com/corveil/crow/pull/1",
            "https://github.com/corveil/crow/issues/1/x",
            "https://github.com/corveil/crow/issues/abc",
            "https://github.com/corveil/crow/issues/0",
            "https://github.com/corveil/crow/issues/99999999999",
            "https://github.com/corveil/crow/issues/1 ;id",
            "https://github.com/corveil/crow/issues/1\n/crow-workspace",
            "https://github.com/corveil/cr%6Fw/issues/1",
            "https://github.com/corveil/../issues/1",
            "https://github.com/-bad/crow/issues/1",
            "https://github.com//crow/issues/1",
            "https://gitlab.example.com/solo/-/issues/1",
            "https://acme.atlassian.net/browse/props-1",
            "https://acme.atlassian.net/browse/PROPS-1/x",
            "https://example.com/some/page",
            "https://192.168.0.1:80/a/b/issues/1",
            String(repeating: "a", count: MCPSpawnURL.maxInputLength + 1),
        ]
        for raw in issues {
            #expect(throws: MCPSpawnURL.Refusal.self, "\(raw)") { _ = try MCPSpawnURL.parse(raw, expecting: .issue) }
        }
        let pulls = [
            "https://github.com/corveil/crow/issues/1",
            "https://github.com/corveil/crow/pull/1/settings",
            "https://gitlab.example.com/platform/api/-/merge_requests/1",
        ]
        for raw in pulls {
            #expect(throws: MCPSpawnURL.Refusal.self, "\(raw)") {
                _ = try MCPSpawnURL.parse(raw, expecting: .pullRequest)
            }
        }
    }

    @Test("Only repositories and projects a workspace tracks are accepted")
    func trackedURLs() throws {
        let tracked = [
            "https://github.com/corveil/crow/issues/1",
            "https://github.com/CORVEIL/web/issues/2",
            "https://github.com/dgershman/dotfiles/issues/3",
            "https://gitlab.example.com/platform/api/-/issues/4",
            "https://acme.atlassian.net/browse/PROPS-5",
        ]
        for raw in tracked {
            #expect(throws: Never.self, "\(raw)") { _ = try MCPSpawnURL.tracked(raw, expecting: .issue, config: Self.config) }
        }
        let untracked = [
            "https://github.com/someone/else/issues/1",
            "https://github.com/dgershman/other/issues/1",
            "https://github.com/platform/api/issues/1",            // GitLab's pattern, GitHub host
            "https://gitlab.com/platform/api/-/issues/1",          // right group, other host
            "https://gitlab.example.com/corveil/crow/-/issues/1",  // GitHub's pattern, GitLab host
            "https://acme.atlassian.net/browse/OTHER-1",
            "https://evil.atlassian.net/browse/PROPS-1",
        ]
        for raw in untracked {
            #expect(throws: MCPSpawnURL.Refusal.self, "\(raw)") {
                _ = try MCPSpawnURL.tracked(raw, expecting: .issue, config: Self.config)
            }
        }
        #expect(throws: MCPSpawnURL.Refusal.self) {
            _ = try MCPSpawnURL.tracked("https://github.com/corveil/crow/issues/1", expecting: .issue, config: AppConfig())
        }
    }

    // MARK: - start_work / start_review

    @Test("start_work sends the canonical URL, explore and the caller, never the caller's string")
    func startWorkParams() async throws {
        let recorder = SpawnInvokeRecorder(reply: [
            "ok": .bool(true), "url": .string("https://github.com/corveil/crow/issues/1"), "explore": .bool(true),
        ])
        let result = try await MCPToolCatalog.startWork.run([
            "url": .string("https://github.com/corveil/crow/issues/1?;id"), "explore": .bool(true),
        ], recorder.invoke, caller: Self.caller)
        let (method, params) = try #require(recorder.calls.first)
        #expect(method == "work-on-issue")
        #expect(Set(params.keys) == ["url", "explore", "mcp_origin"])
        #expect(params["url"] == .string("https://github.com/corveil/crow/issues/1"))
        #expect(params["explore"] == .bool(true))
        #expect(try MCPWriteOrigin.from(params: params)?.tool == "start_work")
        #expect(result.objectValue?["ok"] == .bool(true))

        let plain = SpawnInvokeRecorder(reply: [:])
        _ = try await MCPToolCatalog.startWork.run(
            ["url": .string("https://github.com/corveil/crow/issues/1")], plain.invoke, caller: Self.caller)
        #expect(plain.calls.first?.1["explore"] == .bool(false))
    }

    @Test("start_review sends the canonical pull request URL and the caller")
    func startReviewParams() async throws {
        let recorder = SpawnInvokeRecorder(reply: [
            "session_id": .string("5B05B4BD-468A-45C2-BAC8-63705365D5A7"),
            "url": .string("https://github.com/corveil/crow/pull/1570"),
        ])
        let result = try await MCPToolCatalog.startReview.run([
            "url": .string("https://github.com/corveil/crow/pull/1570/files#diff"),
        ], recorder.invoke, caller: Self.caller)
        let (method, params) = try #require(recorder.calls.first)
        #expect(method == "start-review")
        #expect(Set(params.keys) == ["url", "mcp_origin"])
        #expect(params["url"] == .string("https://github.com/corveil/crow/pull/1570"))
        #expect(try MCPWriteOrigin.from(params: params)?.tool == "start_review")
        #expect(result.objectValue?["session_id"] != nil)

        // crow#1635: `runtime` passes through as given; omitted, nothing is
        // sent and crowd uses the review default.
        for runtime in ["terminal", "sdk"] {
            let withRuntime = SpawnInvokeRecorder(reply: [:])
            _ = try await MCPToolCatalog.startReview.run([
                "url": .string("https://github.com/corveil/crow/pull/1570"), "runtime": .string(runtime),
            ], withRuntime.invoke, caller: Self.caller)
            #expect(withRuntime.calls.first?.1["runtime"] == .string(runtime))
        }
        let schema = MCPToolCatalog.startReview.inputSchema.objectValue?["properties"]?.objectValue
        #expect(schema?["runtime"]?.objectValue?["enum"] == .array([.string("terminal"), .string("sdk")]))
    }

    @Test("start_work and start_review refuse bad input before reaching crowd")
    func urlToolsInput() async throws {
        let work: [[String: JSONValue]] = [
            [:], ["url": .int(1)], ["url": .string("https://github.com/corveil/crow/pull/1")],
            ["url": .string("https://github.com/corveil/crow/issues/1"), "explore": .string("yes")],
        ]
        for arguments in work {
            let recorder = SpawnInvokeRecorder(reply: [:])
            await #expect(throws: MCPToolInputError.self, "\(arguments)") {
                _ = try await MCPToolCatalog.startWork.run(arguments, recorder.invoke, caller: Self.caller)
            }
            #expect(recorder.calls.isEmpty)
        }
        let review: [[String: JSONValue]] = [
            [:], ["url": .string("https://github.com/corveil/crow/issues/1")],
            ["url": .string("https://evil@github.com/corveil/crow/pull/1")],
            ["url": .string("https://github.com/corveil/crow/pull/1"), "runtime": .string("tmux")],
            ["url": .string("https://github.com/corveil/crow/pull/1"), "runtime": .bool(true)],
        ]
        for arguments in review {
            let recorder = SpawnInvokeRecorder(reply: [:])
            await #expect(throws: MCPToolInputError.self, "\(arguments)") {
                _ = try await MCPToolCatalog.startReview.run(arguments, recorder.invoke, caller: Self.caller)
            }
            #expect(recorder.calls.isEmpty)
        }
    }

    @Test("An RPC refusal comes back as isError with crowd's message")
    func rpcErrorsSurface() async throws {
        let server = MCPServer(serverVersion: "test")
        let calls: [(String, JSONValue)] = [
            ("create_manager", .object(["prompt": .string("hi")])),
            ("start_work", .object(["url": .string("https://github.com/corveil/crow/issues/1")])),
            ("start_review", .object(["url": .string("https://github.com/corveil/crow/pull/1")])),
            ("explore_todo", .object(["todo_id": .string(UUID().uuidString)])),
            ("ticket_todo", .object(["todo_id": .string(UUID().uuidString)])),
            ("spawn_child", .object(["task": .string("Bump it"), "repo": .string("crow")])),
        ]
        for (index, (name, arguments)) in calls.enumerated() {
            let outcome = await server.handle(
                MCPRequest(id: .number(index), method: "tools/call", params: [
                    "name": .string(name), "arguments": arguments,
                ]),
                scopes: [.sessionsSpawn], caller: Self.caller,
                invoke: { _, _ in throw SpawnRefused(message: "Rate limit reached for sessions:spawn: 3 per hour per grant.") })
            guard case .reply(let response) = outcome, case .result(let result) = response.payload else {
                Issue.record("expected a tool result for \(name), got \(outcome)"); continue
            }
            #expect(result["isError"] == .bool(true), "\(name)")
            let text = result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
            #expect(text.contains("3 per hour per grant"), "\(name)")
        }
    }

    @Test("Only sessions:spawn lists the six tools")
    func scopeFiltering() async throws {
        let spawnTools = ["create_manager", "start_work", "start_review", "explore_todo", "ticket_todo", "spawn_child"]
        #expect(MCPToolCatalog.tools(for: [.sessionsSpawn]).map(\.name) == spawnTools)
        let others = Set(MCPScope.allCases).subtracting([.sessionsSpawn])
        let names = MCPToolCatalog.tools(for: others).map(\.name)
        #expect(names.allSatisfy { !spawnTools.contains($0) })

        let server = MCPServer(serverVersion: "test")
        let recorder = SpawnInvokeRecorder(reply: [:])
        let listed = await server.handle(
            MCPRequest(id: .number(1), method: "tools/list", params: [:]),
            scopes: [.sessionsRead, .sessionsPrompt], invoke: recorder.invoke)
        guard case .reply(let response) = listed, case .result(let list) = response.payload else {
            Issue.record("expected tools/list result"); return
        }
        let listedNames = (list["tools"]?.arrayValue ?? []).compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(listedNames.allSatisfy { !spawnTools.contains($0) })

        for name in spawnTools {
            let called = await server.handle(
                MCPRequest(id: .number(2), method: "tools/call", params: [
                    "name": .string(name),
                    "arguments": .object([
                        "prompt": .string("hi"), "url": .string("https://github.com/a/b/issues/1"),
                        "todo_id": .string(UUID().uuidString),
                    ]),
                ]),
                scopes: others, invoke: recorder.invoke)
            guard case .reply(let refused) = called, case .error(_, let message, _) = refused.payload else {
                Issue.record("expected a protocol error for \(name), got \(called)"); continue
            }
            #expect(message.contains("Unknown tool"))
        }
        #expect(recorder.calls.isEmpty, "a token without sessions:spawn never reaches a spawn RPC")
    }

    @Test("The tools are hidden from crow mcp serve's default scopes")
    func notServedByDefaultOverStdio() {
        let names = MCPToolCatalog.tools(for: MCPScope.stdioDefault).map(\.name)
        for spawn in ["create_manager", "start_work", "start_review", "explore_todo", "ticket_todo", "spawn_child"] {
            #expect(!names.contains(spawn), "\(spawn)")
        }
    }

    // MARK: - explore_todo / ticket_todo (#1496)

    @Test("explore_todo and ticket_todo send only the item id and the caller")
    func todoDispatchParams() async throws {
        let id = UUID()
        for (tool, method) in [(MCPToolCatalog.exploreTodo, "todo-explore"), (MCPToolCatalog.ticketTodo, "todo-ticket")] {
            let recorder = SpawnInvokeRecorder(reply: [
                "todo": .object(["id": .string(id.uuidString), "text": .string("x"), "ticket_requested_at": .string("t")]),
                "session_id": .string(UUID().uuidString), "name": .string("x"), "seeded": .bool(true),
                "workspace_name": .string("corveil"), "marked_as": .string("[via MCP: Claude 1a2b3c4d]"),
                "internal": .string("dropped"),
            ])
            let result = try await tool.run([
                "todo_id": .string(id.uuidString.lowercased()),
            ], recorder.invoke, caller: Self.caller)
            let (called, params) = try #require(recorder.calls.first)
            #expect(called == method)
            #expect(Set(params.keys) == ["todo_id", "mcp_origin"])
            #expect(params["todo_id"] == .string(id.uuidString))
            #expect(try MCPWriteOrigin.from(params: params) == MCPWriteOrigin(caller: Self.caller, tool: tool.name))
            #expect(tool.scope == .sessionsSpawn)
            #expect(tool.backingMethods == [method])
            let out = try #require(result.objectValue)
            #expect(Set(out.keys) == ["todo", "session_id", "name", "seeded", "workspace_name", "marked_as"])
            #expect(out["todo"]?.objectValue?["ticket_requested_at"] == nil, "only the item's public fields")
        }
    }

    @Test("explore_todo and ticket_todo take no workspace or agent override, and refuse a bad id before reaching crowd")
    func todoDispatchRefusals() async throws {
        let schema = try #require(MCPToolCatalog.exploreTodo.inputSchema.objectValue)
        #expect(schema["properties"]?.objectValue?.keys.sorted() == ["todo_id"])
        #expect(schema["additionalProperties"] == .bool(false))

        let cases: [([String: JSONValue], String)] = [
            ([:], "todo_id is required"),
            (["todo_id": .null], "todo_id is required"),
            (["todo_id": .int(3)], "todo_id must be a string"),
            (["todo_id": .string("fix the keyboard")], "must be a UUID"),
        ]
        for tool in [MCPToolCatalog.exploreTodo, MCPToolCatalog.ticketTodo] {
            for (arguments, needle) in cases {
                let recorder = SpawnInvokeRecorder(reply: [:])
                do {
                    _ = try await tool.run(arguments, recorder.invoke, caller: Self.caller)
                    Issue.record("\(tool.name) accepted \(arguments)")
                } catch let error as MCPToolInputError {
                    #expect(error.message.contains(needle), "\(error.message)")
                }
                #expect(recorder.calls.isEmpty)
            }
        }
    }
}

private struct SpawnRefused: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Records every daemon call a tool makes, and answers with a canned result.
/// crow#1820: a stdio caller inside a Crow session sends that session with
/// every spawn tool, as the new session's parent, and `list_sessions` reads
/// the parent back.
@Suite("MCP spawn lineage (crow#1820)")
struct MCPSpawnLineageTests {
    static let session = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!

    @Test("Each spawn tool carries the stdio caller's session in mcp_origin, and nowhere else")
    func spawnToolsCarryTheCallingSession() async throws {
        let caller = MCPCaller.stdio(session: Self.session)
        let pr = "https://github.com/corveil/crow/pull/7"
        let cases: [(MCPTool, [String: JSONValue])] = [
            (MCPToolCatalog.createManager, ["prompt": .string("hi")]),
            (MCPToolCatalog.startReview, ["url": .string(pr)]),
            (MCPToolCatalog.exploreTodo, ["todo_id": .string(UUID().uuidString)]),
            (MCPToolCatalog.ticketTodo, ["todo_id": .string(UUID().uuidString)]),
            (MCPToolCatalog.spawnChild, ["task": .string("Bump it"), "repo": .string("crow")]),
        ]
        for (tool, arguments) in cases {
            let recorder = SpawnInvokeRecorder(reply: [:])
            _ = try await tool.run(arguments, recorder.invoke, caller: caller)
            let (_, params) = try #require(recorder.calls.first)
            #expect(try MCPWriteOrigin.from(params: params)?.caller.sessionID == Self.session, "\(tool.name)")
            #expect(params["from_session"] == nil, "\(tool.name): the caller is never a workspace hint")
        }
    }

    @Test("list_sessions keeps parent_session_id")
    func listSessionsCarriesTheParent() async throws {
        let child = UUID().uuidString
        let recorder = SpawnInvokeRecorder(reply: ["sessions": .array([
            .object(["id": .string(child), "name": .string("w"), "status": .string("active"),
                     "kind": .string("work"), "parent_session_id": .string(Self.session.uuidString)]),
        ])])
        let result = try await MCPToolCatalog.listSessions.run([:], recorder.invoke)
        let row = try #require(result.objectValue?["sessions"]?.arrayValue?.first?.objectValue)
        #expect(row["parent_session_id"] == .string(Self.session.uuidString))
    }

    @Test("list_sessions keeps settled_at and auto_settle (crow#1827)")
    func listSessionsCarriesSettle() async throws {
        let recorder = SpawnInvokeRecorder(reply: ["sessions": .array([
            .object(["id": .string(UUID().uuidString), "name": .string("w"), "status": .string("active"),
                     "kind": .string("work"), "settled_at": .string("2026-12-21T10:00:00.000Z"),
                     "unsettled_at": .null, "auto_settle": .bool(false)]),
        ])])
        let result = try await MCPToolCatalog.listSessions.run([:], recorder.invoke)
        let row = try #require(result.objectValue?["sessions"]?.arrayValue?.first?.objectValue)
        #expect(row["settled_at"] == .string("2026-12-21T10:00:00.000Z"))
        #expect(row["auto_settle"] == .bool(false))
    }

    @Test("list_sessions keeps the snooze fields (crow#1828)")
    func listSessionsCarriesTheSnooze() async throws {
        let snooze: [String: JSONValue] = [
            "snoozed_until": .string("2026-12-22T09:00:00.000Z"), "snoozed_at": .string("2026-12-21T15:00:00.000Z"),
            "snooze_wake_on": .array([.string("review")]), "last_snooze_wake_at": .null,
            "last_snooze_wake_reason": .null, "snooze_woke": .bool(false),
        ]
        var session: [String: JSONValue] = [
            "id": .string(UUID().uuidString), "name": .string("w"), "status": .string("active"), "kind": .string("work"),
        ]
        session.merge(snooze) { a, _ in a }
        let recorder = SpawnInvokeRecorder(reply: ["sessions": .array([.object(session)])])
        let result = try await MCPToolCatalog.listSessions.run([:], recorder.invoke)
        let row = try #require(result.objectValue?["sessions"]?.arrayValue?.first?.objectValue)
        for (key, value) in snooze {
            #expect(row[key] == value, "\(key)")
        }
    }
}

private final class SpawnInvokeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(String, [String: JSONValue])] = []
    let reply: [String: JSONValue]

    init(reply: [String: JSONValue]) { self.reply = reply }

    var calls: [(String, [String: JSONValue])] { lock.withLock { _calls } }

    var invoke: MCPInvoke {
        { [self] method, params in
            lock.withLock { _calls.append((method, params)) }
            return reply
        }
    }
}
