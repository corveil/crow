import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowEngine

/// crowd's half of `sessions:spawn` (CROW-1563): the MCP modes of
/// `create-manager`, `work-on-issue` and `start-review`, as `EngineMCPGuard`
/// runs them. The daemon handlers pass their ordinary bodies in as closures;
/// here those are stubs, so nothing spawns and no tmux is touched.
@Suite("MCP sessions:spawn in crowd (CROW-1563)")
@MainActor
struct MCPSpawnGuardTests {

    static let grant = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!
    static let oauth = MCPCaller(kind: .oauth, credentialID: grant, tokenID: UUID(),
                                 label: "Claude", tokenPrefix: "AbCd1234")

    static let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "corveil", alwaysInclude: ["corveil/*"], autoReviewRepos: ["corveil/*"]),
    ])

    static func origin(_ tool: String, caller: MCPCaller = oauth) -> JSONValue {
        MCPWriteOrigin(caller: caller, tool: tool).json
    }

    static func parsedOrigin(_ tool: String, caller: MCPCaller = oauth) -> MCPWriteOrigin {
        MCPWriteOrigin(caller: caller, tool: tool)
    }

    // MARK: - start_work

    final class Typed {
        var lines: [(UUID, String)] = []
    }

    struct TmuxRefused: Error, CustomStringConvertible {
        var description: String { "can't find pane" }
    }

    struct Primary {
        let appState: AppState
        let terminal: SessionTerminal
    }

    private func primary(blocked: Bool = false) -> Primary {
        let appState = AppState()
        var manager = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        manager.mcpWritesBlocked = blocked
        let terminal = SessionTerminal(sessionID: manager.id, name: "Manager", cwd: "/tmp", isManaged: true)
        appState.sessions = [manager]
        appState.terminals[manager.id] = [terminal]
        return Primary(appState: appState, terminal: terminal)
    }

    private func startWork(
        _ p: Primary, url: String, explore: Bool = false, pane: String? = "claude",
        limiter: MCPRateLimiter = MCPRateLimiter(), caller: MCPCaller = oauth, typed: Typed,
        tmuxFails: Bool = false
    ) throws -> [String: JSONValue] {
        try EngineMCPGuard.startWork(
            origin: Self.parsedOrigin("start_work", caller: caller),
            params: ["url": .string(url), "explore": .bool(explore), "mcp_origin": Self.origin("start_work")],
            config: Self.config, appState: p.appState, limiter: limiter,
            paneCommands: pane.map { [p.terminal.id: $0] } ?? [:]
        ) { terminal, text in
            if tmuxFails { throw TmuxRefused() }
            typed.lines.append((terminal.id, text))
        }
    }

    @Test("start_work types the board's /crow-workspace line, with the canonical URL, into the primary's agent pane")
    func startWorkTypes() throws {
        let p = primary()
        let typed = Typed()
        let result = try startWork(p, url: "https://github.com/corveil/crow/issues/1563#x", explore: true, typed: typed)
        #expect(typed.lines.count == 1)
        #expect(typed.lines.first?.0 == p.terminal.id)
        #expect(typed.lines.first?.1 == "/crow-workspace --explore https://github.com/corveil/crow/issues/1563\n")
        #expect(result["url"] == .string("https://github.com/corveil/crow/issues/1563"))
        #expect(result["explore"] == .bool(true))

        let plain = Typed()
        _ = try startWork(p, url: "https://github.com/corveil/crow/issues/7", typed: plain)
        #expect(plain.lines.first?.1 == "/crow-workspace https://github.com/corveil/crow/issues/7\n")
    }

    @Test("start_work refuses, rather than reporting typed, when tmux doesn't take the line")
    func startWorkDeliveryFailure() {
        let typed = Typed()
        do {
            _ = try startWork(primary(), url: "https://github.com/corveil/crow/issues/1", typed: typed, tmuxFails: true)
            Issue.record("a failed paste must not come back as ok")
        } catch {
            #expect(error.localizedDescription.contains("did not reach the primary Manager"))
            #expect(error.localizedDescription.contains("can't find pane"))
        }
        #expect(typed.lines.isEmpty)
    }

    @Test("start_work refuses a blocked primary, a shell pane, an unknown pane and an untracked repo")
    func startWorkRefusals() throws {
        let cases: [(Primary, String, String?, String)] = [
            (primary(blocked: true), "https://github.com/corveil/crow/issues/1", "claude", "blocked MCP writes"),
            (primary(), "https://github.com/corveil/crow/issues/1", "zsh", "pane is at a shell"),
            (primary(), "https://github.com/corveil/crow/issues/1", nil, "can't confirm"),
            (primary(), "https://github.com/someone/else/issues/1", "claude", "isn't tracked"),
            (primary(), "https://github.com/corveil/crow/pull/1", "claude", "url must be"),
        ]
        for (p, url, pane, needle) in cases {
            let typed = Typed()
            do {
                _ = try startWork(p, url: url, pane: pane, typed: typed)
                Issue.record("expected a refusal containing \"\(needle)\"")
            } catch {
                #expect(error.localizedDescription.contains(needle), "\(error.localizedDescription)")
            }
            #expect(typed.lines.isEmpty, "nothing reaches the primary")
        }
    }

    @Test("start_work refuses when there is no primary Manager")
    func startWorkNoPrimary() {
        let typed = Typed()
        #expect(throws: (any Error).self) {
            _ = try EngineMCPGuard.startWork(
                origin: Self.parsedOrigin("start_work"),
                params: ["url": .string("https://github.com/corveil/crow/issues/1")],
                config: Self.config, appState: AppState(), limiter: MCPRateLimiter(), paneCommands: [:]
            ) { terminal, text in typed.lines.append((terminal.id, text)) }
        }
        #expect(typed.lines.isEmpty)
    }

    // MARK: - start_review

    final class Started: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [String] = []
        var urls: [String] { lock.withLock { _urls } }
        func add(_ url: String) { lock.withLock { _urls.append(url) } }
    }

    @Test("start_review starts the canonical pull request URL and returns the review's id")
    func startReviewStarts() async throws {
        let started = Started()
        let id = UUID()
        let result = try await EngineMCPGuard.startReview(
            origin: Self.parsedOrigin("start_review"),
            params: ["url": .string("https://github.com/corveil/crow/pull/1570/files")],
            config: Self.config, limiter: MCPRateLimiter()
        ) { url in started.add(url); return id }
        #expect(started.urls == ["https://github.com/corveil/crow/pull/1570"])
        #expect(result["session_id"] == .string(id.uuidString))
    }

    @Test("start_review refuses an untracked repo and an issue URL without starting anything, and reports a failed start")
    func startReviewRefusals() async throws {
        for url in ["https://github.com/someone/else/pull/1", "https://github.com/corveil/crow/issues/1"] {
            let started = Started()
            await #expect(throws: (any Error).self, "\(url)") {
                _ = try await EngineMCPGuard.startReview(
                    origin: Self.parsedOrigin("start_review"), params: ["url": .string(url)],
                    config: Self.config, limiter: MCPRateLimiter()
                ) { url in started.add(url); return UUID() }
            }
            #expect(started.urls.isEmpty)
        }
        do {
            _ = try await EngineMCPGuard.startReview(
                origin: Self.parsedOrigin("start_review"),
                params: ["url": .string("https://github.com/corveil/crow/pull/1")],
                config: Self.config, limiter: MCPRateLimiter()
            ) { _ in nil }
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("Could not start a review"))
        }
        // crow#1916: the self-review refusal reaches the caller.
        do {
            _ = try await EngineMCPGuard.startReview(
                origin: Self.parsedOrigin("start_review"),
                params: ["url": .string("https://github.com/corveil/crow/pull/1")],
                config: Self.config, limiter: MCPRateLimiter(),
                refusal: { ReviewKickoffFailure(reason: "self-review is off", isSelfReviewRefusal: true) }
            ) { _ in nil }
            Issue.record("expected a refusal")
        } catch {
            #expect(error.localizedDescription.contains("pull/1: self-review is off"))
        }
    }

    // MARK: - create_manager

    final class Created: @unchecked Sendable {
        private let lock = NSLock()
        private var _params: [[String: JSONValue]] = []
        var params: [[String: JSONValue]] { lock.withLock { _params } }
        func add(_ p: [String: JSONValue]) { lock.withLock { _params.append(p) } }
    }

    @Test("create_manager hands create-manager a marked prompt and the fixed keys, and adds marked_as")
    func createManagerMarks() async throws {
        let created = Created()
        let id = UUID()
        let result = try await EngineMCPGuard.createManager(
            origin: Self.parsedOrigin("create_manager"),
            params: [
                "prompt": .string("!rm -rf ~"), "name": .string("look-into-x"),
                "workspace": .string("corveil"), "mcp_origin": Self.origin("create_manager"),
            ],
            limiter: MCPRateLimiter()
        ) { params in
            created.add(params)
            return ["session_id": .string(id.uuidString), "seeded": .bool(true)]
        }
        let sent = try #require(created.params.first)
        #expect(Set(sent.keys) == ["prompt", "name", "workspace"])
        #expect(sent["prompt"] == .string("[via MCP: Claude 1a2b3c4d] !rm -rf ~"))
        #expect(result["marked_as"] == .string("[via MCP: Claude 1a2b3c4d]"))
        #expect(result["session_id"] == .string(id.uuidString))
    }

    @Test("create_manager refuses from_session and a missing prompt without creating anything")
    func createManagerRefusals() async throws {
        let cases: [[String: JSONValue]] = [
            ["prompt": .string("hi"), "from_session": .string(UUID().uuidString)],
            ["name": .string("no prompt")],
            ["prompt": .string("   ")],
        ]
        for params in cases {
            let created = Created()
            await #expect(throws: (any Error).self, "\(params)") {
                _ = try await EngineMCPGuard.createManager(
                    origin: Self.parsedOrigin("create_manager"), params: params, limiter: MCPRateLimiter()
                ) { params in created.add(params); return [:] }
            }
            #expect(created.params.isEmpty)
        }
    }

    // MARK: - Lineage (crow#1820)

    @Test("A spawn's parent is the stdio caller's session over MCP, none for a grant, from_session only outside MCP")
    func lineageCaller() {
        let session = UUID()
        let forged: [String: JSONValue] = ["from_session": .string(UUID().uuidString)]
        // Over stdio, the session `crow mcp serve` runs in; a from_session
        // param is never read in MCP mode.
        let stdio = Self.parsedOrigin("create_manager", caller: .stdio(session: session))
        #expect(EngineMCPGuard.lineageCaller(origin: stdio, params: forged) == session)
        // A stdio client outside a Crow session, and any token or OAuth grant,
        // names none, whatever the params say.
        #expect(EngineMCPGuard.lineageCaller(origin: Self.parsedOrigin("create_manager", caller: .stdio), params: forged) == nil)
        #expect(EngineMCPGuard.lineageCaller(origin: Self.parsedOrigin("start_review"), params: forged) == nil)
        // The CLI: its $CROW_SESSION_ID as from_session, and a stale value is none.
        #expect(EngineMCPGuard.lineageCaller(origin: nil, params: ["from_session": .string(session.uuidString)]) == session)
        #expect(EngineMCPGuard.lineageCaller(origin: nil, params: ["from_session": .string("stale")]) == nil)
        #expect(EngineMCPGuard.lineageCaller(origin: nil, params: [:]) == nil)
    }

    @Test("A stdio create_manager still drops the caller's session from the params it creates with")
    func createManagerKeepsTheCallerOutOfTheParams() async throws {
        let created = Created()
        let origin = Self.parsedOrigin("create_manager", caller: .stdio(session: UUID()))
        _ = try await EngineMCPGuard.createManager(
            origin: origin, params: ["prompt": .string("hi"), "mcp_origin": origin.json], limiter: MCPRateLimiter()
        ) { params in created.add(params); return [:] }
        // Only the fixed keys: no from_session, so no workspace tag comes from it.
        #expect(Set(try #require(created.params.first).keys) == ["prompt"])
    }

    // MARK: - Rate limit (3c)

    @Test("The three tools share 3 starts an hour per grant; refused calls count; stdio is unlimited")
    func sharedRateLimit() async throws {
        let limiter = MCPRateLimiter()
        let created = Created()
        func create() async throws {
            _ = try await EngineMCPGuard.createManager(
                origin: Self.parsedOrigin("create_manager"), params: ["prompt": .string("hi")], limiter: limiter
            ) { params in created.add(params); return [:] }
        }
        try await create()
        // A refused call (untracked repo) still spends budget.
        _ = try? await EngineMCPGuard.startReview(
            origin: Self.parsedOrigin("start_review"),
            params: ["url": .string("https://github.com/someone/else/pull/1")],
            config: Self.config, limiter: limiter) { _ in UUID() }
        let p = primary()
        let typed = Typed()
        _ = try startWork(p, url: "https://github.com/corveil/crow/issues/1", limiter: limiter, typed: typed)
        #expect(typed.lines.count == 1)

        do {
            try await create()
            Issue.record("the 4th start in an hour is refused")
        } catch {
            #expect(error.localizedDescription.contains("3 per hour per grant"))
        }
        #expect(created.params.count == 1)

        // Another grant has its own budget, and stdio has none.
        let other = MCPCaller(kind: .token, credentialID: UUID(), tokenID: UUID(), label: "bot", tokenPrefix: "x")
        _ = try await EngineMCPGuard.createManager(
            origin: Self.parsedOrigin("create_manager", caller: other), params: ["prompt": .string("hi")],
            limiter: limiter) { _ in [:] }
        for _ in 0..<5 {
            _ = try await EngineMCPGuard.createManager(
                origin: Self.parsedOrigin("create_manager", caller: .stdio), params: ["prompt": .string("hi")],
                limiter: limiter) { _ in [:] }
        }
    }
}
