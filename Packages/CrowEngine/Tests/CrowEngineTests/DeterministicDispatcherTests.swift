import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowEngine

/// Deterministic dispatch (crow#1804): ``DeterministicDispatcher`` and the
/// MCP `start_work` path that hands it the URL. `start-work` itself is a stub
/// here, so nothing runs `setup.sh` and nothing touches tmux (ADR 0012).
@Suite("Deterministic dispatch (crow#1804)")
struct DeterministicDispatcherTests {

    /// What the stubbed IO saw.
    actor Recorder {
        var runs: [StartWorkRequest] = []
        var notes: [(key: String, title: String, body: String)] = []
        var running = 0
        var peak = 0

        func began(_ request: StartWorkRequest) {
            runs.append(request)
            running += 1
            peak = max(peak, running)
        }
        func ended() { running -= 1 }
        func note(_ key: String, _ title: String, _ body: String) { notes.append((key, title, body)) }
        /// The log closure is synchronous, so its lines are kept under a lock.
        nonisolated let log = Lines()
        var lines: [String] { log.all }
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ line: String) { lock.lock(); items.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// A gate the stubbed `start-work` waits on, so a test can hold runs open.
    actor Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    static let sessionID = UUID(uuidString: "0D15EA5E-0000-0000-0000-000000001804")!

    static func ok(_ url: String) -> [String: JSONValue] {
        [
            "status": .string("ok"), "session_id": .string(sessionID.uuidString),
            "terminal_id": .string(UUID().uuidString), "runtime": .string("terminal"),
            "worktree_path": .string("/dev/corveil/crow-1804-route-url"), "branch": .string("feature/crow-1804-route-url"),
            "retries": .array([]),
        ]
    }

    static func failed(step: String, message: String) -> [String: JSONValue] {
        [
            "status": .string("error"), "step": .string(step), "message": .string(message),
            "partial": .object([:]), "retries": .array([]),
        ]
    }

    func dispatcher(
        _ recorder: Recorder, gate: Gate? = nil, max: Int = DeterministicDispatcher.defaultMaxConcurrent,
        sessionName: String? = "crow-1804-route-url",
        result: @escaping @Sendable (StartWorkRequest) -> [String: JSONValue] = { ok($0.url) }
    ) -> DeterministicDispatcher {
        DeterministicDispatcher(io: .init(
            run: { request in
                await recorder.began(request)
                await gate?.wait()
                await recorder.ended()
                return result(request)
            },
            sessionName: { _ in sessionName },
            notify: { key, title, body in await recorder.note(key, title, body) },
            log: { line in recorder.log.append(line) }
        ), maxConcurrent: max)
    }

    // MARK: - The dispatcher

    @Test("a success runs start-work once, logs one line and notifies with the session's name")
    func success() async throws {
        let recorder = Recorder()
        let d = dispatcher(recorder)
        let request = DispatchRequest(
            url: "https://github.com/corveil/crow/issues/1804", explore: false, unattended: true,
            origin: .auto, label: "#1804: Route URL dispatch")
        let outcome = try #require(await d.dispatch(request))
        #expect(outcome.ok)
        #expect(outcome.sessionID == Self.sessionID)
        #expect(outcome.sessionName == "crow-1804-route-url")

        let runs = await recorder.runs
        #expect(runs == [StartWorkRequest(url: request.url, explore: false, unattended: true)])
        let notes = await recorder.notes
        #expect(notes.count == 1)
        #expect(notes.first?.key == request.url)
        #expect(notes.first?.title == "Workspace created — crow-1804-route-url")
        #expect(notes.first?.body == "#1804: Route URL dispatch")

        let lines = await recorder.lines
        #expect(lines == ["dispatch crow:auto \(request.url): ok \(Self.sessionID.uuidString) (crow-1804-route-url)"])
    }

    @Test("what setup.sh couldn't do, such as assigning the ticket, is in the notification and the log line")
    func successWithAWarning() async throws {
        let recorder = Recorder()
        let d = dispatcher(recorder) { request in
            var result = Self.ok(request.url)
            result["warnings"] = .array([.string("auto-assign failed (log: /l)")])
            return result
        }
        let url = "https://github.com/corveil/crow/issues/7"
        let outcome = try #require(await d.dispatch(DispatchRequest(url: url, origin: .board, label: "#7: X")))
        #expect(outcome.ok)
        #expect(await recorder.notes.first?.body == "#7: X. Warning: auto-assign failed (log: /l)")
        #expect(await recorder.lines.first?.hasSuffix(" warning: auto-assign failed (log: /l)") == true)
    }

    @Test("an exploration says so in its notification and log line, and falls back to the URL for the body")
    func explore() async throws {
        let recorder = Recorder()
        let d = dispatcher(recorder)
        let url = "https://github.com/corveil/crow/issues/7"
        _ = await d.dispatch(DispatchRequest(url: url, explore: true, origin: .board))
        let note = try #require(await recorder.notes.first)
        #expect(note.title == "Exploration created — crow-1804-route-url")
        #expect(note.body == url)
        #expect(await recorder.lines.first?.hasPrefix("dispatch board explore \(url): ok ") == true)
        #expect(await recorder.runs.first?.explore == true)
        #expect(await recorder.runs.first?.unattended == false)
    }

    @Test("with no name in appState yet, the notification names the worktree folder")
    func nameFallsBackToWorktree() async throws {
        let recorder = Recorder()
        let d = dispatcher(recorder, sessionName: nil)
        let outcome = try #require(await d.dispatch(DispatchRequest(url: "https://github.com/o/r/issues/1", origin: .scratch)))
        #expect(outcome.sessionName == "crow-1804-route-url")
        #expect(await recorder.notes.first?.title == "Workspace created — crow-1804-route-url")
    }

    @Test("a failure logs its step and message on one line and notifies, keyed on the URL when no Manager opened")
    func failure() async throws {
        let recorder = Recorder()
        let d = dispatcher(recorder) { _ in
            Self.failed(step: "resolve_workspace", message: "No workspace claims o/r\nand none holds a clone")
        }
        let outcome = try #require(await d.dispatch(DispatchRequest(url: "https://github.com/o/r/issues/2", origin: .mcp)))
        #expect(!outcome.ok)
        #expect(outcome.sessionName == nil)
        // This IO reads no config, so no fallback Manager (crow#1806) can be tagged.
        #expect(outcome.fallbackManager == nil)
        let notes = await recorder.notes
        #expect(notes.count == 1)
        #expect(notes.first?.key == "https://github.com/o/r/issues/2")
        #expect(notes.first?.title == "Workspace setup failed")
        let lines = await recorder.lines
        #expect(lines == ["dispatch mcp https://github.com/o/r/issues/2: error resolve_workspace: No workspace claims o/r and none holds a clone"
            + " → no fallback Manager: Crow's config could not be read"])
    }

    @Test("start answers at once, one ack per request, and runs the work in the background")
    func startIsBackground() async {
        let recorder = Recorder()
        let gate = Gate()
        let d = dispatcher(recorder, gate: gate)
        let urls = ["https://github.com/o/r/issues/1", "https://github.com/o/r/issues/2"]
        let acks = await d.start(urls.map { DispatchRequest(url: $0, origin: .board) })
        #expect(acks == [.dispatched, .dispatched])
        // Nothing has been notified: the runs are held at the gate.
        #expect(await recorder.notes.isEmpty)
        await gate.release()
        await d.waitUntilIdle()
        #expect(await recorder.notes.count == 2)
        #expect(Set(await recorder.runs.map(\.url)) == Set(urls))
        #expect(await d.inFlightURLs.isEmpty)
    }

    @Test("a URL already being set up is not started again, in one batch or across calls")
    func dedupe() async {
        let recorder = Recorder()
        let gate = Gate()
        let d = dispatcher(recorder, gate: gate)
        let url = "https://github.com/o/r/issues/3"
        let first = await d.start([
            DispatchRequest(url: url, origin: .board),
            DispatchRequest(url: url + "/", origin: .board),
        ])
        #expect(first == [.dispatched, .alreadyDispatching])
        #expect(await d.start([DispatchRequest(url: " \(url) ", origin: .auto)]) == [.alreadyDispatching])
        #expect(await d.dispatch(DispatchRequest(url: url, origin: .mcp)) == nil)
        await gate.release()
        await d.waitUntilIdle()
        #expect(await recorder.runs.count == 1)
        // Once it's done, the same URL can be dispatched again.
        #expect(await d.start([DispatchRequest(url: url, origin: .board)]) == [.dispatched])
        await d.waitUntilIdle()
        #expect(await recorder.runs.count == 2)
    }

    @Test("a batch runs in parallel up to the cap, never past it")
    func concurrencyCap() async {
        let recorder = Recorder()
        let gate = Gate()
        let d = dispatcher(recorder, gate: gate, max: 2)
        let urls = (1...5).map { "https://github.com/o/r/issues/\($0)" }
        _ = await d.start(urls.map { DispatchRequest(url: $0, origin: .board) })
        // Let the first runs reach the gate.
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(await recorder.running == 2)
        await gate.release()
        await d.waitUntilIdle()
        #expect(await recorder.runs.count == 5)
        #expect(await recorder.peak == 2)
        #expect(await recorder.notes.count == 5)
    }

    @Test("the in-flight key ignores surrounding whitespace and trailing slashes")
    func key() {
        #expect(DeterministicDispatcher.key(" https://github.com/o/r/issues/1/ ") == "https://github.com/o/r/issues/1")
        #expect(DeterministicDispatcher.key("https://github.com/o/r/issues/1") == "https://github.com/o/r/issues/1")
    }

    @Test("every origin has the name the dispatch log uses")
    func origins() {
        #expect(DispatchOrigin.allCases.map(\.rawValue) == ["board", "scratch", "mcp", "crow:auto", "crow:explore"])
    }

    // MARK: - MCP start_work

    static let grant = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000001804")!
    static let caller = MCPCaller(kind: .oauth, credentialID: grant, tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")
    static let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "corveil", alwaysInclude: ["corveil/*"], autoReviewRepos: ["corveil/*"]),
    ])

    /// What `startWorkDispatched` handed the dispatcher.
    final class Dispatched: @unchecked Sendable {
        var calls: [(String, Bool)] = []
    }

    @MainActor
    func startWork(
        url: String, explore: Bool = false, appState: AppState = AppState(),
        limiter: MCPRateLimiter = MCPRateLimiter(), ack: DispatchAck = .dispatched, into seen: Dispatched
    ) async throws -> [String: JSONValue] {
        let origin = MCPWriteOrigin(caller: Self.caller, tool: "start_work")
        return try await EngineMCPGuard.startWorkDispatched(
            origin: origin,
            params: ["url": .string(url), "explore": .bool(explore), "mcp_origin": origin.json],
            config: Self.config, appState: appState, limiter: limiter
        ) { url, explore in
            seen.calls.append((url, explore))
            return ack
        }
    }

    @Test("MCP start_work hands the canonical URL to the dispatcher, with no primary needed and nothing typed")
    @MainActor
    func mcpDispatches() async throws {
        let seen = Dispatched()
        // An empty AppState: no primary, no terminal. Nothing can be typed.
        let result = try await startWork(
            url: "https://github.com/corveil/crow/issues/1804#issuecomment-1", explore: true, into: seen)
        #expect(seen.calls.count == 1)
        #expect(seen.calls.first?.0 == "https://github.com/corveil/crow/issues/1804")
        #expect(seen.calls.first?.1 == true)
        #expect(result["status"] == .string("dispatched"))
        #expect(result["route"] == .string("start-work"))
        #expect(result["url"] == .string("https://github.com/corveil/crow/issues/1804"))

        let again = try await startWork(url: "https://github.com/corveil/crow/issues/1804", ack: .alreadyDispatching, into: seen)
        #expect(again["status"] == .string("already_dispatching"))
    }

    @Test("MCP start_work keeps its refusals: an untracked repo, a PR URL and a blocked primary")
    @MainActor
    func mcpRefusals() async {
        let blocked = AppState()
        var manager = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        manager.mcpWritesBlocked = true
        blocked.sessions = [manager]
        let cases: [(String, AppState, String)] = [
            ("https://github.com/someone/else/issues/1", AppState(), "isn't tracked"),
            ("https://github.com/corveil/crow/pull/1", AppState(), "url must be"),
            ("https://github.com/corveil/crow/issues/1", blocked, "blocked MCP writes"),
        ]
        for (url, appState, needle) in cases {
            let seen = Dispatched()
            do {
                _ = try await startWork(url: url, appState: appState, into: seen)
                Issue.record("expected a refusal containing \"\(needle)\"")
            } catch {
                #expect(error.localizedDescription.contains(needle), "\(error.localizedDescription)")
            }
            #expect(seen.calls.isEmpty, "nothing is dispatched")
        }
    }

    @Test("MCP start_work still counts against the spawn budget, refused calls included")
    @MainActor
    func mcpRateLimit() async {
        let limiter = MCPRateLimiter()
        let seen = Dispatched()
        var refused = 0
        for n in 1...4 {
            do {
                _ = try await startWork(url: "https://github.com/corveil/crow/issues/\(n)", limiter: limiter, into: seen)
            } catch {
                refused += 1
            }
        }
        #expect(seen.calls.count == 3)
        #expect(refused == 1)
    }
}
