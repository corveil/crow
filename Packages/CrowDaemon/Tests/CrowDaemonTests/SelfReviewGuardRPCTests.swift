import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowDaemon
@testable import CrowEngine

/// crow#1916 over RPC: `start-review`, `batch-start-review` and MCP
/// `start_review` start nothing for the viewer's own PR while self-review is
/// off, and a work, review or job session can't turn it on.
@Suite("Self-review guard over RPC (crow#1916)")
@MainActor
struct SelfReviewGuardRPCTests {
    nonisolated static let prURL = "https://github.com/acme/app/pull/9"

    /// `author` wrote every PR; the viewer is `octocat`.
    private struct PRHost: ShellRunner {
        var author = "octocat"
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            if args.starts(with: ["gh", "pr", "view"]) {
                return #"{"title":"t","number":9,"headRefName":"b","headRefOid":"abc","baseRefName":"main","author":{"login":"\#(author)"}}"#
            }
            if args.starts(with: ["gh", "api"]) { return "crow-viewer:octocat" }
            if args.starts(with: ["gh", "pr", "comment"]) { return "" }
            Issue.record("unexpected call: \(args)")
            return ""
        }
    }

    private func devRoot() throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crow-1916-\(UUID().uuidString)").path
        try ConfigStore.saveConfig(
            AppConfig(workspaces: [WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/app"])]), devRoot: root)
        return root
    }

    @Test func noKickoffPathStartsAReviewOfYourOwnPR() async throws {
        let root = try devRoot()
        let appState = AppState()
        let service = SessionService(
            store: JSONStore.temporary(), appState: appState,
            providerManager: ProviderManager(shellRunner: PRHost()))
        service.review.devRootProvider = { root }
        let serializer = ReviewKickoffSerializer()
        let handlers = makeBoardHandlers(
            appState: appState, tracker: nil, sessionService: service, reviewSerializer: serializer, devRoot: root)
        let origin = MCPWriteOrigin(caller: .stdio, tool: "start_review")
        for params in [
            ["url": .string(Self.prURL)],
            ["url": .string(Self.prURL), MCPWriteOrigin.paramKey: origin.json],
        ] as [[String: JSONValue]] {
            do {
                _ = try await handlers["start-review"]!(params)
                Issue.record("started a review")
            } catch {
                #expect(error.localizedDescription.contains("self-review is off for acme/app"))
            }
        }
        _ = try await handlers["batch-start-review"]!(["urls": .array([.string(Self.prURL)])])
        // The batch isn't awaited: chain behind it.
        _ = await serializer.enqueue(url: Self.prURL) { nil }.value
        #expect(appState.sessions.isEmpty)
    }

    /// The handler takes a work, review or job session's call as an agent's:
    /// a spent budget stops it, which never stops the operator.
    @Test func aSessionsStartReviewIsNotTheOperators() async throws {
        let root = try devRoot()
        try ConfigStore.saveConfig(
            AppConfig(workspaces: [WorkspaceInfo(
                name: "Acme", alwaysInclude: ["acme/app"], reviewRoundBudgetEnabled: true, reviewRoundBudget: 1)]),
            devRoot: root)
        let appState = AppState()
        let agents = [SessionKind.work, .review, .job].map { Session(name: "s", kind: $0) }
        appState.sessions = agents
        let service = SessionService(
            store: JSONStore.temporary(), appState: appState,
            providerManager: ProviderManager(shellRunner: PRHost(author: "hubot")))
        service.review.devRootProvider = { root }
        service.review.recordReviewRoundStarted(prURL: Self.prURL, round: 1)
        let handlers = makeBoardHandlers(
            appState: appState, tracker: nil, sessionService: service,
            reviewSerializer: ReviewKickoffSerializer(), devRoot: root)
        for agent in agents {
            do {
                _ = try await handlers["start-review"]!([
                    "url": .string(Self.prURL), "from_session": .string(agent.id.uuidString)])
                Issue.record("\(agent.kind) started a round as the operator")
            } catch {
                #expect(error.localizedDescription.contains("budget is spent"))
            }
        }
        #expect(appState.sessions.count == agents.count)
    }

    @Test func onlyTheOperatorAndAManagerChangeTheSelfReviewRepos() async throws {
        let root = try devRoot()
        let appState = AppState()
        let manager = Session(name: "Manager 2", kind: .manager)
        let agents = [SessionKind.work, .review, .job].map { Session(name: "s", kind: $0) }
        appState.sessions = agents + [manager]
        let handlers = makeWorkspaceHandlers(appState: appState, devRoot: root)
        func repos() -> [String]? { ConfigStore.loadConfig(devRoot: root)?.workspaces.first?.selfReviewRepos }
        let on: [String: JSONValue] = ["workspace": .string("Acme"), "self_review_repos": .array([.string("acme/app")])]
        let off: [String: JSONValue] = ["workspace": .string("Acme"), "clear_self_review_repos": .bool(true)]
        let add: [String: JSONValue] = ["name": .string("New"), "self_review_repos": .array([.string("acme/app")])]

        for agent in agents {
            for (method, params) in [("workspace-edit", on), ("workspace-edit", off), ("workspace-add", add)] {
                var sent = params
                sent["from_session"] = .string(agent.id.uuidString)
                do {
                    _ = try await handlers[method]!(sent)
                    Issue.record("\(agent.kind) changed it through \(method)")
                } catch {
                    #expect(error.localizedDescription.contains("the operator's choice"))
                }
            }
            // Any other field is still theirs to change.
            _ = try await handlers["workspace-edit"]!([
                "workspace": .string("Acme"), "custom_instructions": .string("x\(agent.kind.rawValue)"),
                "from_session": .string(agent.id.uuidString)])
        }
        #expect(repos() == [])
        #expect(ConfigStore.loadConfig(devRoot: root)?.workspaces.count == 1)

        var byManager = on
        byManager["from_session"] = .string(manager.id.uuidString)
        _ = try await handlers["workspace-edit"]!(byManager)
        #expect(repos() == ["acme/app"])
        _ = try await handlers["workspace-edit"]!(off)
        #expect(repos() == [])
    }
}
