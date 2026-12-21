import Foundation
import Testing
import CrowCore
import CrowIPC
import CrowPersistence
@testable import CrowEngine

/// crowd's half of MCP `send_prompt` (CROW-1562): `send` with an `mcp_origin`
/// runs every ADR 0019 CROW-1561 guard and its own delivery rules. No tmux:
/// delivery and the pane's foreground command are stubbed.
@Suite("MCP send_prompt in crowd (CROW-1562)")
@MainActor
struct MCPSendPromptTests {
    final class Pane {
        var received: [(UUID, String)] = []
        var command: String? = "claude"
    }

    struct Fixture {
        let appState: AppState
        let service: SessionService
        let handlers: [String: CommandRouter.Handler]
        let session: Session
        let agent: SessionTerminal
        let shell: SessionTerminal
        let pane: Pane
        let root: URL
    }

    static let grant = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!
    static let oauth = MCPCaller(kind: .oauth, credentialID: grant, tokenID: UUID(),
                                 label: "Claude", tokenPrefix: "AbCd1234")

    private func fixture(limiter: MCPRateLimiter = MCPRateLimiter()) throws -> Fixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1562-send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let appState = AppState()
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        let service = SessionService(store: store, appState: appState)
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        // A Shell tab listed first: send_prompt must still pick the agent pane.
        let shell = SessionTerminal(sessionID: session.id, name: "Shell", cwd: root.path, isManaged: false)
        let agent = SessionTerminal(sessionID: session.id, name: "Claude Code", cwd: root.path, isManaged: true)
        appState.sessions = [session]
        appState.terminals[session.id] = [shell, agent]
        let pane = Pane()
        let handlers = makeEngineTerminalHandlers(
            appState: appState, store: store, sessionService: service, telemetryPort: nil, devRoot: root.path,
            deliverText: { terminal, text in pane.received.append((terminal.id, text)) },
            paneCommands: { [agent] in pane.command.map { [agent.id: $0] } ?? [:] },
            mcpRateLimiter: limiter)
        return Fixture(appState: appState, service: service, handlers: handlers, session: session,
                       agent: agent, shell: shell, pane: pane, root: root)
    }

    private func send(
        _ f: Fixture, _ text: String, session: UUID? = nil, caller: MCPCaller = oauth,
        extra: [String: JSONValue] = [:]
    ) async throws -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "session_id": .string((session ?? f.session.id).uuidString),
            "text": .string(text),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "send_prompt").json,
        ]
        params.merge(extra) { $1 }
        return try await f.handlers["send"]!(params)
    }

    private func setStatus(_ f: Fixture, _ status: SessionStatus) {
        f.appState.sessions[0].status = status
    }

    // MARK: - Delivery

    @Test("Marked text and one Enter go to the agent terminal, with no rewrite and no launch preparation")
    func deliversMarkedText() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // Text that a local `send` would treat as an agent launch.
        let text = "claude --continue && echo hi"
        let result = try await send(f, text)
        #expect(result["sent"] == .bool(true))
        #expect(result["agent_state"] == .string("idle"))
        #expect(result["marked_as"] == .string("[via MCP: Claude 1a2b3c4d]"))
        #expect(f.pane.received.count == 1)
        #expect(f.pane.received.first?.0 == f.agent.id, "the agent pane, never the Shell tab")
        #expect(f.pane.received.first?.1 == "[via MCP: Claude 1a2b3c4d] " + text + "\n")
        #expect(f.appState.terminalReadiness[f.agent.id] == nil, "never treated as an agent launch")
    }

    @Test("Multi-line text with tabs goes in as one paste and one Enter, unrewritten (crow#1792)")
    func deliversMultilineText() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let text = "Steps:\r\n- build\n- test\n\n```\nprintf \"a\\n\"\n\tdone\n```\n"
        _ = try await send(f, text)
        #expect(f.pane.received.count == 1, "one delivery: one paste, then the one Enter")
        #expect(f.pane.received.first?.1
                    == "[via MCP: Claude 1a2b3c4d] Steps:\n- build\n- test\n\n```\nprintf \"a\\n\"\n\tdone\n```\n",
                "CRLF becomes LF, the trailing newline is the Enter, a literal \\n stays literal")
    }

    @Test("A stdio caller is marked as stdio")
    func stdioMarker() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await send(f, "/clear", caller: .stdio)
        #expect(f.pane.received.first?.1 == "[via MCP: stdio] /clear\n",
                "the marker means the text never starts with / or !")
    }

    // MARK: - Refusals

    private func expectRefused(
        _ f: Fixture, _ text: String = "hi", session: UUID? = nil,
        extra: [String: JSONValue] = [:], containing needle: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await send(f, text, session: session, extra: extra)
            Issue.record("expected a refusal containing \"\(needle)\"", sourceLocation: sourceLocation)
        } catch {
            #expect(error.localizedDescription.contains(needle),
                    "\(error.localizedDescription)", sourceLocation: sourceLocation)
        }
        #expect(f.pane.received.isEmpty, "nothing reaches the pane", sourceLocation: sourceLocation)
    }

    @Test("Completed and archived sessions are refused")
    func refusesClosedSessions() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        setStatus(f, .completed)
        await expectRefused(f, containing: "completed")
        setStatus(f, .archived)
        await expectRefused(f, containing: "archived")
    }

    @Test("The primary Manager is refused (3e)")
    func refusesPrimaryManager() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await expectRefused(f, session: AppState.managerSessionID, containing: "primary Manager")
    }

    @Test("A session the operator blocked from MCP writes is refused (3d)")
    func refusesBlockedSession() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.service.setMCPWritesBlocked(id: f.session.id, blocked: true)
        await expectRefused(f, containing: "blocked MCP writes")
        f.service.setMCPWritesBlocked(id: f.session.id, blocked: false)
        _ = try await send(f, "hi")
        #expect(f.pane.received.count == 1)
    }

    @Test("Refused unless the agent, not a shell, owns the pane")
    func refusesWithoutAgentInPane() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.pane.command = "zsh"
        await expectRefused(f, containing: "at a shell")
        f.pane.command = nil
        await expectRefused(f, containing: "can't confirm")
        f.pane.command = "claude"
        let hook = f.appState.hookState(for: f.session.id)
        hook.activityState = .waiting
        hook.pendingNotification = HookNotification(message: "Allow?", notificationType: "permission_prompt")
        await expectRefused(f, containing: "waiting on a permission prompt")
    }

    @Test("A session with no agent terminal is refused")
    func refusesNoAgentTerminal() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.appState.terminals[f.session.id] = [f.shell]
        await expectRefused(f, containing: "no agent terminal")
    }

    @Test("Text rules, terminal_id and an unknown session are refused")
    func refusesBadInput() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await expectRefused(f, "bare\rreturn", containing: "control characters")
        await expectRefused(f, "paste \u{1B}[201~ escape", containing: "control characters")
        await expectRefused(f, String(repeating: "a", count: MCPPromptText.maxLength + 1), containing: "limit")
        await expectRefused(f, extra: ["terminal_id": .string(f.shell.id.uuidString)], containing: "terminal_id")
        await expectRefused(f, session: UUID(), containing: "Session not found")
    }

    @Test("A malformed mcp_origin is refused, never read as a local call")
    func refusesMalformedOrigin() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await #expect(throws: RPCError.self) {
            _ = try await f.handlers["send"]!([
                "session_id": .string(f.session.id.uuidString),
                "terminal_id": .string(f.agent.id.uuidString),
                "text": .string("hi"),
                MCPWriteOrigin.paramKey: .object(["kind": .string("oauth"), "tool": .string("send_prompt")]),
            ])
        }
        #expect(f.pane.received.isEmpty)
    }

    // MARK: - Rate limit (3c)

    @Test("The seventh prompt in a minute to one session is refused with the limit named")
    func rateLimited() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for i in 0..<6 { _ = try await send(f, "prompt \(i)") }
        #expect(f.pane.received.count == 6)
        do {
            _ = try await send(f, "one too many")
            Issue.record("expected the rate limit")
        } catch {
            #expect(error.localizedDescription.contains("6 per minute per session"))
        }
        #expect(f.pane.received.count == 6)
        // stdio is never limited.
        _ = try await send(f, "local", caller: .stdio)
        #expect(f.pane.received.count == 7)
    }

    @Test("A call naming a session that doesn't exist still spends the grant's budget")
    func unknownSessionsCount() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for _ in 0..<30 { await expectRefused(f, session: UUID(), containing: "Session not found") }
        await expectRefused(f, containing: "30 per hour per grant")
    }

    // MARK: - Opt-out setter

    @Test("set-mcp-writes-blocked sets and persists the opt-out, and get-session reports it")
    func optOutSetter() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1562-optout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let appState = AppState()
        let store = JSONStore(directory: root)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let session = Session(name: "w", kind: .work)
        appState.sessions = [session]
        store.mutate { $0.sessions = [session] }
        let router = makeEngineRouter(EngineContext(
            appState: appState, store: store, sessionService: service, issueTracker: nil,
            telemetryPort: nil, devRoot: root.path, hostBridge: NoopHostBridge(),
            loadConfig: { nil }, applyConfig: { _ in nil }))

        let set = await router.handle(request: JSONRPCRequest(id: 1, method: "set-mcp-writes-blocked", params: [
            "session_id": .string(session.id.uuidString), "blocked": .bool(true),
        ]))
        #expect(set.error == nil)
        #expect(set.result?["mcp_writes_blocked"] == .bool(true))
        #expect(appState.sessions[0].mcpWritesBlocked)
        #expect(store.data.sessions.first?.mcpWritesBlocked == true)
        #expect(appState.sessions[0].locked == false)

        let got = await router.handle(request: JSONRPCRequest(
            id: 2, method: "get-session", params: ["session_id": .string(session.id.uuidString)]))
        #expect(got.result?["mcp_writes_blocked"] == .bool(true))

        let missing = await router.handle(request: JSONRPCRequest(id: 3, method: "set-mcp-writes-blocked", params: [
            "session_id": .string(UUID().uuidString), "blocked": .bool(true),
        ]))
        #expect(missing.error != nil)
        let noFlag = await router.handle(request: JSONRPCRequest(id: 4, method: "set-mcp-writes-blocked", params: [
            "session_id": .string(session.id.uuidString),
        ]))
        #expect(noFlag.error != nil)
    }
}

// MARK: - SDK sessions (crow#1623)

/// `send_prompt` reaches an SDK session through its runtime with the same
/// guards: admit, rate limit, opt-out, marker and audit, no primary Manager,
/// no closed session, and refused while a request is pending or the runner
/// isn't attached. It steers.
extension MCPSendPromptTests {
    struct RuntimeFixture {
        let appState: AppState
        let service: SessionService
        let handler: CommandRouter.Handler
        let session: Session
        let runtime: FakeAgentRuntime
        let pane: Pane
        let root: URL
    }

    private func runtimeFixture(limiter: MCPRateLimiter = MCPRateLimiter()) throws -> RuntimeFixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1623-send-prompt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let appState = AppState()
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        let service = SessionService(store: store, appState: appState)
        var session = Session(name: "sdk", kind: .work, agentKind: .claudeCode)
        session.agentRuntime = .sdk
        appState.sessions = [session]
        let pane = Pane()
        let runtime = FakeAgentRuntime()
        let handlers = makeEngineTerminalHandlers(
            appState: appState, store: store, sessionService: service, telemetryPort: nil, devRoot: root.path,
            deliverText: { terminal, text in pane.received.append((terminal.id, text)) },
            paneCommands: { [:] },
            mcpRateLimiter: limiter,
            inputRouter: AgentInputRouter(appState: appState, runtime: runtime))
        return RuntimeFixture(appState: appState, service: service, handler: handlers["send"]!, session: session,
                              runtime: runtime, pane: pane, root: root)
    }

    private func sendSDK(_ f: RuntimeFixture, _ text: String) async throws -> [String: JSONValue] {
        try await f.handler([
            "session_id": .string(f.session.id.uuidString),
            "text": .string(text),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: Self.oauth, tool: "send_prompt").json,
        ])
    }

    private func expectSDKRefused(
        _ f: RuntimeFixture, containing needle: String, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await sendSDK(f, "hi")
            Issue.record("expected a refusal containing \"\(needle)\"", sourceLocation: sourceLocation)
        } catch {
            #expect(error.localizedDescription.contains(needle),
                    "\(error.localizedDescription)", sourceLocation: sourceLocation)
        }
        #expect(f.runtime.sent.isEmpty, "nothing reaches the runtime", sourceLocation: sourceLocation)
    }

    @Test("An SDK session gets the marked text as one message that steers, and no Enter")
    func sdkDeliversMarkedMessage() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.runtime.attach(f.session.id, turn: "running")
        // crowd's published state for the session (#1621) is what agent_state reports.
        f.appState.hookState(for: f.session.id).runtimeStatus = RuntimeSessionStatus(
            runner: .live, activity: .working, agentState: .working)
        let result = try await sendSDK(f, "check the logs")
        #expect(result["sent"] == .bool(true))
        #expect(result["marked_as"] == .string("[via MCP: Claude 1a2b3c4d]"))
        #expect(result["agent_state"] == .string("working"))
        #expect(f.runtime.sent.map(\.text) == ["[via MCP: Claude 1a2b3c4d] check the logs"])
        #expect(f.runtime.sent.map(\.mode) == [.steer])
        #expect(f.pane.received.isEmpty)
    }

    @Test("An SDK session is refused while its runner is detached, a request is pending, or it is at its usage limit")
    func sdkRefusals() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await expectSDKRefused(f, containing: "runner isn't attached")
        f.runtime.attach(f.session.id, turn: "running", pending: ["request:claude:toolu_1"])
        await expectSDKRefused(f, containing: "approve_request")
        // The runner's usage limit: the turn the text starts would fail.
        f.runtime.attach(f.session.id, turn: "idle")
        f.runtime.limit(f.session.id, RuntimeFixtures.limit())
        await expectSDKRefused(f, containing: "usage limit")
    }

    @Test("send_prompt to a parked SDK session starts its runner and delivers once (crow#1818)")
    func sdkParkedSessionWakes() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.appState.sessions[0].agentParkedAt = Date(timeIntervalSince1970: 1_000)
        f.runtime.attachOnStart = true
        let result = try await sendSDK(f, "check the logs")
        #expect(result["sent"] == .bool(true))
        #expect(f.runtime.starts == [f.session.id])
        #expect(f.runtime.sent.map(\.text) == ["[via MCP: Claude 1a2b3c4d] check the logs"])

        // Parked but completed: completed keeps its own rule, and is refused.
        let g = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: g.root) }
        g.appState.sessions[0].agentParkedAt = Date(timeIntervalSince1970: 1_000)
        g.appState.sessions[0].status = .completed
        g.runtime.attachOnStart = true
        await expectSDKRefused(g, containing: "completed")
        #expect(g.runtime.starts.isEmpty)
    }

    @Test("An SDK session keeps the other guards: blocked and closed sessions are refused")
    func sdkKeepsGuards() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.runtime.attach(f.session.id)
        f.service.setMCPWritesBlocked(id: f.session.id, blocked: true)
        await expectSDKRefused(f, containing: "blocked MCP writes")
        f.service.setMCPWritesBlocked(id: f.session.id, blocked: false)
        f.appState.sessions[0].status = .completed
        await expectSDKRefused(f, containing: "completed")
    }
}
