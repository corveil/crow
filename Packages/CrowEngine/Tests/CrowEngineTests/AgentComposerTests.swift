import Foundation
import Testing
import CrowCore
import CrowIPC
import CrowPersistence
@testable import CrowEngine

/// crow#1631: the SDK session view's composer, crowd's side. The message
/// queue crowd holds for each SDK session, attachments resolved inside the
/// session's artifact folder, the Stop's phases, and the composer's RPCs. No
/// runner: the runtime is a fake.
@Suite("SDK composer (crow#1631)")
@MainActor
struct AgentComposerTests {
    struct Fixture {
        let base: AgentInputRouterTests.Fixture
        let queue: AgentMessageQueue
        let folder: URL
        var sdk: Session { base.sdk }
        var runtime: FakeAgentRuntime { base.runtime }
        var appState: AppState { base.appState }
    }

    static func fixture() throws -> Fixture {
        let base = AgentInputRouterTests.fixture()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1631-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ids = Counter()
        let queue = AgentMessageQueue(
            appState: base.appState, store: nil, router: base.router,
            newCommandID: { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", ids.next()))! },
            artifactFolder: { _ in folder })
        return Fixture(base: base, queue: queue, folder: folder)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func next() -> Int { lock.withLock { n += 1; return n } }
    }

    static func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "AAAAAAAA-0000-0000-0000-%012d", n))! }

    // MARK: - Queue

    @Test("Queued messages wait while a turn runs, in order; the same id queued twice is one entry")
    func queueOrder() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "first", id: Self.id(1))
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "second\n", id: Self.id(2))
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "first again", id: Self.id(1))
        let queue = f.queue.state(f.sdk.id)
        #expect(queue.entries.map(\.text) == ["first", "second"])
        #expect(f.runtime.sent.isEmpty, "nothing goes while the turn runs")
        #expect(f.appState.sessions.first { $0.id == f.sdk.id }?.agentQueue?.entries.count == 2, "held on the session")

        // The turn completes: the head goes as the next turn, then the next.
        f.runtime.attach(f.sdk.id, turn: "idle")
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "completed")
        #expect(f.runtime.sent.map(\.text) == ["first"])
        #expect(f.runtime.sent.first?.mode == .queue)
        #expect(f.runtime.sent.first?.commandID == Self.id(1), "sent under the id it was queued with")
        #expect(f.queue.state(f.sdk.id).entries.map(\.text) == ["second"])
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "completed")
        #expect(f.runtime.sent.map(\.text) == ["first", "second"])
        #expect(f.queue.state(f.sdk.id).isEmpty)
        #expect(f.appState.sessions.first { $0.id == f.sdk.id }?.agentQueue == nil, "an empty queue isn't stored")
    }

    @Test("With nothing running and nothing held, a queued message goes at once")
    func queueWhenIdle() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "idle")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "go", id: Self.id(1))
        #expect(f.runtime.sent.map(\.text) == ["go"])
        #expect(f.queue.state(f.sdk.id).entries.isEmpty)
    }

    // MARK: - Completed and archived sessions (crow#1685)

    func setStatus(_ f: Fixture, _ status: SessionStatus) {
        if let i = f.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) { f.appState.sessions[i].status = status }
    }

    @Test("crow send --queue to a completed session whose runner stopped starts it, and the message goes at once")
    func queueStartsStoppedRunner() async throws {
        let f = try Self.fixture()
        setStatus(f, .completed)
        f.runtime.attachOnStart = true
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "one more thing", id: Self.id(1))
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.map(\.text) == ["one more thing"])
        #expect(f.runtime.sent.first?.commandID == Self.id(1))
        #expect(f.queue.state(f.sdk.id).entries.isEmpty)
        #expect(f.appState.sessions.first { $0.id == f.sdk.id }?.status == .completed)
    }

    @Test("A paused queue starts no runner: the message waits for Send now, which starts it")
    func pausedQueueStartsNothing() async throws {
        let f = try Self.fixture()
        setStatus(f, .completed)
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "a", id: Self.id(1))
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "interrupted")
        #expect(f.queue.state(f.sdk.id).paused)
        f.runtime.detach(f.sdk.id, state: .stopped)
        f.runtime.attachOnStart = true
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "b", id: Self.id(2))
        #expect(f.runtime.starts.isEmpty)
        #expect(f.queue.state(f.sdk.id).entries.map(\.text) == ["a", "b"])

        // Send now is the operator's message: it brings the runner back.
        _ = try await f.queue.sendNow(sessionID: f.sdk.id, id: nil)
        #expect(f.runtime.starts == [f.sdk.id])
        #expect(f.runtime.sent.map(\.text) == ["a"])
    }

    @Test("A queued message to an archived session is refused, or to a runner that won't start; nothing is queued")
    func queueRefusesArchivedAndFailedStart() async throws {
        let f = try Self.fixture()
        setStatus(f, .archived)
        await #expect(throws: AgentInputError.sessionArchived(name: "sdk-work", id: f.sdk.id)) {
            try await f.queue.enqueue(sessionID: f.sdk.id, text: "x", id: Self.id(1))
        }
        setStatus(f, .completed)
        f.runtime.startError = AgentRuntimeError.refused("The SDK runtime is off.")
        await #expect(throws: AgentInputError.runnerNotStarted(name: "sdk-work", why: "The SDK runtime is off.")) {
            try await f.queue.enqueue(sessionID: f.sdk.id, text: "x", id: Self.id(2))
        }
        #expect(f.queue.state(f.sdk.id).isEmpty)
        #expect(f.runtime.sent.isEmpty)
    }

    @Test("A Stop holds the queue: nothing starts on its own until Send now, which also lifts the pause")
    func holdAfterStop() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "a", id: Self.id(1))
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "b", id: Self.id(2))
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "interrupted")
        f.runtime.attach(f.sdk.id, turn: "interrupted")
        #expect(f.queue.state(f.sdk.id).paused)
        #expect(f.queue.state(f.sdk.id).pauseReason == "stopped")
        await f.queue.pump(f.sdk.id)
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "completed")
        #expect(f.runtime.sent.isEmpty, "held")

        // Send now, by id: the second one, as a new turn (none runs).
        guard case .sent(let entry, let mode) = try await f.queue.sendNow(sessionID: f.sdk.id, id: Self.id(2)) else {
            Issue.record("expected a send")
            return
        }
        #expect(entry.id == Self.id(2))
        #expect(mode == .queue)
        #expect(f.runtime.sent.map(\.text) == ["b"])
        #expect(!f.queue.state(f.sdk.id).paused)
        #expect(f.queue.state(f.sdk.id).entries.map(\.text) == ["a"])
        // A repeat is a no-op.
        #expect(try await f.queue.sendNow(sessionID: f.sdk.id, id: Self.id(2)) == .notQueued)
        #expect(f.runtime.sent.count == 1)
    }

    @Test("Send now steers into a running turn")
    func sendNowSteers() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "now please", id: Self.id(1))
        guard case .sent(let entry, let mode) = try await f.queue.sendNow(sessionID: f.sdk.id, id: nil) else {
            Issue.record("expected a send")
            return
        }
        #expect(entry.text == "now please")
        #expect(mode == .steer)
        #expect(f.runtime.sent.first?.mode == .steer)
    }

    @Test("A failed turn holds a queue that has messages; an empty queue stays unstored")
    func failedTurn() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "idle")
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "failed")
        #expect(f.queue.state(f.sdk.id).isEmpty)
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "x", id: Self.id(1))
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "failed")
        #expect(f.queue.state(f.sdk.id).pauseReason == "failed")
    }

    @Test("A Stop with nothing queued holds nothing: no \"Queue paused\", and a later queued message goes at once")
    func stopWithEmptyQueue() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        f.queue.hold(sessionID: f.sdk.id, reason: "stopped")
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "interrupted")
        #expect(!f.queue.state(f.sdk.id).paused)
        #expect(f.appState.sessions.first { $0.id == f.sdk.id }?.agentQueue == nil, "nothing stored")
        f.runtime.attach(f.sdk.id, turn: "interrupted")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "after the stop", id: Self.id(1))
        #expect(f.runtime.sent.map(\.text) == ["after the stop"])
    }

    @Test("A held queue whose last entry is removed is no longer paused")
    func heldQueueEmptied() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "a", id: Self.id(1))
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "interrupted")
        #expect(f.queue.state(f.sdk.id).paused)
        try f.queue.remove(sessionID: f.sdk.id, id: Self.id(1))
        #expect(!f.queue.state(f.sdk.id).paused)
        #expect(f.queue.state(f.sdk.id).pauseReason == nil)
        #expect(f.base.appState.sessions.first { $0.id == f.sdk.id }?.agentQueue == nil)
    }

    @Test("An entry being sent can't be removed (Edit in the composer would send it and put it back)")
    func removeWhileSending() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "on its way", id: Self.id(1))
        let queue = f.queue
        let session = f.sdk.id
        let refusal = Refusal()
        f.runtime.onSend = { _ in
            await MainActor.run {
                do { _ = try queue.remove(sessionID: session, id: Self.id(1)) } catch { refusal.set(error.localizedDescription) }
            }
        }
        _ = try await f.queue.sendNow(sessionID: f.sdk.id, id: Self.id(1))
        #expect(refusal.value == AgentMessageQueue.beingSent)
        #expect(f.runtime.sent.map(\.text) == ["on its way"], "sent once")
        #expect(f.queue.state(f.sdk.id).entries.isEmpty, "and out of the queue")
    }

    final class Refusal: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?
        func set(_ value: String) { lock.withLock { text = value } }
        var value: String? { lock.withLock { text } }
    }

    @Test("Nothing goes while a request is open, the runner is detached, or a usage limit is in force")
    func pumpHolds() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "x", id: Self.id(1))
        f.runtime.attach(f.sdk.id, turn: "idle", pending: ["request:claude:a"])
        await f.queue.pump(f.sdk.id)
        f.runtime.detach(f.sdk.id)
        await f.queue.pump(f.sdk.id)
        f.runtime.attach(f.sdk.id, turn: "idle")
        f.runtime.limit(f.sdk.id, RuntimeFixtures.limit())
        await f.queue.pump(f.sdk.id)
        #expect(f.runtime.sent.isEmpty)
        f.runtime.limit(f.sdk.id, nil)
        await f.queue.pump(f.sdk.id)
        #expect(f.runtime.sent.map(\.text) == ["x"])
    }

    @Test("A refused send pauses the queue, and the next try goes under a new command id")
    func refusalPauses() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "x", id: Self.id(1))
        f.runtime.attach(f.sdk.id, turn: "idle")
        f.runtime.refuseNextSends(1)
        await f.queue.pump(f.sdk.id)
        let held = f.queue.state(f.sdk.id)
        #expect(held.paused)
        #expect(held.entries.first?.commandID != Self.id(1))
        #expect(held.entries.first?.id == Self.id(1), "the entry keeps its id")
        _ = try await f.queue.sendNow(sessionID: f.sdk.id, id: nil)
        #expect(f.runtime.sent.map(\.commandID) == [held.entries.first!.commandID])
    }

    @Test("Remove takes an entry out and returns it; a repeat returns nil")
    func remove() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "edit me", id: Self.id(1))
        #expect(try f.queue.remove(sessionID: f.sdk.id, id: Self.id(1))?.text == "edit me")
        #expect(try f.queue.remove(sessionID: f.sdk.id, id: Self.id(1)) == nil)
        #expect(f.queue.state(f.sdk.id).isEmpty)
    }

    @Test("The queue is an SDK session's: a terminal session's is refused, and an empty message too")
    func refusals() async throws {
        let f = try Self.fixture()
        await #expect(throws: AgentInputError.self) {
            try await f.queue.enqueue(sessionID: f.base.term.id, text: "x", id: Self.id(1))
        }
        await #expect(throws: AgentInputError.self) {
            try await f.queue.enqueue(sessionID: f.sdk.id, text: "  \n", id: Self.id(1))
        }
        await #expect(throws: AgentInputError.self) {
            try await f.queue.enqueue(sessionID: f.sdk.id, text: "x", attachments: ["../secret"], id: Self.id(2))
        }
    }

    @Test("A queued message carries its attachments, resolved when it goes")
    func queuedAttachments() async throws {
        let f = try Self.fixture()
        try Data([0x89, 0x50]).write(to: f.folder.appendingPathComponent("shot.png"))
        f.runtime.attach(f.sdk.id, turn: "running")
        try await f.queue.enqueue(sessionID: f.sdk.id, text: "", attachments: ["shot.png"], id: Self.id(1))
        f.runtime.attach(f.sdk.id, turn: "idle")
        await f.queue.turnEnded(sessionID: f.sdk.id, status: "completed")
        let sent = try #require(f.runtime.sent.first)
        #expect(sent.attachments.map(\.name) == ["shot.png"])
        #expect(sent.attachments.first?.path.hasSuffix("/shot.png") == true)
    }

    // MARK: - Attachments

    @Test("An attachment outside the session's artifact folder is refused")
    func attachmentsStayInTheFolder() throws {
        let f = try Self.fixture()
        let outside = f.folder.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).txt")
        try Data("secret".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("ok".utf8).write(to: f.folder.appendingPathComponent("notes.txt"))
        try FileManager.default.createSymbolicLink(
            at: f.folder.appendingPathComponent("link.txt"), withDestinationURL: outside)

        let ok = try AgentAttachments.resolve(sessionID: f.sdk.id, names: ["notes.txt"], folder: f.folder)
        #expect(ok.map(\.name) == ["notes.txt"])
        #expect(ok.first?.path == f.folder.resolvingSymlinksInPath().appendingPathComponent("notes.txt").path)

        for name in ["../" + outside.lastPathComponent, "a/b.txt", "..", ".", ".hidden", "", "x\\y", "link.txt"] {
            #expect(throws: AgentAttachments.Problem.outsideFolder(name)) {
                try AgentAttachments.resolve(sessionID: f.sdk.id, names: [name], folder: f.folder)
            }
        }
        #expect(throws: AgentAttachments.Problem.missing("gone.png")) {
            try AgentAttachments.resolve(sessionID: f.sdk.id, names: ["gone.png"], folder: f.folder)
        }
    }

    // MARK: - Stop

    @Test("A Stop's phase: stopping, closing at 10 s, unresponsive at 20 s or when the runner says so")
    func stopPhases() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let stop = AgentStopState(requestedAt: t0)
        #expect(stop.phase(at: t0) == .stopping)
        #expect(stop.phase(at: t0.addingTimeInterval(9.9)) == .stopping)
        #expect(stop.phase(at: t0.addingTimeInterval(10)) == .closing)
        #expect(stop.phase(at: t0.addingTimeInterval(19.9)) == .closing)
        #expect(stop.phase(at: t0.addingTimeInterval(20)) == .unresponsive)
        var reported = stop
        reported.unresponsiveAt = t0.addingTimeInterval(12)
        #expect(reported.phase(at: t0.addingTimeInterval(12)) == .unresponsive)
        var forced = reported
        forced.forceRequestedAt = t0.addingTimeInterval(13)
        #expect(forced.phase(at: t0.addingTimeInterval(13)) == .forceStopping)
        let json = forced.json(at: t0.addingTimeInterval(13)).objectValue
        #expect(json?["phase"]?.stringValue == "force_stopping")
        #expect(json?["requested_at"]?.stringValue == "1970-01-12T13:46:40.000Z")
        #expect(json?["force_requested_at"] != nil)
    }

    @Test("agent_runner carries the stop, the context and the model; null when unset")
    func runnerInfoJSON() {
        let info = AgentRunnerInfo(
            state: .running, connected: true, turnState: "running",
            stop: AgentStopState(requestedAt: Date()), context: AgentContextUsage(usedTokens: 84_000, windowTokens: 1_000_000),
            model: "claude-opus-5-5")
        let o = info.json.objectValue
        #expect(o?["stop"]?.objectValue?["phase"]?.stringValue == "stopping")
        #expect(o?["context"] == .object(["used_tokens": .int(84_000), "window_tokens": .int(1_000_000)]))
        #expect(o?["model"]?.stringValue == "claude-opus-5-5")
        let idle = AgentRunnerInfo(state: .running, connected: true).json.objectValue
        #expect(idle?["stop"] == .null)
        #expect(idle?["context"] == .null)
    }

    // MARK: - Options

    static let catalog = AgentRuntimeCatalog(models: [
        AgentModelInfo(value: "opus", displayName: "Opus", supportedEffortLevels: ["low", "medium", "high", "max"],
                       supportsAutoMode: true, resolvedModel: "claude-opus-5-5"),
        AgentModelInfo(value: "haiku", displayName: "Haiku", supportedEffortLevels: [], supportsAutoMode: false),
    ], model: "opus", effort: "high", permissionMode: "default")

    @Test("An effort the model lacks, or Auto on a model without it, is refused")
    func optionRefusals() {
        let c = Self.catalog
        #expect(AgentComposerOptions.refusal(model: "opus", effort: "max", permissionMode: "auto", catalog: c) == nil)
        #expect(AgentComposerOptions.refusal(model: "opus", effort: "xhigh", permissionMode: nil, catalog: c)?
            .contains("doesn't support effort xhigh") == true)
        #expect(AgentComposerOptions.refusal(model: "haiku", effort: "low", permissionMode: nil, catalog: c)?
            .contains("takes no effort level") == true)
        #expect(AgentComposerOptions.refusal(model: "haiku", effort: nil, permissionMode: "auto", catalog: c)?
            .contains("doesn't support Auto") == true)
        #expect(AgentComposerOptions.refusal(model: "claude-opus-5-5", effort: "low", permissionMode: nil, catalog: c) == nil,
                "a resolved model id names its model")
        #expect(AgentComposerOptions.refusal(model: "unknown", effort: "xhigh", permissionMode: "auto", catalog: c) == nil,
                "an unknown model isn't checked")
    }
}

/// The composer's RPCs (crow#1631): `queue-*`, `get-/set-agent-options`, and
/// what `send` and `interrupt` do with the queue.
@Suite("SDK composer RPCs (crow#1631)")
@MainActor
struct AgentComposerRPCTests {
    struct Fixture {
        let base: AgentComposerTests.Fixture
        let handlers: [String: CommandRouter.Handler]
        var sdk: Session { base.sdk }
        var runtime: FakeAgentRuntime { base.runtime }
    }

    static func fixture() throws -> Fixture {
        let base = try AgentComposerTests.fixture()
        let store = JSONStore(directory: base.folder.appendingPathComponent("store", isDirectory: true))
        let service = SessionService(store: store, appState: base.appState)
        service.agentQueue = base.queue
        var handlers = makeEngineAgentComposerHandlers(
            appState: base.appState, store: store, queue: base.queue, runtime: base.runtime)
        handlers.merge(makeEngineAgentInputHandlers(
            inputRouter: base.base.router, queue: base.queue, mcpRateLimiter: MCPRateLimiter())) { a, _ in a }
        handlers.merge(makeEngineTerminalHandlers(
            appState: base.appState, store: store, sessionService: service, telemetryPort: nil, devRoot: "/dev",
            mcpRateLimiter: MCPRateLimiter(), inputRouter: base.base.router)) { a, _ in a }
        return Fixture(base: base, handlers: handlers)
    }

    private func call(_ f: Fixture, _ method: String, _ params: [String: JSONValue] = [:]) async throws
        -> [String: JSONValue]
    {
        var params = params
        params["session_id"] = params["session_id"] ?? .string(f.sdk.id.uuidString)
        return try await f.handlers[method]!(params)
    }

    private func expectError(
        _ f: Fixture, _ method: String, _ params: [String: JSONValue], containing needle: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await call(f, method, params)
            Issue.record("expected an error containing \"\(needle)\"", sourceLocation: sourceLocation)
        } catch {
            #expect(error.localizedDescription.contains(needle),
                    "\"\(error.localizedDescription)\" should contain \"\(needle)\"", sourceLocation: sourceLocation)
        }
    }

    static let id1 = "aaaaaaaa-0000-0000-0000-000000000001"
    static let id2 = "aaaaaaaa-0000-0000-0000-000000000002"

    @Test("send with mode queue goes to crowd's queue; queue-list shows it numbered")
    func sendQueues() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        let first = try await call(f, "send", [
            "text": .string("later"), "mode": .string("queue"), "command_id": .string(Self.id1),
        ])
        #expect(first["queued"] == .bool(true))
        #expect(first["queue_id"] == .string(Self.id1))
        #expect(first["position"] == .int(1))
        // The same command id again: still one entry.
        _ = try await call(f, "send", ["text": .string("later"), "mode": .string("queue"), "command_id": .string(Self.id1)])
        _ = try await call(f, "send", ["text": .string("after"), "mode": .string("queue"), "command_id": .string(Self.id2)])
        #expect(f.runtime.sent.isEmpty)

        let list = try await call(f, "queue-list")
        #expect(list["session_id"] == .string(f.sdk.id.uuidString))
        #expect(list["paused"] == .bool(false))
        #expect(list["pause_reason"] == .null)
        let entries = try #require(list["entries"]?.arrayValue).compactMap(\.objectValue)
        #expect(entries.map { $0["id"] } == [.string(Self.id1), .string(Self.id2)])
        #expect(entries.map { $0["position"] } == [.int(1), .int(2)])
        #expect(entries.map { $0["text"] } == [.string("later"), .string("after")])
        #expect(entries.first?["attachments"] == .array([]))
        #expect(entries.first?["queued_at"]?.stringValue != nil)
    }

    @Test("A steer carries its command id; a repeat is applied once")
    func steerCommandID() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        let params: [String: JSONValue] = ["text": .string("look here"), "raw": .bool(true), "command_id": .string(Self.id1)]
        let result = try await call(f, "send", params)
        _ = try await call(f, "send", params)
        #expect(result["mode"] == .string("steer"))
        #expect(f.runtime.sent.map(\.commandID) == [UUID(uuidString: Self.id1)!])
        await expectError(f, "send", ["text": .string("x"), "attachments": .array([.string("../x")])],
                          containing: "isn't a file in the session's artifact folder")
        await expectError(f, "send", ["text": .string("x"), "command_id": .string("nope")], containing: "command_id")
    }

    @Test("A turn that ends by itself while the Stop is on its way doesn't send the next message")
    func stopRacesCompletedTurn() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        _ = try await call(f, "send", ["text": .string("a"), "mode": .string("queue"), "command_id": .string(Self.id1)])
        _ = try await call(f, "send", ["text": .string("b"), "mode": .string("queue"), "command_id": .string(Self.id2)])
        let queue = f.base.queue
        let runtime = f.runtime
        f.runtime.onInterrupt = { session in
            // The turn completes before the runner gets the interrupt.
            runtime.attach(session, turn: "completed")
            await queue.turnEnded(sessionID: session, status: "completed")
        }
        let stop = try await call(f, "interrupt", ["command_id": .string("6F1D3C2A-9B8E-4C7D-A6F5-E4D3C2B1A098")])
        #expect(stop["outcome"] == .string("interrupt_requested"))
        #expect(f.runtime.sent.isEmpty, "nothing started after the Stop")
        let list = try await call(f, "queue-list")
        #expect(list["paused"] == .bool(true))
        #expect(list["entries"]?.arrayValue?.count == 2)
    }

    @Test("A Stop with nothing running or nothing queued leaves the queue as it was")
    func stopLeavesNoEmptyPause() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        _ = try await call(f, "interrupt", [:])
        #expect(try await call(f, "queue-list")["paused"] == .bool(false), "nothing queued: nothing paused")
        #expect(f.base.appState.sessions.first { $0.id == f.sdk.id }?.agentQueue == nil)

        // Idle: the Stop finds nothing to stop, and the queue is untouched.
        f.runtime.attach(f.sdk.id, turn: "idle")
        let idle = try await call(f, "interrupt", [:])
        #expect(idle["outcome"] == .string("idle"))
        _ = try await call(f, "send", ["text": .string("now"), "mode": .string("queue"), "command_id": .string(Self.id1)])
        #expect(f.runtime.sent.map(\.text) == ["now"], "goes at once")
    }

    @Test("interrupt holds the queue and passes its command id; queue-send-now lifts the hold")
    func interruptHolds() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        _ = try await call(f, "send", ["text": .string("next"), "mode": .string("queue"), "command_id": .string(Self.id1)])
        await expectError(f, "interrupt", ["command_id": .string("stop-1")], containing: "command_id")
        let stopID = "6F1D3C2A-9B8E-4C7D-A6F5-E4D3C2B1A098"
        let stop = try await call(f, "interrupt", ["command_id": .string(stopID)])
        #expect(stop["outcome"] == .string("interrupt_requested"))
        #expect(f.runtime.interruptIDs == [stopID.lowercased()])
        #expect(try await call(f, "queue-list")["paused"] == .bool(true))

        // The turn ends: still held.
        f.runtime.attach(f.sdk.id, turn: "interrupted")
        await f.base.queue.turnEnded(sessionID: f.sdk.id, status: "interrupted")
        #expect(f.runtime.sent.isEmpty)

        let sent = try await call(f, "queue-send-now")
        #expect(sent["sent"] == .bool(true))
        #expect(sent["sent_id"] == .string(Self.id1))
        #expect(sent["mode"] == .string("queue"))
        #expect(sent["paused"] == .bool(false))
        #expect(sent["entries"] == .array([]))
        #expect(try await call(f, "queue-send-now", ["id": .string(Self.id1)])["sent"] == .bool(false))
    }

    @Test("A Stop sent again under its id (Stop all) leaves the holds as later input left them")
    func repeatedStopChangesNothing() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        _ = try await call(f, "send", ["text": .string("next"), "mode": .string("queue"), "command_id": .string(Self.id1)])
        let stopID = "6F1D3C2A-9B8E-4C7D-A6F5-E4D3C2B1A098"
        _ = try await call(f, "interrupt", ["command_id": .string(stopID)])
        #expect(try await call(f, "queue-list")["paused"] == .bool(true))
        #expect(f.base.appState.agentStoppedAt[f.sdk.id] != nil)

        // Someone moves on: the queued message goes now, and the operator steers the new turn.
        _ = try await call(f, "queue-send-now")
        f.runtime.attach(f.sdk.id, turn: "running")
        _ = try await call(f, "send", ["text": .string("carry on"), "command_id": .string(Self.id2)])
        _ = try await call(f, "send", ["text": .string("then this"), "mode": .string("queue"),
                                       "command_id": .string("aaaaaaaa-0000-0000-0000-000000000003")])
        #expect(f.base.appState.agentStoppedAt[f.sdk.id] == nil)

        let again = try await call(f, "interrupt", ["command_id": .string(stopID)])
        #expect(again["outcome"] == .string("interrupt_requested"), "what the stop came to")
        #expect(f.runtime.interruptIDs == [stopID.lowercased()], "the runtime isn't asked again")
        #expect(try await call(f, "queue-list")["paused"] == .bool(false), "the queue isn't held again")
        #expect(f.base.appState.agentStoppedAt[f.sdk.id] == nil, "the turn running now isn't marked stopped")

        // A new Stop is a new id: it applies.
        _ = try await call(f, "interrupt", ["command_id": .string("7A1D3C2A-9B8E-4C7D-A6F5-E4D3C2B1A098")])
        #expect(f.runtime.interruptIDs.count == 2)
        #expect(try await call(f, "queue-list")["paused"] == .bool(true))
    }

    @Test("queue-remove returns the entry for the composer; a repeat says removed false")
    func queueRemove() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "running")
        _ = try await call(f, "send", ["text": .string("fix me"), "mode": .string("queue"), "command_id": .string(Self.id1)])
        let removed = try await call(f, "queue-remove", ["id": .string(Self.id1)])
        #expect(removed["removed"] == .bool(true))
        #expect(removed["entry"]?.objectValue?["text"] == .string("fix me"))
        #expect(try await call(f, "queue-remove", ["id": .string(Self.id1)])["removed"] == .bool(false))
        await expectError(f, "queue-remove", [:], containing: "id required")
        await expectError(f, "queue-list", ["session_id": .string(f.base.base.term.id.uuidString)],
                          containing: "runs its agent in a terminal")
    }

    @Test("warm-agent starts a parked session's agent, says whether it does, and sends and queues nothing")
    func warmAgent() async throws {
        let f = try Self.fixture()
        #expect(try await call(f, "warm-agent") == ["warming": .bool(false)], "not parked")
        f.base.appState.sessions[0].agentParkedAt = Date(timeIntervalSince1970: 1_000)
        f.base.appState.sessions[0].harnessConversationID = "conv-1"
        #expect(try await call(f, "warm-agent") == ["warming": .bool(true)])
        for _ in 0..<200 where f.runtime.warms.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.runtime.warms == [f.sdk.id])
        #expect(f.runtime.attempts.isEmpty && f.runtime.starts.isEmpty)
        #expect(f.base.queue.state(f.sdk.id).entries.isEmpty)
        #expect(try await call(f, "warm-agent", ["session_id": .string(f.base.base.term.id.uuidString)])
            == ["warming": .bool(false)])
        await expectError(f, "warm-agent", ["session_id": .string(UUID().uuidString)], containing: "not found")
        await expectError(f, "warm-agent", ["session_id": .string("x")], containing: "session_id")
    }

    @Test("set-agent-options validates against the model, applies through the runtime and keeps the mode it reports")
    func setOptions() async throws {
        let f = try Self.fixture()
        f.runtime.catalogValue = AgentComposerTests.catalog
        f.runtime.attach(f.sdk.id, turn: "running")
        await expectError(f, "set-agent-options", [:], containing: "at least one")
        await expectError(f, "set-agent-options", ["permission_mode": .string("plan")], containing: "Unknown permission_mode")
        await expectError(f, "set-agent-options", ["permission_mode": .string("bypassPermissions")],
                          containing: "Unknown permission_mode")
        await expectError(f, "set-agent-options", ["effort": .string("huge")], containing: "effort must be")
        await expectError(f, "set-agent-options", ["model": .string("haiku"), "effort": .string("low")],
                          containing: "takes no effort level")
        await expectError(f, "set-agent-options", ["model": .string("haiku"), "permission_mode": .string("auto")],
                          containing: "doesn't support Auto")
        await expectError(f, "set-agent-options", ["model": .string("gpt")], containing: "Unknown model gpt")
        #expect(f.runtime.options.isEmpty)

        f.runtime.optionsReceipt = AgentOptionsReceipt(applied: .afterTurn, permissionMode: "acceptEdits")
        let result = try await call(f, "set-agent-options", [
            "model": .string("opus"), "effort": .string("max"), "permission_mode": .string("acceptEdits"),
        ])
        #expect(f.runtime.options == [AgentRuntimeOptionsChange(permissionMode: "acceptEdits", model: "opus", effort: "max")])
        #expect(result["applied"] == .string("after_turn"))
        #expect(result["permission_mode"] == .string("acceptEdits"))
        #expect(result["checked"] == .bool(true))
        #expect(Set(result.keys) == ["session_id", "model", "effort", "permission_mode", "applied", "checked"])
    }

    @Test("ultracode is offered and set only on a running agent that reports it, and never kept")
    func ultracode() async throws {
        let f = try Self.fixture()
        var list = AgentComposerTests.catalog
        list.reportsDefaults = true
        f.runtime.catalogValue = list
        f.runtime.attach(f.sdk.id, turn: "idle")
        let on: [String: JSONValue] = ["ultracode": .bool(true)]
        #expect(try await call(f, "get-agent-options")["ultracode"] == .null)
        await expectError(f, "set-agent-options", on, containing: "can't change ultracode")
        await expectError(f, "set-agent-options", ["ultracode": .string("yes")], containing: "true or false")

        list.ultracode = false
        f.runtime.catalogValue = list
        #expect(try await call(f, "get-agent-options")["ultracode"] == .bool(false))
        let set = try await call(f, "set-agent-options", on)
        #expect(set["ultracode"] == .bool(true))
        #expect(f.runtime.options.last == AgentRuntimeOptionsChange(ultracode: true))
    }

    @Test("set-agent-options checks only against this session's own list; with none it saves and says so")
    func setOptionsUnchecked() async throws {
        let f = try Self.fixture()
        // After a crowd restart: no list read for this session, and its runner
        // isn't up. Another session's list is shown, never used to refuse.
        f.runtime.latestCatalogValue = AgentComposerTests.catalog
        let saved = try await call(f, "set-agent-options", ["model": .string("sonnet-x"), "effort": .string("max")])
        #expect(saved["checked"] == .bool(false))
        #expect(saved["warning"] == .string(agentOptionsUncheckedWarning(agent: .claudeCode)))
        #expect(saved["applied"] == .string("now"))
        // A mode other than Auto needs no list.
        let mode = try await call(f, "set-agent-options", ["permission_mode": .string("acceptEdits")])
        #expect(mode["checked"] == .bool(true))
        #expect(mode["warning"] == nil)
        // Auto depends on the model: unchecked too.
        #expect(try await call(f, "set-agent-options", ["permission_mode": .string("auto")])["checked"] == .bool(false))

        // The runner is up: its list is read, and checks the change.
        f.runtime.catalogValue = AgentComposerTests.catalog
        f.runtime.attach(f.sdk.id, turn: "idle")
        await expectError(f, "set-agent-options", ["model": .string("typo")], containing: "Unknown model typo")
        await expectError(f, "set-agent-options", ["model": .string("haiku"), "effort": .string("max")],
                          containing: "takes no effort level")
        #expect(try await call(f, "set-agent-options", ["model": .string("opus")])["checked"] == .bool(true))
        // Read once: kept as this session's own after the runner goes.
        f.runtime.catalogValue = nil
        f.runtime.attach(f.sdk.id, turn: "idle")
        await expectError(f, "set-agent-options", ["model": .string("typo")], containing: "Unknown model typo")
    }

    @Test("A new model keeps the session's effort only if it offers it; default puts the model or effort back")
    func effortFollowsModel() async throws {
        let f = try Self.fixture()
        f.runtime.catalogValue = AgentComposerTests.catalog
        f.runtime.attach(f.sdk.id, turn: "idle")
        // What the supervisor keeps on the session.
        let appState = f.base.appState
        f.runtime.onSetOptions = { id, change in
            await MainActor.run {
                guard let i = appState.sessions.firstIndex(where: { $0.id == id }) else { return }
                appState.sessions[i].chooseAgentOptions(model: change.model, effort: change.effort)
            }
        }
        _ = try await call(f, "set-agent-options", ["model": .string("opus"), "effort": .string("max")])
        // The same model again changes nothing.
        let same = try await call(f, "set-agent-options", ["model": .string("opus")])
        #expect(f.runtime.options.last == AgentRuntimeOptionsChange(model: "opus"))
        #expect(same["effort"] == .string("max"))
        #expect(same["note"] == nil)

        // Haiku takes no effort level: max goes back to the default, and the
        // answer says why. Nothing is left for the next start to reapply.
        let haiku = try await call(f, "set-agent-options", ["model": .string("haiku")])
        #expect(f.runtime.options.last == AgentRuntimeOptionsChange(model: "haiku", effort: ""))
        #expect(haiku["effort"] == .null)
        #expect(haiku["note"] == .string("Effort is back to the default: Haiku takes no effort level."))
        let shown = try await call(f, "get-agent-options")
        #expect(shown["effort"] == .null)
        #expect(shown["effort_default"] == .bool(true))
        #expect(shown["effort_levels"] == .array([]))
        #expect(shown["model_default"] == .bool(false))

        // `default` puts both back: the session keeps none.
        _ = try await call(f, "set-agent-options", ["model": .string("opus"), "effort": .string("high")])
        let reset = try await call(f, "set-agent-options", ["model": .string("default"), "effort": .string("default")])
        #expect(f.runtime.options.last == AgentRuntimeOptionsChange(model: "", effort: ""))
        #expect(reset["model"] == .null)
        #expect(reset["effort"] == .null)
        #expect(reset["note"] == nil)
        let after = try await call(f, "get-agent-options")
        #expect(after["model_default"] == .bool(true))
        #expect(after["effort_default"] == .bool(true))
        #expect(try await call(f, "set-agent-options", ["effort": .string("DEFAULT")])["effort"] == .null)
        await expectError(f, "set-agent-options", ["model": .string("")], containing: "non-empty")
        await expectError(f, "set-agent-options", ["effort": .string("none")], containing: "or default")

        // With no list, a new model can't be known to offer the effort: it
        // goes back to the default too.
        _ = try await call(f, "set-agent-options", ["model": .string("opus"), "effort": .string("high")])
        f.runtime.forgetCatalogs()
        f.runtime.catalogValue = nil
        let blind = try await call(f, "set-agent-options", ["model": .string("sonnet")])
        #expect(blind["checked"] == .bool(false))
        #expect(blind["effort"] == .null)
        #expect(blind["note"] == .string(
            "Effort is back to the default: the effort levels this model offers aren't known yet."))
    }

    /// crow#1872: a Codex model and effort left on a session handed to Claude
    /// Code are neither reported back nor used to judge the next change.
    @Test("After a handoff, set-agent-options neither reports nor weighs the other agent's model and effort")
    func setOptionsAfterHandoff() async throws {
        let f = try Self.fixture()
        var handed = Session(name: "handed", kind: .work, agentKind: .codex, agentRuntime: .sdk)
        handed.chooseAgentOptions(model: "gpt-5.5", effort: "minimal")
        _ = handed.applyAgentKind(.claudeCode)
        f.base.appState.sessions.append(handed)
        f.runtime.catalogValue = AgentComposerTests.catalog
        f.runtime.attach(handed.id, turn: "idle")
        // What the supervisor keeps on the session.
        let appState = f.base.appState
        f.runtime.onSetOptions = { id, change in
            await MainActor.run {
                guard change.model != nil || change.effort != nil,
                      let i = appState.sessions.firstIndex(where: { $0.id == id }) else { return }
                appState.sessions[i].chooseAgentOptions(model: change.model, effort: change.effort)
            }
        }
        let id = JSONValue.string(handed.id.uuidString)

        let mode = try await call(f, "set-agent-options", ["session_id": id, "permission_mode": .string("acceptEdits")])
        #expect(mode["model"] == .null)
        #expect(mode["effort"] == .null)
        // Opus doesn't offer minimal, but minimal was Codex's: nothing to reset.
        let opus = try await call(f, "set-agent-options", ["session_id": id, "model": .string("opus")])
        #expect(f.runtime.options.last == AgentRuntimeOptionsChange(model: "opus"))
        #expect(opus["model"] == .string("opus"))
        #expect(opus["effort"] == .null)
        #expect(opus["note"] == nil)
        let kept = try #require(appState.sessions.first { $0.id == handed.id })
        #expect(kept.agentOptionsAgentKind == .claudeCode)
        #expect(kept.agentEffort == nil, "Codex's effort is dropped once Claude Code's options are chosen")
    }

    @Test("Claude Code's default model is its `default` row when the list has one")
    func defaultRowChecks() async throws {
        let f = try Self.fixture()
        var catalog = AgentComposerTests.catalog
        catalog.models.insert(
            AgentModelInfo(value: "default", displayName: "Default (recommended)", supportedEffortLevels: ["low", "high"],
                           supportsAutoMode: false), at: 0)
        f.runtime.catalogValue = catalog
        f.runtime.attach(f.sdk.id, turn: "idle")
        if let i = f.base.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) {
            f.base.appState.sessions[i].agentModel = "opus"
            f.base.appState.sessions[i].agentEffort = "high"
        }
        // Back to the default, which offers high: high stays.
        let kept = try await call(f, "set-agent-options", ["model": .string("default")])
        #expect(f.runtime.options.last == AgentRuntimeOptionsChange(model: ""))
        #expect(kept["note"] == nil)
        await expectError(f, "set-agent-options", ["model": .string("default"), "effort": .string("max")],
                          containing: "doesn't support effort max")
        await expectError(f, "set-agent-options", ["model": .string("default"), "permission_mode": .string("auto")],
                          containing: "doesn't support Auto")
    }

    /// crow#1872: the list another session reported is shown only to sessions
    /// on the same agent, so a Codex session never offers Claude Code's
    /// models (and its unchecked change says Codex, not Claude Code).
    @Test("get-agent-options shows another session's list only to a session on the same agent")
    func cachedListFollowsTheAgent() async throws {
        let f = try Self.fixture()
        let codex = Session(name: "codex", kind: .work, agentKind: .codex, agentRuntime: .sdk)
        f.base.appState.sessions.append(codex)
        f.runtime.latestCatalogValue = AgentComposerTests.catalog
        let params: [String: JSONValue] = ["session_id": .string(codex.id.uuidString)]

        let none = try await call(f, "get-agent-options", params)
        #expect(none["catalog"] == .string("none"))
        #expect(none["models"] == .array([]))
        // The Claude Code session still gets it.
        #expect(try await call(f, "get-agent-options")["catalog"] == .string("cached"))

        let codexList = AgentRuntimeCatalog(models: [
            AgentModelInfo(value: "gpt-5.5", displayName: "GPT-5.5", supportedEffortLevels: ["low", "high"]),
        ])
        f.runtime.setLatestCatalog(codexList, agent: .codex)
        let cached = try await call(f, "get-agent-options", params)
        #expect(cached["catalog"] == .string("cached"))
        let values = (cached["models"]?.arrayValue ?? []).compactMap { $0.objectValue?["value"]?.stringValue }
        #expect(values == ["gpt-5.5"])

        let saved = try await call(f, "set-agent-options", params.merging(["model": .string("gpt-5.5")]) { a, _ in a })
        #expect(saved["checked"] == .bool(false))
        #expect(saved["warning"] == .string(agentOptionsUncheckedWarning(agent: .codex)))
        #expect(agentOptionsUncheckedWarning(agent: .codex).contains("this session's Codex isn't running"))
    }

    /// crow#2039: OpenCode's Auto is offered, and taken, only for a job or a
    /// Manager whose kind the operator lets run without asking. The auto
    /// permission settings and the model list have no say.
    @Test("An OpenCode session is offered and can set Auto only by the operator's own choice for its kind")
    func openCodeAuto() async throws {
        let f = try Self.fixture()
        let appState = f.base.appState
        appState.managerAutoPermissionMode = true
        func options(_ session: Session) async throws -> [String] {
            let shown = try await call(f, "get-agent-options", ["session_id": .string(session.id.uuidString)])
            #expect(shown["auto_per_model"] == .bool(false))
            return (shown["permission_modes"]?.arrayValue ?? []).compactMap { $0.objectValue?["value"]?.stringValue }
        }
        var sessions: [SessionKind: Session] = [:]
        for kind in [SessionKind.work, .review, .job, .manager] {
            let session = Session(name: "o", kind: kind, agentKind: .openCode, agentRuntime: .sdk)
            appState.sessions.append(session)
            f.runtime.attach(session.id, turn: "idle")
            sessions[kind] = session
        }
        for (chosen, settings) in [
            ([], SDKRuntimeSettings(enabled: true)),
            ([.job], SDKRuntimeSettings(enabled: true, openCodeJobsWithoutAsking: true)),
            ([.manager], SDKRuntimeSettings(enabled: true, openCodeManagersWithoutAsking: true)),
        ] as [([SessionKind], SDKRuntimeSettings)] {
            // As a config reload applies it.
            var config = AppConfig()
            config.sdkRuntime = settings
            appState.applyAgentConfig(config)
            for (kind, session) in sessions {
                let auto: [String: JSONValue] = [
                    "session_id": .string(session.id.uuidString), "permission_mode": .string("auto"),
                ]
                #expect(try await options(session).contains("auto") == chosen.contains(kind), "\(kind) \(chosen)")
                if chosen.contains(kind) {
                    _ = try await call(f, "set-agent-options", auto)
                    #expect(f.runtime.options.last?.permissionMode == "auto")
                } else {
                    let before = f.runtime.options.count
                    await expectError(f, "set-agent-options", auto, containing: "Unknown permission_mode")
                    #expect(f.runtime.options.count == before, "nothing reaches the runner")
                }
            }
        }
    }

    /// crow#1872 review: Codex's Auto is its own reviewer (ADR 0042), so a
    /// Codex session is offered Auto on every model and can set it, even when
    /// its model list doesn't say `supports_auto_mode`.
    @Test("A Codex session can set the Auto mode get-agent-options offers it, whatever the model")
    func codexAutoOfferedAndTaken() async throws {
        let f = try Self.fixture()
        let codex = Session(name: "codex", kind: .work, agentKind: .codex, agentRuntime: .sdk)
        f.base.appState.sessions.append(codex)
        f.runtime.catalogValue = AgentRuntimeCatalog(models: [
            AgentModelInfo(value: "gpt-5.5", displayName: "GPT-5.5", supportedEffortLevels: ["low", "high"]),
            AgentModelInfo(value: "gpt-5.5-mini", displayName: "GPT-5.5 mini", supportedEffortLevels: ["low"]),
        ], model: "gpt-5.5")
        f.runtime.attach(codex.id, turn: "idle")
        let id = JSONValue.string(codex.id.uuidString)

        let shown = try await call(f, "get-agent-options", ["session_id": id])
        #expect(shown["catalog"] == .string("live"))
        let modes = (shown["permission_modes"]?.arrayValue ?? []).compactMap { $0.objectValue?["value"]?.stringValue }
        #expect(modes == ["default", "acceptEdits", "auto"])
        #expect(shown["auto_per_model"] == .bool(false))

        let auto = try await call(f, "set-agent-options", ["session_id": id, "permission_mode": .string("auto")])
        #expect(auto["checked"] == .bool(true))
        #expect(f.runtime.options.last == AgentRuntimeOptionsChange(permissionMode: "auto"))
        _ = try await call(f, "set-agent-options", [
            "session_id": id, "model": .string("gpt-5.5-mini"), "permission_mode": .string("auto"),
        ])
        // The model still decides the effort.
        await expectError(f, "set-agent-options",
                          ["session_id": id, "model": .string("gpt-5.5-mini"), "effort": .string("high")],
                          containing: "doesn't support effort high")

        // With no list, Auto needs none to be checked.
        f.runtime.forgetCatalogs()
        f.runtime.catalogValue = nil
        let blind = try await call(f, "set-agent-options", ["session_id": id, "permission_mode": .string("auto")])
        #expect(blind["checked"] == .bool(true))
        #expect(blind["warning"] == nil)

        // Claude Code's Auto still follows the model.
        #expect(try await call(f, "get-agent-options")["auto_per_model"] == .bool(true))
    }

    @Test("get-agent-options: the effort list follows the model, and Auto shows only for a model that has it")
    func getOptions() async throws {
        let f = try Self.fixture()
        f.runtime.catalogValue = AgentComposerTests.catalog
        f.runtime.attach(f.sdk.id, turn: "idle")
        var opus = try await call(f, "get-agent-options")
        #expect(opus["catalog"] == .string("live"), "this session's own list, read from its runner")
        // No list of its own, and none to read: another session's is shown.
        f.runtime.forgetCatalogs()
        f.runtime.catalogValue = nil
        #expect(try await call(f, "get-agent-options")["catalog"] == .string("none"))
        #expect(try await call(f, "get-agent-options")["models"] == .array([]))
        f.runtime.latestCatalogValue = AgentComposerTests.catalog
        #expect(try await call(f, "get-agent-options")["catalog"] == .string("cached"))
        f.runtime.latestCatalogValue = nil
        f.runtime.catalogValue = AgentComposerTests.catalog
        #expect(opus["model"] == .string("opus"))
        #expect(opus["model_display_name"] == .string("Opus"))
        #expect(opus["effort_levels"] == .array([.string("low"), .string("medium"), .string("high"), .string("max")]))
        let modes = try #require(opus["permission_modes"]?.arrayValue).compactMap { $0.objectValue?["value"] }
        #expect(modes == [.string("default"), .string("acceptEdits"), .string("auto")])
        #expect(opus["context_window"] == .int(1_000_000))
        #expect(opus["models"]?.arrayValue?.count == 2)
        let labels = try #require(opus["permission_modes"]?.arrayValue).compactMap { $0.objectValue?["label"]?.stringValue }
        #expect(labels == ["Supervised", "Auto-accept edits", "Auto"])

        // Haiku: no effort levels, no Auto.
        if let i = f.base.appState.sessions.firstIndex(where: { $0.id == f.sdk.id }) {
            f.base.appState.sessions[i].agentModel = "haiku"
            f.base.appState.sessions[i].agentPermissionMode = "default"
        }
        opus = try await call(f, "get-agent-options")
        #expect(opus["effort_levels"] == .array([]))
        let haikuModes = try #require(opus["permission_modes"]?.arrayValue).compactMap { $0.objectValue?["value"] }
        #expect(haikuModes == [.string("default"), .string("acceptEdits")])
        #expect(opus["permission_mode"] == .string("default"))
    }
}

/// The model and effort in effect when the session chose none.
extension AgentComposerRPCTests {
    @Test("get-agent-options names the default model and effort in effect, read again each time")
    func defaultsInEffect() async throws {
        let f = try Self.fixture()
        f.runtime.attach(f.sdk.id, turn: "idle")
        var list = AgentRuntimeCatalog(models: [
            AgentModelInfo(value: "default", displayName: "Default (recommended)",
                           supportedEffortLevels: ["low", "high"], resolvedModel: "claude-opus-5-6"),
            AgentModelInfo(value: "sonnet", displayName: "Sonnet",
                           supportedEffortLevels: ["low"], resolvedModel: "claude-sonnet-5-6"),
        ], model: "claude-opus-5-6", effort: "high", reportsDefaults: true)
        f.runtime.catalogValue = list
        let opus = try await call(f, "get-agent-options")
        #expect(opus["model"] == .string("claude-opus-5-6"))
        #expect(opus["model_default"] == .bool(true))
        #expect(opus["effort"] == .string("high"))
        #expect(opus["effort_default"] == .bool(true))
        #expect(opus["effort_levels"] == .array([.string("low"), .string("high")]))

        // The settings name another model now.
        list.model = "claude-sonnet-5-6"
        list.effort = "low"
        f.runtime.catalogValue = list
        #expect(try await call(f, "get-agent-options")["model"] == .string("claude-sonnet-5-6"))

        // A change back to the default waits for the turn to end: unnamed,
        // but the pickers keep its effort levels and Auto, and a change is
        // checked against the same row.
        list.model = nil
        list.effort = nil
        list.models[0].supportsAutoMode = true
        f.runtime.catalogValue = list
        let unnamed = try await call(f, "get-agent-options")
        #expect(unnamed["model"] == .null)
        #expect(unnamed["model_default"] == .bool(true))
        #expect(unnamed["effort"] == .null)
        #expect(unnamed["effort_levels"] == .array([.string("low"), .string("high")]))
        let modes = try #require(unnamed["permission_modes"]?.arrayValue).compactMap { $0.objectValue?["value"] }
        #expect(modes == [.string("default"), .string("acceptEdits"), .string("auto")])
        await expectError(f, "set-agent-options", ["effort": .string("max")], containing: "doesn't support effort max")
        list.model = "claude-sonnet-5-6"
        list.effort = "low"
        f.runtime.catalogValue = list
        _ = try await call(f, "get-agent-options")

        // The runner can't say: what it said last.
        f.runtime.catalogValue = nil
        let kept = try await call(f, "get-agent-options")
        #expect(kept["model"] == .string("claude-sonnet-5-6"))
        #expect(kept["catalog"] == .string("live"))

        // A runner from an older bundle is read once.
        list.reportsDefaults = false
        f.runtime.catalogValue = list
        f.runtime.forgetCatalogs()
        _ = try await call(f, "get-agent-options")
        list.model = "claude-opus-5-6"
        f.runtime.catalogValue = list
        #expect(try await call(f, "get-agent-options")["model"] == .string("claude-sonnet-5-6"))
    }
}

/// `Session`'s composer fields decode tolerantly: absent or malformed reads
/// as unset (crow#1631).
@Suite("Session composer fields (crow#1631)")
struct SessionComposerFieldsTests {
    @Test("Absent fields decode as unset; malformed ones too; a bad queue entry drops that entry")
    func tolerantDecode() throws {
        let id = UUID()
        let base = """
        {"id":"\(id.uuidString)","name":"s","status":"active","kind":"work","createdAt":0,"updatedAt":0
        """
        let plain = try JSONDecoder().decode(Session.self, from: Data((base + "}").utf8))
        #expect(plain.agentModel == nil)
        #expect(plain.agentEffort == nil)
        #expect(plain.agentQueue == nil)

        let bad = try JSONDecoder().decode(Session.self, from: Data((base + #","agentModel":7,"agentEffort":[1],"agentQueue":"x"}"#).utf8))
        #expect(bad.agentModel == nil)
        #expect(bad.agentEffort == nil)
        #expect(bad.agentQueue == nil)

        let entryID = UUID()
        let queue = """
        ,"agentModel":"opus","agentEffort":"high","agentQueue":{"paused":true,"entries":[
          {"id":"\(entryID.uuidString)","text":"hi"},{"text":"no id"}]}}
        """
        let good = try JSONDecoder().decode(Session.self, from: Data((base + queue).utf8))
        #expect(good.agentModel == "opus")
        #expect(good.agentEffort == "high")
        #expect(good.agentQueue?.paused == true)
        #expect(good.agentQueue?.entries.map(\.text) == ["hi"])
        #expect(good.agentQueue?.entries.first?.commandID == entryID)
        #expect(good.agentQueue?.entries.first?.attachments == [])

        // Round trip.
        let again = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(good))
        #expect(again.agentQueue == good.agentQueue)
        #expect(again.agentModel == "opus")
    }
}

/// crow#1872: a Codex SDK session's options are checked against Codex's own
/// levels and modes, not Claude Code's.
@Suite("Composer options per harness (crow#1872)")
struct AgentComposerHarnessTests {
    @Test("set-agent-options takes Codex's effort levels for a Codex session, and Claude Code's for Claude's")
    func effortPerHarness() throws {
        #expect(try parseAgentOptionsChange(["effort": .string("minimal")], agent: .codex).effort == "minimal")
        #expect(try parseAgentOptionsChange(["effort": .string("none")], agent: .codex).effort == "none")
        #expect(throws: RPCError.self) { try parseAgentOptionsChange(["effort": .string("max")], agent: .codex) }
        #expect(throws: RPCError.self) { try parseAgentOptionsChange(["effort": .string("minimal")], agent: .claudeCode) }
        #expect(try parseAgentOptionsChange(["effort": .string("max")], agent: .claudeCode).effort == "max")
        // `default` goes back to the harness's default, either way.
        #expect(try parseAgentOptionsChange(["effort": .string("default")], agent: .codex).effort == "")
        // Every picker mode is Codex's too (ADR 0042, decision 4); an agent
        // the runtime doesn't run has none.
        #expect(AgentComposerOptions.pickerModes(for: .codex) == AgentComposerOptions.pickerModes)
        #expect(try parseAgentOptionsChange(["permission_mode": .string("auto")], agent: .codex).permissionMode == "auto")
        #expect(AgentComposerOptions.pickerModes(for: .cursor).isEmpty)
        #expect(throws: RPCError.self) {
            try parseAgentOptionsChange(["permission_mode": .string("acceptEdits")], agent: .cursor)
        }
    }

    @Test("Auto depends on the model for Claude Code, not for Codex; effort does for both")
    func autoRefusalPerHarness() {
        let list = AgentRuntimeCatalog(models: [
            AgentModelInfo(value: "m", displayName: "M", supportedEffortLevels: ["low"], supportsAutoMode: false),
        ])
        #expect(AgentComposerOptions.autoModePerModel(for: .claudeCode))
        #expect(!AgentComposerOptions.autoModePerModel(for: .codex))
        #expect(AgentComposerOptions.refusal(model: "m", effort: nil, permissionMode: "auto", catalog: list,
                                             agent: .claudeCode) == "M doesn't support Auto mode. Use default or acceptEdits.")
        #expect(AgentComposerOptions.refusal(model: "m", effort: nil, permissionMode: "auto", catalog: list,
                                             agent: .codex) == nil)
        #expect(AgentComposerOptions.refusal(model: "m", effort: "high", permissionMode: "auto", catalog: list,
                                             agent: .codex)?.contains("doesn't support effort high") == true)
    }

    @Test("get-agent-options offers a Codex session Codex's levels and Auto, with no model list")
    func codexOptionsJSON() {
        var session = Session(name: "c", kind: .work, agentKind: .codex, agentRuntime: .sdk)
        session.chooseAgentOptions(model: nil, effort: "minimal")
        let json = agentOptionsJSON(
            session: session, info: AgentRunnerInfo(state: .running, connected: true), catalog: nil,
            source: "none", coderAuto: false)
        #expect(json["effort"] == .string("minimal"))
        #expect(json["effort_levels"] == .array(AgentComposerOptions.codexEffortLevels.map { .string($0) }))
        let modes = (json["permission_modes"]?.arrayValue ?? []).compactMap { $0.objectValue?["value"]?.stringValue }
        #expect(modes == AgentComposerOptions.pickerModes)
        #expect(json["permission_mode"] == .string("plan"))

        // A Claude Code session with no list yet: no levels, and no Auto.
        let claude = Session(name: "w", kind: .work, agentKind: .claudeCode, agentRuntime: .sdk)
        let claudeJSON = agentOptionsJSON(
            session: claude, info: AgentRunnerInfo(state: .running, connected: true), catalog: nil,
            source: "none", coderAuto: false)
        #expect(claudeJSON["effort_levels"] == .array([]))
        let claudeModes = (claudeJSON["permission_modes"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["value"]?.stringValue
        }
        #expect(!claudeModes.contains("auto"))

        // Handed to Claude Code, the session shows Claude Code's defaults,
        // not the Codex effort and model it had (crow#1872 review).
        session.chooseAgentOptions(model: "gpt-5.5", effort: nil)
        session.applyAgentKind(.claudeCode)
        let handedOff = agentOptionsJSON(
            session: session, info: AgentRunnerInfo(state: .running, connected: true), catalog: nil,
            source: "none", coderAuto: false)
        #expect(handedOff["model"] == .null && handedOff["effort"] == .null)
        #expect(handedOff["model_default"] == .bool(true) && handedOff["effort_default"] == .bool(true))
        #expect(AgentMessageQueue.optionsField(for: session) == .object([
            "model": .null, "effort": .null, "permission_mode": .null,
        ]))
    }
}
