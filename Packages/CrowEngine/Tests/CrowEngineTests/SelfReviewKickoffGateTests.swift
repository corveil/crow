import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1916: a review of the `gh` viewer's own PR never starts unless a
/// workspace opts the repo into self-review, whoever asks.
///
/// Driven through `startReviewSession`, with a scripted `gh`. A kickoff the
/// gate lets through is seen reusing the live round already open on the PR's
/// head, so no test clones anything.
@Suite("Self-review gate on every review kickoff (crow#1916)")
@MainActor
struct SelfReviewKickoffGateTests {
    nonisolated static let prURL = "https://github.com/acme/app/pull/9"
    nonisolated static let head = "abc123"
    nonisolated static let origins: [ReviewKickoffOrigin] = [.operator, .agent, .mcp, .requested, .selfReview]

    final class GH: ShellRunner, @unchecked Sendable {
        let author: String?
        let viewer: String?
        private let lock = NSLock()
        private var recorded: [[String]] = []
        var calls: [[String]] { lock.withLock { recorded } }

        init(author: String?, viewer: String?) {
            self.author = author
            self.viewer = viewer
        }

        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            lock.withLock { recorded.append(args) }
            if args.starts(with: ["gh", "pr", "view"]) {
                let by = author.map { #","author":{"login":"\#($0)"}"# } ?? ""
                return #"{"title":"t","number":9,"headRefName":"b","headRefOid":"\#(SelfReviewKickoffGateTests.head)","baseRefName":"main"\#(by)}"#
            }
            if args.starts(with: ["gh", "api"]) {
                guard let viewer else { throw ShellRunnerError.nonZeroExit(exitCode: 1, output: "SECRET gh output") }
                return "a gh notice\ncrow-viewer:\(viewer)\n"
            }
            Issue.record("unexpected call: \(args)")
            return ""
        }
    }

    struct Fixture {
        let service: SessionService
        let appState: AppState
        let store: JSONStore
        let gh: GH
        let live: Session?

        @MainActor func start(_ origin: ReviewKickoffOrigin) async -> Result<UUID, ReviewKickoffFailure> {
            await service.startReviewSession(prURL: SelfReviewKickoffGateTests.prURL, origin: origin)
        }
    }

    /// With `live`, a review session is already open on the PR's head.
    func fixture(author: String?, viewer: String?, optedIn: Bool, live: Bool) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1916-\(UUID().uuidString)").path
        try ConfigStore.saveConfig(
            AppConfig(workspaces: [WorkspaceInfo(name: "Acme", selfReviewRepos: optedIn ? ["acme/*"] : ["other/*"])]),
            devRoot: root)
        let appState = AppState()
        var session: Session?
        if live {
            let review = Session(
                name: "review-app-9", kind: .review, agentKind: .claudeCode, lastReviewedHeadSha: Self.head)
            appState.sessions = [review]
            appState.links[review.id] = [
                SessionLink(sessionID: review.id, label: "PR #9", url: Self.prURL, linkType: .pr)]
            session = review
        }
        let gh = GH(author: author, viewer: viewer)
        let store = JSONStore(directory: URL(fileURLWithPath: root).appendingPathComponent("store"))
        let service = SessionService(
            store: store, appState: appState, providerManager: ProviderManager(shellRunner: gh))
        service.review.devRootProvider = { root }
        return Fixture(service: service, appState: appState, store: store, gh: gh, live: session)
    }

    private func expectRefused(_ f: Fixture, _ origin: ReviewKickoffOrigin, _ text: String) async {
        switch await f.start(origin) {
        case .success: Issue.record("\(origin) started a review")
        case .failure(let failure):
            #expect(failure.isSelfReviewRefusal)
            #expect(failure.reason.contains("self-review is off for acme/app"))
            #expect(failure.reason.contains(text))
            #expect(!failure.reason.contains("crow workspace"), "names no way round it")
            #expect(!failure.reason.contains("SECRET"))
        }
    }

    /// No session, no clone, no label, no round: nothing but the two reads.
    @Test(arguments: origins)
    func yourOwnPRInAnUnlistedRepoStartsNothing(origin: ReviewKickoffOrigin) async throws {
        let f = try fixture(author: "Octocat", viewer: "octocat", optedIn: false, live: false)
        await expectRefused(f, origin, "Octocat wrote this PR")
        #expect(f.appState.sessions.isEmpty)
        #expect(f.store.data.sessions.isEmpty)
        #expect(f.service.review.reviewRoundLedger(forPRURL: Self.prURL) == nil)
        #expect(f.gh.calls.count == 2)
    }

    /// A review left open from before is neither reused nor retired.
    @Test func aLiveRoundIsLeftAlone() async throws {
        let f = try fixture(author: "octocat", viewer: "octocat", optedIn: false, live: true)
        await expectRefused(f, .operator, "octocat wrote this PR")
        #expect(f.appState.sessions.map(\.id) == [f.live?.id])
        #expect(f.appState.sessions.first?.status == f.live?.status)
    }

    @Test(arguments: origins)
    func anOptedInRepoPassesWithoutAskingWhoYouAre(origin: ReviewKickoffOrigin) async throws {
        let f = try fixture(author: "octocat", viewer: "octocat", optedIn: true, live: true)
        #expect(try await f.start(origin).get() == f.live?.id)
        #expect(f.gh.calls.count == 1, "only the PR's metadata")
    }

    @Test(arguments: origins)
    func someoneElsesPRPasses(origin: ReviewKickoffOrigin) async throws {
        let f = try fixture(author: "hubot", viewer: "octocat", optedIn: false, live: true)
        #expect(try await f.start(origin).get() == f.live?.id)
    }

    @Test func anUnknownAuthorOrViewerIsRefusedOnlyWhenNotOptedIn() async throws {
        for (author, viewer, text) in [
            (nil, "octocat", "could not read who wrote this PR"),
            ("octocat", nil, "could not read which account gh is signed in as"),
            ("octocat", "", "could not read which account gh is signed in as"),
        ] as [(String?, String?, String)] {
            await expectRefused(
                try fixture(author: author, viewer: viewer, optedIn: false, live: true), .operator, text)
            let on = try fixture(author: author, viewer: viewer, optedIn: true, live: true)
            #expect(try await on.start(.operator).get() == on.live?.id)
        }
    }

    /// An agent's round leaves the growth baseline; the operator's moves it.
    @Test func anAgentsRoundLeavesTheGrowthBaseline() throws {
        let f = try fixture(author: "hubot", viewer: "octocat", optedIn: false, live: false)
        let review = f.service.review
        review.recordReviewRoundStarted(
            prURL: Self.prURL, round: 1, baseline: ReviewDiffBaseline(round: 1, lines: 120))
        let agent = review.reviewRoundArguments(
            prURL: Self.prURL, round: 2, budget: nil, diffLines: 400, origin: .agent)
        #expect(agent.growthStop)
        #expect(!agent.replacesBaseline)
        let byHand = review.reviewRoundArguments(
            prURL: Self.prURL, round: 2, budget: nil, diffLines: 400, origin: .operator)
        #expect(!byHand.growthStop)
        #expect(byHand.replacesBaseline)
    }
}
