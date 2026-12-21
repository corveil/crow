import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// crowd's half of `spawn_child` (crow#1823): `EngineMCPGuard.spawnChild`
/// with a stub in place of the spawn, so nothing is created.
@Suite("MCP spawn_child in crowd (crow#1823)")
@MainActor
struct MCPSpawnChildGuardTests {
    static let grant = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!
    static let oauth = MCPCaller(
        kind: .oauth, credentialID: grant, tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")
    static func config(flag: Bool = true) -> AppConfig {
        var config = AppConfig(workspaces: [WorkspaceInfo(name: "corveil", alwaysInclude: ["corveil/*"])])
        if flag {
            config.experiments[ExperimentSpec.threadsChildren.key] = ExperimentState(
                enabled: true, startedAt: Date(), expiresAt: Date().addingTimeInterval(7 * 86_400))
        }
        return config
    }

    final class Spawned {
        var requests: [ChildSpawnRequest] = []
    }

    private func run(
        _ params: [String: JSONValue], caller: MCPCaller = oauth, appState: AppState = AppState(),
        limiter: MCPRateLimiter = MCPRateLimiter(), flag: Bool = true, spawned: Spawned
    ) async throws -> [String: JSONValue] {
        try await EngineMCPGuard.spawnChild(
            origin: MCPWriteOrigin(caller: caller, tool: "spawn_child"), params: params,
            config: Self.config(flag: flag),
            appState: appState, limiter: limiter
        ) { request in
            spawned.requests.append(request)
            return ["session_id": .string(UUID().uuidString)]
        }
    }

    @Test func theTaskIsMarkedWithTheCaller() async throws {
        let spawned = Spawned()
        let result = try await run(["task": .string("Bump the SDK"), "repo": .string("crow")], spawned: spawned)
        let request = try #require(spawned.requests.first)
        guard case .task(let repo, let text) = request.work else { Issue.record("not a task"); return }
        #expect(repo == "crow")
        #expect(text == MCPRemoteMarker.mark("Bump the SDK", caller: Self.oauth))
        #expect(text.hasPrefix("[via MCP: "))
        #expect(request.parentSessionID == nil, "a token caller isn't a session")
        #expect(result["marked_as"] != nil)
    }

    @Test func aStdioCallerInASessionIsTheParent() async throws {
        let session = Session(name: "crow-1823")
        let appState = AppState()
        appState.sessions = [session]
        let spawned = Spawned()
        _ = try await run(
            ["task": .string("x"), "repo": .string("crow")], caller: .stdio(session: session.id), appState: appState,
            spawned: spawned)
        #expect(spawned.requests.first?.parentSessionID == session.id)
    }

    @Test func aPRURLIsRebuiltAndMustBeTracked() async throws {
        let spawned = Spawned()
        _ = try await run(["pr_url": .string("https://github.com/corveil/crow/pull/1870/files")], spawned: spawned)
        #expect(spawned.requests.first?.work == .pr(url: "https://github.com/corveil/crow/pull/1870"))

        await #expect(throws: (any Error).self) {
            _ = try await run(["pr_url": .string("https://github.com/elsewhere/repo/pull/1")], spawned: spawned)
        }
        #expect(spawned.requests.count == 1)
    }

    @Test func aParentThatBlocksMCPWritesIsRefused() async throws {
        var parent = Session(name: "guarded")
        parent.mcpWritesBlocked = true
        let appState = AppState()
        appState.sessions = [parent]
        let spawned = Spawned()
        await #expect(throws: EngineMCPGuard.Refusal.self) {
            _ = try await run(
                ["task": .string("x"), "repo": .string("crow"), "parent_session_id": .string(parent.id.uuidString)],
                appState: appState, spawned: spawned)
        }
        #expect(spawned.requests.isEmpty)
    }

    @Test func theBudgetIsSharedWithTheOtherSpawnTools() async throws {
        let limiter = MCPRateLimiter()
        let spawned = Spawned()
        for _ in 0..<3 {
            _ = try await run(["task": .string("x"), "repo": .string("crow")], limiter: limiter, spawned: spawned)
        }
        await #expect(throws: (any Error).self) {
            _ = try await run(["task": .string("x"), "repo": .string("crow")], limiter: limiter, spawned: spawned)
        }
        #expect(spawned.requests.count == 3)
    }

    /// The trial flag is checked before the budget: calls the trial refuses
    /// spend none of the grant's 3 starts an hour.
    @Test func aCallWhileTheTrialIsOffIsRefusedWithoutSpendingTheBudget() async throws {
        let limiter = MCPRateLimiter()
        let spawned = Spawned()
        for _ in 0..<5 {
            do {
                _ = try await run(
                    ["task": .string("x"), "repo": .string("crow")], limiter: limiter, flag: false, spawned: spawned)
                Issue.record("a call while the trial is off went through")
            } catch let refusal as EngineMCPGuard.Refusal {
                #expect(refusal.message == ChildSpawnRefusal.flagOff.message)
            }
        }
        #expect(spawned.requests.isEmpty)
        for _ in 0..<3 {
            _ = try await run(["task": .string("x"), "repo": .string("crow")], limiter: limiter, spawned: spawned)
        }
        #expect(spawned.requests.count == 3, "the five refused calls left the whole budget")
    }
}
