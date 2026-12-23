import Foundation
import Testing
import CrowClaude
import CrowCore
import CrowPersistence
import CrowIPC
@testable import CrowEngine

/// `agent_state` / `last_prompt_at` / `agent_terminal_id` on `get-session`,
/// driven through the real router and `hook-event` handler (CROW-1475).
@Suite("get-session agent readiness")
@MainActor
struct AgentStateReportTests {

    private func makeRouter(_ appState: AppState, store given: JSONStore? = nil) -> CommandRouter {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-agent-state-\(UUID().uuidString)")
        let store = given ?? JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        return makeEngineRouter(EngineContext(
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
    }

    private func getSession(_ router: CommandRouter, _ id: UUID) async throws -> [String: JSONValue] {
        let response = await router.handle(request: JSONRPCRequest(
            id: 1, method: "get-session", params: ["session_id": .string(id.uuidString)]))
        return try #require(response.result)
    }

    private func hook(_ router: CommandRouter, _ id: UUID, _ event: String) async {
        _ = await router.handle(request: JSONRPCRequest(
            id: 2, method: "hook-event", params: [
                "session_id": .string(id.uuidString),
                "event_name": .string(event),
                "payload": .object([:]),
            ]))
    }

    @Test("a session with no agent terminal reports null fields")
    func noAgentTerminal() async throws {
        let appState = AppState()
        let session = Session(name: "bare")
        appState.sessions.append(session)
        // A Shell tab is not an agent terminal.
        appState.terminals[session.id] = [SessionTerminal(sessionID: session.id, cwd: "/tmp")]

        let result = try await getSession(makeRouter(appState), session.id)
        #expect(result["agent_state"] == .null)
        #expect(result["agent_terminal_id"] == .null)
        #expect(result["last_prompt_at"] == .null)
    }

    @Test("a launch reads starting until the first hook, and a prompt stamps last_prompt_at")
    func launchThenHooks() async throws {
        let appState = AppState()
        let session = Session(name: "work")
        appState.sessions.append(session)
        let terminal = SessionTerminal(sessionID: session.id, name: "Claude Code", cwd: "/tmp", isManaged: true)
        appState.terminals[session.id] = [terminal]
        appState.terminalReadiness[terminal.id] = .agentLaunched
        appState.noteAgentLaunch(sessionID: session.id)
        let router = makeRouter(appState)

        var result = try await getSession(router, session.id)
        #expect(result["agent_state"] == .string("starting"))
        #expect(result["agent_terminal_id"] == .string(terminal.id.uuidString))

        await hook(router, session.id, "UserPromptSubmit")
        let state = appState.hookState(for: session.id)
        #expect(!state.agentLaunchPending)
        // Independent of which signal source is registered in this process.
        state.activityState = .working

        result = try await getSession(router, session.id)
        #expect(result["agent_state"] == .string("working"))
        let stamp = try #require(result["last_prompt_at"]?.stringValue)
        // Milliseconds, so `--wait-ack` sees two prompts in one second differ.
        #expect(stamp.contains("."))
    }

    // MARK: - SDK-runtime sessions (#1621)

    private static func tempStore() -> JSONStore {
        JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-agent-state-sdk-\(UUID().uuidString)"))
    }

    private func publisher(
        _ appState: AppState, _ store: JSONStore, runner: RuntimeRunnerPhase = .live
    ) -> RuntimeSessionStatusPublisher {
        RuntimeSessionStatusPublisher(
            appState: appState, store: store, runnerPhase: { _ in runner },
            broadcast: CoalescedBroadcast(send: {}), wake: { _, _ in })
    }

    private func publish(
        _ publisher: RuntimeSessionStatusPublisher, _ session: UUID,
        _ bodies: [AgentRuntimeEventBody], into state: inout AgentProjectionState
    ) {
        AgentProjection.apply(
            bodies.map { AgentRuntimeEvent(sessionID: session, at: "2026-12-08T20:00:00.000Z", body: $0) },
            to: &state)
        publisher.hold(session, status: state.status, highWater: state.highWater,
                       pendingRequests: state.pendingRequests)
        publisher.refresh(sessionID: session)
    }

    @Test("an SDK session with no agent terminal reports its runtime's agent_state")
    func sdkSessionReportsTheRuntime() async throws {
        let appState = AppState()
        let session = Session(name: "sdk", agentRuntime: .sdk)
        appState.sessions.append(session)
        // Even a managed terminal isn't its agent: that runs in the runner.
        let terminal = SessionTerminal(sessionID: session.id, name: "Claude Code", cwd: "/tmp", isManaged: true)
        appState.terminals[session.id] = [terminal]
        appState.terminalReadiness[terminal.id] = .agentLaunched
        let store = Self.tempStore()
        let router = makeRouter(appState, store: store)

        // Nothing published yet (crowd restarting, its runners reattaching):
        // not known, so not ready for input, and never `exited`.
        var result = try await getSession(router, session.id)
        #expect(result["agent_state"] == .string("starting"))
        // Once crowd publishes, a session with nothing published has had no
        // runner and no events (created, never started): no runner.
        appState.runtimeStatusPublishing = true
        result = try await getSession(router, session.id)
        #expect(result["agent_state"] == .string("exited"))
        appState.runtimeStatusPublishing = false
        #expect(result["agent_terminal_id"] == .null)
        for key in AgentStateReport.runtimeFieldNames {
            #expect(result[key] != nil, "\(key)")
        }

        let publisher = publisher(appState, store)
        var state = AgentProjectionState(sessionID: session.id)
        publish(publisher, session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .itemUpserted(AgentRuntimeItem(
                itemID: "item:bash", turnID: "turn:1", kind: .toolCall, status: .running,
                toolName: "Bash", toolKind: .command, input: .object(["command": .string("make test")]))),
        ], into: &state)
        result = try await getSession(router, session.id)
        #expect(result["agent_state"] == .string("working"))
        #expect(result["agent_terminal_id"] == .null)
        #expect(result["doing_now"] == .string("Running make"))
        #expect(result["working_since"] == .string("2026-12-08T20:00:00.000Z"))
        #expect(result["running_subagents"] == .int(0))
        #expect(result["pending_request"] == .null)
        #expect(result["last_error_class"] == .null)
        #expect(result["unseen_completion"] == .bool(false))

        publish(publisher, session.id, [.requestOpened(AgentRuntimeRequest(
            requestID: "req:1", itemID: "item:bash", turnID: "turn:1", kind: .command, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: "2026-12-08T20:00:02.000Z",
            toolName: "Bash"))], into: &state)
        result = try await getSession(router, session.id)
        #expect(result["agent_state"] == .string("waiting_permission"))
        #expect(result["pending_request"] == .object([
            "id": .string("req:1"), "kind": .string("command"), "tool_name": .string("Bash"),
            "since": .string("2026-12-08T20:00:02.000Z"), "response_capability": .string("live"),
        ]))
        #expect(result["doing_now"] == .string("Waiting for approval: Bash"))
    }

    @Test("an MCP server's form lists its fields, defaults, required fields and message in pending_request, so the CLI can answer it (crow#1873 review)")
    func pendingFormListsItsQuestions() {
        let form = AgentRuntimeRequest(
            requestID: "req:form", turnID: "turn:1", kind: .mcpElicitation, status: .pending,
            responseCapability: .live(supportsFeedback: false), createdAt: "2026-12-22T18:00:00.000Z",
            toolName: "mcp__linear", reason: "Pick a team.",
            offeredDecisions: [.accept, .decline, .cancel],
            questions: [AgentRuntimeQuestion(
                id: "team", question: "Which team?", multiSelect: false,
                options: [AgentRuntimeQuestionOption(label: "Platform"), AgentRuntimeQuestionOption(label: "Web")],
                defaultAnswer: ["Web"], required: true),
                AgentRuntimeQuestion(id: "note", question: "note", multiSelect: false, options: [])])
        let json = AgentStateReport.pendingRequestJSON(form)
        #expect(json == .object([
            "id": .string("req:form"), "kind": .string("mcp_elicitation"), "tool_name": .string("mcp__linear"),
            "since": .string("2026-12-22T18:00:00.000Z"), "response_capability": .string("live"),
            "item_id": .null,
            "reason": .string("Pick a team."),
            "questions": .array([.object([
                "id": .string("team"), "header": .null, "question": .string("Which team?"), "multi_select": .bool(false),
                "options": .array([
                    .object(["label": .string("Platform"), "description": .null]),
                    .object(["label": .string("Web"), "description": .null]),
                ]),
                "default": .array([.string("Web")]), "required": .bool(true),
            ]), .object([
                "id": .string("note"), "header": .null, "question": .string("note"), "multi_select": .bool(false),
                "options": .array([]), "default": .null, "required": .bool(false),
            ])]),
        ]))
        // An MCP tool's approval has no fields: nothing to list.
        var approval = form
        approval.questions = nil
        #expect(AgentStateReport.pendingRequestJSON(approval).objectValue?["questions"] == nil)
        // A question's questions stay for the callers that ask for them.
        var question = form
        question.kind = .userInput
        #expect(AgentStateReport.pendingRequestJSON(question).objectValue?["questions"] == nil)
        #expect(AgentStateReport.pendingRequestJSON(question, questions: true).objectValue?["questions"] != nil)
    }

    @Test("background work its turn left running keeps an SDK session working, and get-session lists it (crow#1696)")
    func sdkBackgroundTasks() async throws {
        let appState = AppState()
        var session = Session(name: "sdk", agentRuntime: .sdk)
        session.lastVisitedAt = RuntimeSessionStatus.parseTimestamp("2026-12-08T19:00:00.000Z")
        appState.sessions.append(session)
        let store = Self.tempStore()
        let router = makeRouter(appState, store: store)
        let publisher = publisher(appState, store)
        var state = AgentProjectionState(sessionID: session.id)
        func task(_ id: String, _ kind: AgentTaskKind, _ status: AgentTaskStatus, _ description: String) -> AgentRuntimeEventBody {
            .taskUpdated(AgentRuntimeTask(
                taskID: id, kind: kind, status: status, description: description, startedAt: "2026-12-08T20:00:01.000Z",
                isBackgrounded: true))
        }
        // `sleep 120` in the background, and the turn ended.
        publish(publisher, session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            task("b1", .shell, .running, "sleep"),
            .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:1", status: .completed, usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1),
                durationMs: 5)),
        ], into: &state)
        var result = try await getSession(router, session.id)
        // Working, but at its prompt: `crow send --wait-ready` and `crow wait
        // --until idle` don't wait for a command that may never end.
        #expect(result["agent_state"] == .string("idle"))
        #expect(result["doing_now"] == .string("1 background command: sleep"))
        #expect(result["background_tasks"] == .array([.object([
            "task_id": .string("b1"), "kind": .string("shell"), "description": .string("sleep"),
            "started_at": .string("2026-12-08T20:00:01.000Z"), "parent_task_id": .null,
        ])]))
        #expect(result["unseen_completion"] == .bool(false))
        #expect(result["working_since"] == .string("2026-12-08T20:00:00.000Z"))
        #expect(appState.existingHookState(for: session.id)?.activityState == .working)
        let transcript = AgentStateReport.transcriptRuntimeFields(for: session, appState: appState)
        #expect(transcript["background_tasks"] == result["background_tasks"])

        // It ends: the session reads as the turn's end did (once the hold before leaving working passes).
        publish(publisher, session.id, [task("b1", .shell, .completed, "sleep")], into: &state)
        #expect(state.status.backgroundTasks.isEmpty)
        let derived = RuntimeSessionStatus.derive(
            .init(runner: .live, status: state.status, pendingRequests: []), now: Date())
        #expect(derived.activity == .done)
        #expect(derived.unseenCompletion(since: session.lastVisitedAt!))
        result = try await getSession(router, session.id)
        #expect(result["background_tasks"] == .array([]))
    }

    @Test("a runtime usage limit sets usage_limit from the runtime, and a new run clears it")
    func sdkUsageLimit() async throws {
        let appState = AppState()
        let session = Session(name: "sdk", agentRuntime: .sdk)
        appState.sessions.append(session)
        let store = Self.tempStore()
        let router = makeRouter(appState, store: store)
        let publisher = publisher(appState, store)
        var state = AgentProjectionState(sessionID: session.id)
        let reset = "2999-01-01T00:00:00.000Z"
        publish(publisher, session.id, [
            .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running)),
            .turnCompleted(AgentRuntimeTurnCompleted(
                turnID: "turn:1", status: .failed,
                failure: AgentRuntimeFailure(failureClass: .usageLimit, message: "limit reached", resetAt: reset),
                usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 5)),
        ], into: &state)

        var result = try await getSession(router, session.id)
        #expect(result["agent_state"] == .string("usage_limited"))
        #expect(result["last_error_class"] == .string("usage_limit"))
        let limit = try #require(result["usage_limit"]?.objectValue)
        #expect(limit["source"] == .string("runtime"))
        #expect(limit["message"] == .string("limit reached"))
        let resets = try #require(limit["resets_at"]?.stringValue)
        #expect(resets.hasPrefix("2999-01-01T00:00:00"))

        publish(publisher, session.id, [.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:2", status: .running))],
                into: &state)
        result = try await getSession(router, session.id)
        #expect(result["usage_limit"] == .null)
        #expect(result["agent_state"] == .string("working"))
    }

    @Test("a terminal session's fields are exactly what they were")
    func terminalSessionFieldsUnchanged() {
        let appState = AppState()
        let session = Session(name: "terminal")
        appState.sessions.append(session)
        let terminal = SessionTerminal(sessionID: session.id, name: "Claude Code", cwd: "/tmp", isManaged: true)
        appState.terminals[session.id] = [terminal]
        appState.terminalReadiness[terminal.id] = .agentLaunched
        appState.hookState(for: session.id).activityState = .working
        let fields = AgentStateReport.fields(for: session, appState: appState, paneCommands: [:])
        #expect(Set(fields.keys) == ["agent_state", "last_prompt_at", "agent_terminal_id", "usage_limit"])
        #expect(fields["agent_state"] == .string("working"))
        #expect(fields["agent_terminal_id"] == .string(terminal.id.uuidString))
        #expect(AgentStateReport.transcriptRuntimeFields(for: session, appState: appState).isEmpty)
    }

    @Test("a Stop hook doesn't end an SDK session's run; it still records the hook")
    func stopHookLeavesTheRuntimeInCharge() async throws {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let appState = AppState()
        let sdk = Session(name: "sdk", agentRuntime: .sdk)
        let terminal = Session(name: "terminal")
        appState.sessions = [sdk, terminal]
        let store = Self.tempStore()
        let router = makeRouter(appState, store: store)
        let publisher = publisher(appState, store)
        var state = AgentProjectionState(sessionID: sdk.id)
        publish(publisher, sdk.id, [.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running))],
                into: &state)
        appState.hookState(for: terminal.id).activityState = .working

        await hook(router, sdk.id, "Stop")
        await hook(router, sdk.id, "UserPromptSubmit")
        let hookState = appState.hookState(for: sdk.id)
        #expect(hookState.activityState == .working)
        #expect(hookState.hookEvents.map(\.eventName) == ["Stop", "UserPromptSubmit"])
        #expect(hookState.lastPromptAt != nil)

        // A terminal session's Stop still ends its turn.
        await hook(router, terminal.id, "Stop")
        #expect(appState.hookState(for: terminal.id).activityState == .done)
    }

    @Test("mark-session-visited records the visit, which clears unseen_completion")
    func markSessionVisited() async throws {
        let appState = AppState()
        // Created before its run, and never opened: a session started in the
        // background (auto, a cascade).
        let createdAt = try #require(ISO8601DateFormatter().date(from: "2026-12-08T19:00:00Z"))
        let session = Session(name: "sdk", agentRuntime: .sdk, createdAt: createdAt)
        appState.sessions.append(session)
        let store = Self.tempStore()
        store.mutate { $0.sessions = [session] }
        let router = makeRouter(appState, store: store)
        let publisher = publisher(appState, store)
        // Never opened, then a run completed: unseen, since the session's
        // creation stands in for a visit. (Published in one go, so no
        // working is held first.)
        #expect(appState.sessions[0].lastVisitedAt == nil)
        var state = AgentProjectionState(sessionID: session.id)
        AgentProjection.apply([
            AgentRuntimeEvent(
                sessionID: session.id, at: "2026-12-08T20:00:01.000Z",
                body: .turnStarted(AgentRuntimeTurnStarted(turnID: "turn:1", status: .running))),
            AgentRuntimeEvent(
                sessionID: session.id, at: "2026-12-08T20:00:09.000Z",
                body: .turnCompleted(AgentRuntimeTurnCompleted(
                    turnID: "turn:1", status: .completed,
                    usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 5))),
        ], to: &state)
        publisher.hold(session.id, status: state.status, highWater: state.highWater, pendingRequests: [])
        publisher.refresh(sessionID: session.id)
        #expect(appState.hookState(for: session.id).activityState == .done)

        var result = try await getSession(router, session.id)
        #expect(result["unseen_completion"] == .bool(true))
        #expect(result["latest_run_completed_at"] == .string("2026-12-08T20:00:09.000Z"))

        let response = await router.handle(request: JSONRPCRequest(
            id: 3, method: "mark-session-visited", params: ["session_id": .string(session.id.uuidString)]))
        #expect(response.result?["visited_at"]?.stringValue != nil)
        #expect(store.data.sessions.first?.lastVisitedAt != nil)
        result = try await getSession(router, session.id)
        #expect(result["unseen_completion"] == .bool(false))

        // A visit before the run counts like the creation time did.
        appState.sessions[0].lastVisitedAt = createdAt.addingTimeInterval(60)
        result = try await getSession(router, session.id)
        #expect(result["unseen_completion"] == .bool(true))
        // A session created after its latest completed run (none can be,
        // but the clock is only compared) reads as seen.
        appState.sessions[0].lastVisitedAt = nil
        appState.sessions[0].createdAt = createdAt.addingTimeInterval(7_200)
        result = try await getSession(router, session.id)
        #expect(result["unseen_completion"] == .bool(false))

        let missing = await router.handle(request: JSONRPCRequest(
            id: 4, method: "mark-session-visited", params: ["session_id": .string(UUID().uuidString)]))
        #expect(missing.error != nil)
    }
}
