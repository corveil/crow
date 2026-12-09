import Foundation
import Testing
import CrowCore
import CrowIPC
import CrowPersistence
@testable import CrowEngine

/// #1437: the `send` RPC reports a failed delivery instead of `sent: true`,
/// and `raw: true` (the web Chat view) sends the text exactly as typed.
@Suite struct SendDeliveryTests {
    @MainActor
    final class Pane {
        var received: [String] = []
        var failure: (any Error)?
    }

    struct Fixture {
        let handler: CommandRouter.Handler
        let session: Session
        let terminal: SessionTerminal
        let pane: Pane
        let root: URL
    }

    @MainActor
    private func fixture() throws -> Fixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1437-send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let appState = AppState()
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        let service = SessionService(store: store, appState: appState)
        // A plain (unmanaged) terminal: no agent-launch preparation runs, so
        // the handler hands the text straight to `deliverText`.
        let session = Session(name: "w", kind: .work, agentKind: .claudeCode)
        let terminal = SessionTerminal(sessionID: session.id, cwd: root.path, command: nil, isManaged: false)
        appState.sessions = [session]
        appState.terminals[session.id] = [terminal]
        let pane = Pane()
        let handlers = makeEngineTerminalHandlers(
            appState: appState, store: store, sessionService: service, telemetryPort: nil, devRoot: root.path,
            deliverText: { _, text in
                if let failure = pane.failure { throw failure }
                pane.received.append(text)
            })
        return Fixture(handler: try #require(handlers["send"]), session: session, terminal: terminal,
                       pane: pane, root: root)
    }

    private func params(_ f: Fixture, _ text: String, raw: Bool? = nil,
                        terminal: UUID? = nil) -> [String: JSONValue] {
        var p: [String: JSONValue] = [
            "session_id": .string(f.session.id.uuidString),
            "terminal_id": .string((terminal ?? f.terminal.id).uuidString),
            "text": .string(text),
        ]
        if let raw { p["raw"] = .bool(raw) }
        return p
    }

    /// `crow send "yes\n"` keeps its documented meaning: a literal `\n`
    /// becomes a real newline (Enter), `\t` a tab.
    @Test @MainActor func cliSendRewritesLiteralEscapes() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let result = try await f.handler(params(f, #"a\tb\n"#))
        #expect(result == ["sent": .bool(true)])
        #expect(f.pane.received == ["a\tb\n"])
    }

    /// The Chat view sends `raw: true`: pasted code keeps its escapes.
    @Test @MainActor func rawSendLeavesLiteralEscapesAlone() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let typed = #"print("a\nb\tc")"# + "\nsecond line\n"
        _ = try await f.handler(params(f, typed, raw: true))
        #expect(f.pane.received == [typed])
    }

    @Test @MainActor func rawFalseBehavesLikeTheCLI() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await f.handler(params(f, #"x\n"#, raw: false))
        #expect(f.pane.received == ["x\n"])
    }

    /// A tmux failure used to be logged and answered with `sent: true`, so
    /// the Chat view cleared the composer and the text was lost.
    @Test @MainActor func failedDeliveryIsAnError() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.pane.failure = CocoaError(.fileWriteUnknown)
        await #expect(throws: RPCError.self) {
            _ = try await f.handler(params(f, "hello\n", raw: true))
        }
    }

    @Test @MainActor func unknownTerminalIsAnError() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await #expect(throws: RPCError.self) {
            _ = try await f.handler(params(f, "hello\n", terminal: UUID()))
        }
        #expect(f.pane.received.isEmpty)
    }
}

// MARK: - SDK sessions (crow#1623)

/// `send` without `terminal_id` goes to the session's agent: an SDK session's
/// as one message through its runtime, a terminal session's typed into its
/// agent terminal. A named Shell tab still gets keystrokes.
extension SendDeliveryTests {
    struct RuntimeFixture {
        let handler: CommandRouter.Handler
        let appState: AppState
        let runtime: FakeAgentRuntime
        let sdk: Session
        let shell: SessionTerminal
        let term: Session
        let agentTerminal: SessionTerminal
        let pane: Pane
        let root: URL
    }

    @MainActor
    private func runtimeFixture() throws -> RuntimeFixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1623-send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let appState = AppState()
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        let service = SessionService(store: store, appState: appState)
        var sdk = Session(name: "sdk", kind: .work, agentKind: .claudeCode)
        sdk.agentRuntime = .sdk
        let shell = SessionTerminal(sessionID: sdk.id, name: "Shell", cwd: root.path, command: nil, isManaged: false)
        let term = Session(name: "term", kind: .work, agentKind: .claudeCode)
        let agentTerminal = SessionTerminal(sessionID: term.id, name: "Claude Code", cwd: root.path, isManaged: true)
        appState.sessions = [sdk, term]
        appState.terminals[sdk.id] = [shell]
        appState.terminals[term.id] = [agentTerminal]
        let pane = Pane()
        let runtime = FakeAgentRuntime()
        let router = AgentInputRouter(appState: appState, runtime: runtime)
        let handlers = makeEngineTerminalHandlers(
            appState: appState, store: store, sessionService: service, telemetryPort: nil, devRoot: root.path,
            deliverText: { _, text in pane.received.append(text) },
            paneCommands: { [agentTerminal] in [agentTerminal.id: "claude"] },
            inputRouter: router)
        return RuntimeFixture(
            handler: try #require(handlers["send"]), appState: appState, runtime: runtime, sdk: sdk, shell: shell,
            term: term, agentTerminal: agentTerminal, pane: pane, root: root)
    }

    private func sdkParams(_ f: RuntimeFixture, _ text: String, extra: [String: JSONValue] = [:]) -> [String: JSONValue] {
        var p: [String: JSONValue] = ["session_id": .string(f.sdk.id.uuidString), "text": .string(text)]
        p.merge(extra) { $1 }
        return p
    }

    @Test @MainActor func sdkSessionGetsOneMessageThatSteersByDefault() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.runtime.attach(f.sdk.id, turn: "running")
        // `crow send` rewrites a literal `\n`; the trailing newline is then dropped.
        let result = try await f.handler(sdkParams(f, #"line one\nline two\n"#))
        #expect(result["sent"] == .bool(true))
        #expect(result["route"] == .string("sdk"))
        #expect(result["mode"] == .string("steer"))
        #expect(f.runtime.sent.map(\.text) == ["line one\nline two"])
        #expect(f.runtime.sent.map(\.mode) == [.steer])
        #expect(f.pane.received.isEmpty, "nothing typed into tmux")
    }

    @Test @MainActor func queueModeHoldsTheMessageForTheNextTurn() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.runtime.attach(f.sdk.id, turn: "running")
        let result = try await f.handler(sdkParams(f, "after this\n", extra: ["mode": .string("queue")]))
        #expect(result["mode"] == .string("queue"))
        #expect(f.runtime.sent.map(\.mode) == [.queue])
        await #expect(throws: RPCError.self) {
            _ = try await f.handler(sdkParams(f, "x", extra: ["mode": .string("later")]))
        }
    }

    @Test @MainActor func sdkSendIsRefusedWhileARequestIsPending() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.runtime.attach(f.sdk.id, turn: "running", pending: ["request:claude:toolu_q"])
        do {
            _ = try await f.handler(sdkParams(f, "hello\n"))
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("crow approve"))
            #expect(error.localizedDescription.contains("crow answer-question"))
        }
        #expect(f.runtime.sent.isEmpty)
    }

    @Test @MainActor func aShellTabOfAnSDKSessionStillGetsKeystrokes() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let result = try await f.handler(sdkParams(f, #"ls\n"#, extra: ["terminal_id": .string(f.shell.id.uuidString)]))
        #expect(result == ["sent": .bool(true)])
        #expect(f.pane.received == ["ls\n"])
        #expect(f.runtime.sent.isEmpty)
    }

    @Test @MainActor func anSDKSessionsManagedTerminalIsRefused() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let managed = SessionTerminal(sessionID: f.sdk.id, name: "Claude Code", cwd: f.root.path, isManaged: true)
        f.appState.terminals[f.sdk.id]?.append(managed)
        do {
            _ = try await f.handler(sdkParams(f, "claude --continue\n", extra: ["terminal_id": .string(managed.id.uuidString)]))
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("SDK runtime"))
        }
        #expect(f.pane.received.isEmpty, "a second agent on the conversation")
    }

    @Test @MainActor func aTerminalSessionWithoutTerminalIDTypesIntoItsAgentTerminal() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let result = try await f.handler(["session_id": .string(f.term.id.uuidString), "text": .string("yes\n")])
        #expect(result == ["sent": .bool(true)])
        #expect(f.pane.received == ["yes\n"])
        #expect(f.runtime.sent.isEmpty)
    }

    @Test @MainActor func aMalformedTerminalIDIsRefused() async throws {
        let f = try runtimeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await #expect(throws: RPCError.self) {
            _ = try await f.handler(sdkParams(f, "x", extra: ["terminal_id": .string("nope")]))
        }
    }
}
