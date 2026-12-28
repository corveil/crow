import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1875 review round 3: a review kickoff picks its runtime from this
/// host's check. Before crowd's first check has answered, a Codex review that
/// the default puts on the SDK waits for that check. Otherwise "not checked
/// yet" would read as "can't start here", and the review would get a terminal
/// in place of the SDK its default names, which only a `set-runtime` by hand
/// would change (crow#1874).
///
/// Driven through `startReviewSession` with a scripted `gh`. A review is
/// already open on the PR's head, so the kickoff reuses it and nothing clones.
@Suite("Review kickoff and crowd's first host check (crow#1875)")
@MainActor
struct ReviewKickoffHostCheckTests {
    nonisolated static let prURL = "https://github.com/acme/app/pull/9"
    nonisolated static let head = "abc123"

    final class GH: ShellRunner, @unchecked Sendable {
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            if args.starts(with: ["gh", "pr", "view"]) {
                return #"{"title":"t","number":9,"headRefName":"b","headRefOid":"\#(ReviewKickoffHostCheckTests.head)","baseRefName":"main","author":{"login":"hubot"}}"#
            }
            if args.starts(with: ["gh", "api"]) { return "crow-viewer:octocat\n" }
            Issue.record("unexpected call: \(args)")
            return ""
        }
    }

    final class Checks: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func bump() { lock.withLock { n += 1 } }
    }

    struct Fixture {
        let service: SessionService
        let live: UUID
        let root: String
        let checks: Checks
        func cleanUp() { try? FileManager.default.removeItem(atPath: root) }
    }

    /// A host check whose Node, Claude Code, Codex and runner all pass.
    static func codexHost() -> AgentRuntimeStatus {
        let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
        return AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: ["claude", "codex"]),
            node: ok, claude: ok, codex: AgentRuntimeComponentStatus(found: true, version: "0.171.0", ok: true))
    }

    /// The review agent is `agent` and the review default `reviewDefault`.
    /// The session service has no answer from a host check yet; asking runs
    /// crowd's first one, counted in `checks`.
    func fixture(agent: AgentKind, reviewDefault: AgentRuntime) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1875-kickoff-\(UUID().uuidString)").path
        try ConfigStore.saveConfig(
            AppConfig(
                workspaces: [WorkspaceInfo(name: "Acme")],
                sdkRuntime: SDKRuntimeSettings(enabled: true, byKind: ["review": reviewDefault])),
            devRoot: root)
        let appState = AppState()
        appState.agentsByKind = [SessionKind.review.rawValue: agent]
        let review = Session(name: "review-app-9", kind: .review, agentKind: agent, lastReviewedHeadSha: Self.head)
        appState.sessions = [review]
        appState.links[review.id] = [SessionLink(sessionID: review.id, label: "PR #9", url: Self.prURL, linkType: .pr)]
        let store = JSONStore(directory: URL(fileURLWithPath: root).appendingPathComponent("store"))
        let service = SessionService(
            store: store, appState: appState, providerManager: ProviderManager(shellRunner: GH()))
        service.review.devRootProvider = { root }
        let checks = Checks()
        let ready = Self.codexHost()
        service.sdkHostCheck = { checks.bump(); return ready }
        return Fixture(service: service, live: review.id, root: root, checks: checks)
    }

    @Test func aCodexReviewTheDefaultPutsOnTheSDKWaitsForTheFirstCheck() async throws {
        let f = try fixture(agent: .codex, reviewDefault: .sdk)
        defer { f.cleanUp() }
        #expect(try await f.service.startReviewSession(prURL: Self.prURL).get() == f.live)
        #expect(f.checks.count == 1)
        // The answer it waited for puts the review on the SDK.
        let host = await f.service.sdkHost(forDefault: .sdk, agent: .codex)
        #expect(try ReviewSessionController.reviewRuntime(
            requested: nil, agent: .codex, settings: SDKRuntimeSettings(enabled: true, byKind: ["review": .sdk]),
            host: host) == .sdk)
    }

    @Test(arguments: [(AgentKind.claudeCode, AgentRuntime.sdk), (.codex, .terminal)])
    func aKickoffTheCheckDecidesNothingForNeverWaits(agent: AgentKind, reviewDefault: AgentRuntime) async throws {
        let f = try fixture(agent: agent, reviewDefault: reviewDefault)
        defer { f.cleanUp() }
        #expect(try await f.service.startReviewSession(prURL: Self.prURL).get() == f.live)
        #expect(f.checks.count == 0)
    }

    /// crow#1988: an agent asked for that can't run is refused, not swapped for
    /// the configured one.
    @Test func anUnknownAgentIsRefused() async throws {
        let f = try fixture(agent: .claudeCode, reviewDefault: .sdk)
        defer { f.cleanUp() }
        let result = await f.service.startReviewSession(
            prURL: Self.prURL, choice: AgentStartChoice(agent: AgentKind(rawValue: "cluade-code")))
        guard case .failure(let failure) = result else { Issue.record("started"); return }
        #expect(failure.reason.contains("cluade-code isn't an agent this can start"))
    }

    /// An explicit `--runtime terminal` never waits, whatever the default.
    @Test func anExplicitTerminalNeverWaits() async throws {
        let f = try fixture(agent: .codex, reviewDefault: .sdk)
        defer { f.cleanUp() }
        #expect(try await f.service.startReviewSession(prURL: Self.prURL, runtime: .terminal).get() == f.live)
        #expect(f.checks.count == 0)
    }
}
