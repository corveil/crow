import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// crow#1634: every Crow input reaches a Manager on the SDK runtime as one
/// queued turn with a command id, through its input route: `work-on-issue`
/// (and the batch form), `todo talk` and `todo explore` on a live Manager. A
/// recording runtime stands in for the runner supervisor, the Managers are
/// put straight into `AppState` (no runner, no tmux, no folder writes) and
/// the dev root is a temp folder (ADR 0012).
@Suite("SDK Managers: every input path goes through the runtime", .serialized)
struct SDKManagerInputTests {

    /// The supervisor as the input route sees it: a connected runner per
    /// session, and every message it was sent.
    final class RecordingRuntime: AgentRuntimeControl, @unchecked Sendable {
        struct Sent: Equatable {
            var session: UUID
            var text: String
            var mode: AgentRuntimeSendMode
            var commandID: UUID
        }

        private let lock = NSLock()
        private var _sent: [Sent] = []
        private var _starts: [UUID] = []
        private var pending: [UUID: [String]] = [:]
        private var running: Set<UUID> = []

        var sent: [Sent] { lock.withLock { _sent } }
        var starts: [UUID] { lock.withLock { _starts } }
        func attach(_ session: UUID, pending ids: [String] = []) {
            lock.withLock {
                running.insert(session)
                pending[session] = ids
            }
        }

        func start(session: UUID) async throws -> AgentRunnerInfo {
            lock.withLock {
                _starts.append(session)
                running.insert(session)
            }
            return runnerInfo(session: session)
        }

        func send(
            session: UUID, content: [AgentRuntimeContentBlock], attachments: [AgentRuntimeAttachment], commandID: UUID,
            mode: AgentRuntimeSendMode
        ) async throws {
            let text = content.compactMap { block -> String? in
                if case .text(let t) = block { return t }
                return nil
            }.joined()
            lock.withLock { _sent.append(Sent(session: session, text: text, mode: mode, commandID: commandID)) }
        }

        func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws {}
        func interrupt(session: UUID, commandID: String) async throws {}
        func forceStop(session: UUID, commandID: String) async throws {}
        func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
            -> AgentOptionsReceipt { AgentOptionsReceipt(applied: .now) }
        func catalog(session: UUID) async throws -> AgentRuntimeCatalog { throw AgentRuntimeError.notRunning }
        func cachedCatalog(session: UUID) -> AgentRuntimeCatalog? { nil }
        func stop(session: UUID, reason: String) async throws { lock.withLock { _ = running.remove(session) } }
        func status(session: UUID) async -> AgentRunnerInfo { runnerInfo(session: session) }
        func runnerInfo(session: UUID) -> AgentRunnerInfo {
            lock.withLock {
                guard running.contains(session) else { return .stopped }
                return AgentRunnerInfo(
                    state: .running, runnerID: "runner-1", connected: true, turnState: "idle",
                    pendingRequests: pending[session] ?? [])
            }
        }
    }

    private struct Harness {
        let appState: AppState
        let router: CommandRouter
        let runtime: RecordingRuntime
        let extraID: UUID
        let devRoot: String

        func call(_ method: String, _ params: [String: JSONValue] = [:]) async -> JSONRPCResponse {
            await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
        }
    }

    /// The primary Manager and one extra Manager, both on the SDK runtime
    /// with a connected runner.
    @MainActor
    private func harness() throws -> Harness {
        let devRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1634-\(UUID().uuidString.prefix(8))").path
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(name: "Corveil")]
        config.defaults.managerWorkspace = "Corveil"
        config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["manager": .sdk])
        try ConfigStore.saveConfig(config, devRoot: devRoot)

        let appState = AppState()
        var primary = Session(
            id: AppState.managerSessionID, name: "Manager", kind: .manager, agentKind: .claudeCode,
            agentRuntime: .sdk)
        primary.harnessConversationID = "conv-primary"
        var extra = Session(name: "Explore flaky test", kind: .manager, agentKind: .claudeCode, agentRuntime: .sdk)
        extra.harnessConversationID = "conv-extra"
        appState.sessions = [primary, extra]

        let store = JSONStore.temporary()
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let runtime = RecordingRuntime()
        runtime.attach(primary.id)
        runtime.attach(extra.id)
        let settings = config.sdkRuntime
        service.managerSDKSettings = { settings }
        // crowd has reattached its runners already. Marked before the runtime
        // is wired, so the startup launch starts nothing: each test starts
        // from running Managers.
        service.markSDKRuntimeReady()
        service.agentRuntime = runtime
        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(), devRoot: devRoot, cockpit: nil,
            sessionService: service, agentRuntime: runtime)
        return Harness(appState: appState, router: router, runtime: runtime, extraID: extra.id, devRoot: devRoot)
    }

    // MARK: - work-on-issue

    @Test("work-on-issue and the batch never reach a Manager's conversation (crow#1988)")
    func workOnIssueLeavesThePrimaryAlone() async throws {
        let h = try await harness()
        defer { try? FileManager.default.removeItem(atPath: h.devRoot) }
        // This router has no dispatcher: a ticket link then fails, rather than
        // being typed.
        let one = await h.call("work-on-issue", ["url": .string("https://github.com/o/r/issues/3")])
        #expect(one.error != nil)
        let batch = await h.call("batch-work-on-issues", ["urls": .array([.string("https://github.com/o/r/issues/1")])])
        #expect(batch.error != nil)
        #expect(h.runtime.sent.isEmpty)
        #expect(h.runtime.starts.isEmpty)
    }

    // MARK: - todo talk / explore

    /// A Scratch item linked to the extra SDK Manager, as `todo explore` leaves it.
    private func linkedItem(_ h: Harness) async throws -> String {
        let added = await h.call("todo-add", ["text": .string("Explore the flaky test")])
        let id = try #require(added.result?["todo"]?.objectValue?["id"]?.stringValue)
        let linked = await h.call("todo-link", [
            "todo_id": .string(id), "type": .string("session"),
            "session_id": .string(h.extraID.uuidString), "label": .string("explore"),
        ])
        #expect(linked.error == nil)
        return id
    }

    @Test("todo talk reaches the linked SDK Manager as one queued turn")
    func todoTalk() async throws {
        let h = try await harness()
        defer { try? FileManager.default.removeItem(atPath: h.devRoot) }
        let id = try await linkedItem(h)
        let response = await h.call("todo-talk", ["todo_id": .string(id), "text": .string("Any luck?")])

        #expect(response.error == nil)
        #expect(response.result?["sent"] == .bool(true))
        #expect(h.runtime.sent.map(\.session) == [h.extraID])
        #expect(h.runtime.sent.map(\.text) == ["Any luck?"])
        #expect(h.runtime.sent.map(\.mode) == [.queue])
    }

    @Test("todo explore on a live SDK Manager points it at the refreshed brief, as a queued turn")
    func todoExploreLiveManager() async throws {
        let h = try await harness()
        let brief = TodoRPC.explorePromptPath(sessionID: h.extraID)
        defer {
            try? FileManager.default.removeItem(atPath: h.devRoot)
            try? FileManager.default.removeItem(atPath: brief)
        }
        let id = try await linkedItem(h)
        let response = await h.call("todo-explore", ["todo_id": .string(id)])

        #expect(response.error == nil)
        #expect(response.result?["seeded"] == .bool(true))
        #expect(response.result?["session_id"] == .string(h.extraID.uuidString))
        let sent = try #require(h.runtime.sent.first)
        #expect(h.runtime.sent.count == 1)
        #expect(sent.session == h.extraID)
        #expect(sent.mode == .queue)
        #expect(sent.text.contains(brief), "a one-line pointer to the brief file, never the brief itself")
        #expect(FileManager.default.fileExists(atPath: brief))
    }

    @Test("todo talk to an SDK Manager whose runner holds a question is refused, not answered")
    func todoTalkWithAnOpenQuestion() async throws {
        let h = try await harness()
        defer { try? FileManager.default.removeItem(atPath: h.devRoot) }
        let id = try await linkedItem(h)
        h.runtime.attach(h.extraID, pending: ["request:claude:toolu_q"])
        let response = await h.call("todo-talk", ["todo_id": .string(id), "text": .string("Any luck?")])
        #expect(response.error != nil)
        #expect(h.runtime.sent.isEmpty)
    }
}
