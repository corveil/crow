import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowIPC
@testable import CrowEngine

/// Proves the engine's RPC router can be constructed and driven headlessly with
/// a `NoopHostBridge` — no AppKit, no desktop app. This is the invariant that
/// lets the `crowd` daemon host `makeEngineRouter` as its fallback
/// (CROW-581 headless-engine migration, A7; CROW-1174 split).
@Suite("makeEngineRouter smoke")
@MainActor
struct EngineRouterSmokeTests {
    /// `list-sessions` is daemon-owned (shadowed, deleted from the engine in
    /// CROW-1174). Dispatch a live fallback method so a split that drops the
    /// engine map cannot stay green on a method the daemon already answers.
    @Test("router builds with NoopHostBridge and dispatches list-worktrees")
    func listWorktreesDispatch() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-engine-smoke-\(UUID().uuidString)")
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())

        let session = Session(name: "wt-smoke")
        appState.sessions.append(session)

        let ctx = EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { nil },
            applyConfig: { _ in nil }
        )
        let router = makeEngineRouter(ctx)

        let response = await router.handle(request: JSONRPCRequest(
            id: 1, method: "list-worktrees",
            params: ["session_id": .string(session.id.uuidString)]))
        #expect(response.error == nil)
        #expect(response.result?["worktrees"] != nil)
    }

    /// #639: the web UI's "+" add-terminal button sends only `session_id` (it
    /// can't know the worktree path). `new-terminal` must no longer reject that
    /// with `invalidParams("session_id and cwd required")` — it derives `cwd`
    /// from the session's primary worktree instead.
    ///
    /// We deliberately point the primary worktree *outside* devRoot so the
    /// derived cwd trips the path-traversal guard, which fires *before* the
    /// handler touches `TmuxBackend` (a real-tmux dependency the smoke suite
    /// avoids). Reaching that downstream guard at all proves the missing-cwd
    /// guard passed and the worktree path was derived — the #639 fix — without
    /// needing a live tmux server.
    @Test("new-terminal without cwd derives it from the primary worktree, not rejecting the request")
    func newTerminalDerivesCwdFromPrimaryWorktree() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-engine-smoke-\(UUID().uuidString)")
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())

        // Primary worktree lives OUTSIDE devRoot (home ≠ the temp devRoot), so
        // the derived cwd fails the traversal guard rather than reaching tmux.
        let sessionID = UUID()
        let outsidePath = FileManager.default.homeDirectoryForCurrentUser.path
        appState.worktrees[sessionID] = [
            SessionWorktree(sessionID: sessionID, repoName: "repo", repoPath: outsidePath,
                            worktreePath: outsidePath, branch: "feature/x", isPrimary: true),
        ]

        let ctx = EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { nil },
            applyConfig: { _ in nil }
        )
        let router = makeEngineRouter(ctx)

        // Only session_id — no cwd, exactly like the web UI's addTerminal().
        let response = await router.handle(request: JSONRPCRequest(
            id: 2, method: "new-terminal", params: ["session_id": .string(sessionID.uuidString)]))

        // The request is no longer rejected for a missing cwd (the #639 bug)...
        #expect(response.error?.message != "session_id and cwd required")
        // ...instead the derived worktree cwd (outside devRoot here) trips the
        // traversal guard — proving cwd was derived from the primary worktree.
        #expect(response.error?.message == "Terminal cwd must be within the configured devRoot")
    }

    /// crow#1624: a managed terminal is where the terminal runtime runs the
    /// agent. A session on the SDK runtime runs it in its runner, so
    /// `new-terminal --managed` (a second `claude` on the same conversation)
    /// is refused before any window, readiness or pending launch is created.
    /// The cwd is outside devRoot on purpose: without the refusal the
    /// traversal guard answers instead, so a regression fails here rather
    /// than reaching tmux.
    @Test("new-terminal --managed is refused for a session on the SDK runtime")
    func managedTerminalRefusedOnSDKSession() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-engine-smoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let appState = AppState()
        let store = JSONStore(directory: tmp.appendingPathComponent("store"))
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let session = Session(name: "on-sdk", kind: .work, agentKind: .claudeCode, agentRuntime: .sdk)
        appState.sessions.append(session)

        let router = makeEngineRouter(EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { nil },
            applyConfig: { _ in nil }
        ))
        let response = await router.handle(request: JSONRPCRequest(
            id: 3, method: "new-terminal",
            params: [
                "session_id": .string(session.id.uuidString),
                "cwd": .string(FileManager.default.homeDirectoryForCurrentUser.path),
                "managed": .bool(true), "command": .string("claude"),
            ]))

        #expect(response.error?.message.contains("runs on the SDK runtime") == true)
        #expect(appState.terminals[session.id] == nil)
        #expect(appState.terminalReadiness.isEmpty)
        #expect(appState.pendingLaunchCommands.isEmpty)
        #expect(appState.autoLaunchTerminals.isEmpty)
    }

    /// #723 (ADR 0008 follow-up 8): the `set-goal` data model, `SessionService`
    /// mutator, and `crow set-goal` CLI all shipped with #696, but no RPC ever
    /// routed the method — so the whole path silently no-op'd with nothing to
    /// catch it. This locks in the newly-wired route (`EngineSessionRPCHandlers.swift`) and
    /// its contract, which mirrors the CLI's `validateSetGoal`: reject both /
    /// neither / a blank goal (so a missing or typo'd param can't silently wipe
    /// an existing tag), and exclude the manager session.
    @Test("set-goal routes to the mutator and enforces the CLI's validation contract")
    func setGoalRoutesToMutator() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-engine-smoke-\(UUID().uuidString)")
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())

        let session = Session(name: "goal-test")   // default kind .work; orgGoal nil
        appState.sessions.append(session)
        let id = session.id
        // A manager session — org goals don't apply to orchestration sessions.
        let manager = Session(name: "manager", kind: .manager)
        appState.sessions.append(manager)

        let ctx = EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { nil },
            applyConfig: { _ in nil }
        )
        let router = makeEngineRouter(ctx)

        func handle(_ params: [String: JSONValue]) async -> JSONRPCResponse {
            await router.handle(request: JSONRPCRequest(id: 1, method: "set-goal", params: params))
        }
        func currentGoal() -> String? {
            appState.sessions.first(where: { $0.id == id })?.orgGoal
        }

        // Route reaches the mutator: a goal is set on the session.
        let set = await handle(["session_id": .string(id.uuidString), "goal": .string("Q3 revenue")])
        #expect(set.error == nil)
        #expect(currentGoal() == "Q3 revenue")

        // `clear: true` clears the tag.
        let cleared = await handle(["session_id": .string(id.uuidString), "clear": .bool(true)])
        #expect(cleared.error == nil)
        #expect(currentGoal() == nil)

        // Contract (mirrors CLI `validateSetGoal`) — each malformed shape is
        // rejected *without* mutating. Re-set a goal so we can prove the
        // rejected calls leave it untouched rather than clearing it.
        _ = await handle(["session_id": .string(id.uuidString), "goal": .string("keep me")])
        #expect(currentGoal() == "keep me")

        // both goal + clear → mutually exclusive.
        let both = await handle([
            "session_id": .string(id.uuidString), "clear": .bool(true), "goal": .string("x"),
        ])
        #expect(both.error != nil)
        #expect(currentGoal() == "keep me")

        // neither goal nor clear → exactly-one-required (the silent-wipe bug).
        let neither = await handle(["session_id": .string(id.uuidString)])
        #expect(neither.error != nil)
        #expect(currentGoal() == "keep me")

        // blank/whitespace goal → rejected (an empty tag can't buy the on-goal
        // alignment multiplier).
        let blank = await handle(["session_id": .string(id.uuidString), "goal": .string("   ")])
        #expect(blank.error != nil)
        #expect(currentGoal() == "keep me")

        // Over-length goal → rejected by the same `isValidSessionName` bound the
        // sibling handlers keep (a remote web client can't persist a
        // multi-megabyte tag that rides every list-sessions payload).
        let tooLong = await handle([
            "session_id": .string(id.uuidString), "goal": .string(String(repeating: "a", count: 257)),
        ])
        #expect(tooLong.error != nil)
        #expect(currentGoal() == "keep me")

        // Control characters in the goal → rejected (no escape sequences).
        let control = await handle([
            "session_id": .string(id.uuidString), "goal": .string("bad\u{07}goal"),
        ])
        #expect(control.error != nil)
        #expect(currentGoal() == "keep me")

        // Unknown session → applicationError, not a silent no-op.
        let missing = await handle(["session_id": .string(UUID().uuidString), "goal": .string("x")])
        #expect(missing.error?.message == "Session not found")

        // Manager session → rejected; org goals don't apply to orchestration.
        let mgr = await handle(["session_id": .string(manager.id.uuidString), "goal": .string("x")])
        #expect(mgr.error != nil)
        #expect(appState.sessions.first(where: { $0.id == manager.id })?.orgGoal == nil)
    }

    /// CROW-969: `get-session` reports which workspace a session's gateway
    /// resolves to, so a rejected credential can be traced without launching.
    ///
    /// `get-session` is NOT in `RPCWebSocketHandler.localOnlyDenial`, so a remote
    /// `/rpc` peer reads this payload — the load-bearing assertion here is the
    /// *negative* one: no header names, no header values, no `headers` key. Those
    /// stay with `crow gateway get`, which is local-gated.
    ///
    /// The match itself resolves to nil in this environment: `workspaceGatewayMatch`
    /// reads the live devroot pointer via `ConfigStore`, which ADR 0012 forbids a
    /// test from touching. Positive resolution is covered by the pure
    /// `gatewayMatch` suite in `SessionServiceGatewayResolutionTests`.
    @Test("get-session reports gateway fields and never leaks header names")
    func getSessionReportsGatewayFieldsAndNeverHeaderNames() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-engine-smoke-\(UUID().uuidString)")
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())

        let session = Session(name: "gateway-fields")
        appState.sessions.append(session)

        let ctx = EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { nil },
            applyConfig: { _ in nil }
        )
        let router = makeEngineRouter(ctx)

        let response = await router.handle(request: JSONRPCRequest(
            id: 1, method: "get-session",
            params: ["session_id": .string(session.id.uuidString)]))
        let result = try #require(response.result)

        // All five keys are present regardless of whether anything matched, so
        // scripts see a stable shape.
        for key in ["workspace_id", "workspace_name", "workspace_match",
                    "gateway_set", "gateway_base_url"] {
            #expect(result[key] != nil, "expected '\(key)' in the get-session payload")
        }
        #expect(result["workspace_name"] == .null)
        #expect(result["workspace_match"] == .null)
        #expect(result["gateway_base_url"] == .null)
        #expect(result["gateway_set"] == .bool(false))

        // Redaction: nothing in the payload may carry header material.
        #expect(result["headers"] == nil)
        #expect(result["customHeaders"] == nil)
    }

    /// CROW-1526: the OpenCode V2 plugin asks `get-session` for the session
    /// kind at setup and keeps automations only for `work`/`manager`.
    @Test("get-session reports the session kind")
    func getSessionReportsKind() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-engine-smoke-\(UUID().uuidString)")
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let sessions = SessionKind.allCases.map { Session(name: "kind-\($0.rawValue)", kind: $0) }
        appState.sessions.append(contentsOf: sessions)

        let router = makeEngineRouter(EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { nil },
            applyConfig: { _ in nil }
        ))

        for session in sessions {
            let response = await router.handle(request: JSONRPCRequest(
                id: 1, method: "get-session",
                params: ["session_id": .string(session.id.uuidString)]))
            #expect(response.result?["kind"] == .string(session.kind.rawValue))
        }
    }

    /// #1614: `get-session` reports how the session's agent runs, `terminal`
    /// unless the session was created on the SDK.
    @Test("get-session reports the agent runtime")
    func getSessionReportsAgentRuntime() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-engine-smoke-\(UUID().uuidString)")
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let sessions = AgentRuntime.allCases.map { Session(name: "runtime-\($0.rawValue)", agentRuntime: $0) }
        appState.sessions.append(contentsOf: sessions)

        let router = makeEngineRouter(EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { nil },
            applyConfig: { _ in nil }
        ))

        for session in sessions {
            let response = await router.handle(request: JSONRPCRequest(
                id: 1, method: "get-session",
                params: ["session_id": .string(session.id.uuidString)]))
            #expect(response.result?["agent_runtime"] == .string(session.agentRuntime.rawValue))
        }
    }

    /// CROW-1476: `get-session` lists the agent conversations a session ran,
    /// and `find-session` maps one of them back to the session.
    @Test("get-session lists agent conversations and find-session maps them back")
    func agentConversationsRoundTripThroughTheRouter() async throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-engine-smoke-\(UUID().uuidString)")
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())

        var session = Session(name: "conversations")
        session.recordHarnessConversationID("5e1f0c2a-0000-4000-8000-00000000abcd")
        appState.sessions.append(session)

        let ctx = EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { nil },
            applyConfig: { _ in nil }
        )
        let router = makeEngineRouter(ctx)

        let got = await router.handle(request: JSONRPCRequest(
            id: 1, method: "get-session",
            params: ["session_id": .string(session.id.uuidString)]))
        let conversations = try #require(got.result?["agent_conversations"])
        guard case .array(let rows) = conversations, case .object(let row) = rows.first else {
            Issue.record("agent_conversations is not a one-row array: \(conversations)"); return
        }
        #expect(rows.count == 1)
        #expect(row["id"] == .string("5e1f0c2a-0000-4000-8000-00000000abcd"))
        for key in ["agent_kind", "started_at", "last_active_at"] {
            #expect(row[key] != nil, "expected '\(key)' on the conversation row")
        }

        let found = await router.handle(request: JSONRPCRequest(
            id: 2, method: "find-session", params: ["agent_session": .string("5E1F0C2A")]))
        #expect(found.result?["session_id"] == .string(session.id.uuidString))
        #expect(found.result?["name"] == .string("conversations"))

        let missing = await router.handle(request: JSONRPCRequest(
            id: 3, method: "find-session", params: ["agent_session": .string("ffffffff")]))
        #expect(missing.result == nil)
        #expect(missing.error != nil)

        // crow#1935: by new-session's request key. No match is an answer.
        let key = UUID()
        let unknown = await router.handle(request: JSONRPCRequest(
            id: 4, method: "find-session", params: ["request_key": .string(key.uuidString)]))
        #expect(unknown.result?["session_id"] == .null)
        await MainActor.run { appState.sessions.append(Session(name: "keyed", creationKey: key)) }
        let keyed = await router.handle(request: JSONRPCRequest(
            id: 5, method: "find-session", params: ["request_key": .string(key.uuidString)]))
        #expect(keyed.result?["name"] == .string("keyed"))
        let malformed = await router.handle(request: JSONRPCRequest(
            id: 6, method: "find-session", params: ["request_key": .string("again")]))
        #expect(malformed.error != nil)
    }
}
