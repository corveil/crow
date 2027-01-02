import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowDaemon
@testable import CrowEngine

/// crow#1928: a restarted crowd holds no reviews and no PR status until its
/// first board poll, and must not push that as "every review is done and
/// nothing is stuck". Runs the real handlers over a tracker whose polls are
/// applied by hand.
@Suite("Fleet snapshot across a crowd restart (crow#1928)")
@MainActor
struct FleetSnapshotAfterRestartTests {
    static let prURL = "https://github.com/acme/api/pull/40"
    static let reviewURL = "https://github.com/acme/api/pull/41"

    let appState = AppState()
    let session = Session(name: "api-12-fix", status: .active, kind: .work)
    let tracker: IssueTracker
    let router: CommandRouter

    init() {
        let store = JSONStore.temporary()
        appState.sessions = [session]
        appState.links[session.id] = [
            SessionLink(sessionID: session.id, label: "PR #40", url: Self.prURL, linkType: .pr),
        ]
        tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: store)
        router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: FileManager.default.temporaryDirectory.appendingPathComponent("fleet-\(UUID().uuidString)").path,
            cockpit: nil, tracker: tracker)
    }

    /// What a poll read. `prQueryFailed` is a poll whose PR query errored.
    func poll(checks: String = "FAILURE", reviews: [ReviewRequest] = [], prQueryFailed: Bool = false) {
        let pr = PRRecord(
            number: 40, url: Self.prURL, state: "OPEN", isDraft: false, repoNameWithOwner: "acme/api",
            checksState: checks)
        tracker.applyFetchedBoard(
            BoardPoller.BoardPollFetch(
                issues: [], doneCount: 0,
                ghResult: BoardPoller.ConsolidatedGitHubResponse(
                    openIssues: [], closedIssues: [], closedTotalCount: 0,
                    viewerPRs: prQueryFailed ? [] : [pr], reviewRequests: reviews, reviewedPRs: [],
                    viewerLogin: "me", rateLimit: nil, prDataAvailable: !prQueryFailed),
                githubEvents: [], staleFetch: .init(prs: [], complete: !prQueryFailed)),
            config: AppConfig())
    }

    /// The body the next push would send, and its one session.
    func push() async throws -> (body: [String: JSONValue], session: [String: JSONValue]) {
        let router = self.router
        let source = try await FleetSnapshot.read { method, params in
            let response = await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
            if let error = response.error { throw FleetPushService.ReadError(message: error.message) }
            return response.result ?? [:]
        }
        let body = FleetSnapshot.build(
            source,
            scope: .init(workspaces: ["Acme"], sessionWorkspaces: [session.id.uuidString: "Acme"],
                         reviewWorkspaces: ["acme/api": "Acme"]),
            now: Date())
        return (body, try #require(body["sessions"]?.arrayValue?.first?.objectValue))
    }

    @Test func reviewsAndStuckReasonsWaitForTheFirstPoll() async throws {
        let before = try await push()
        #expect(before.body["reviews"] == nil)
        #expect(before.session["stuck_reasons"] == nil)
        #expect(before.session["pr_url"] == .string(Self.prURL))

        // A poll that couldn't read the PRs knows no more than that.
        poll(prQueryFailed: true)
        let failed = try await push()
        #expect(failed.body["reviews"] == nil)
        #expect(failed.session["stuck_reasons"] == nil)

        poll(reviews: [ReviewRequest(
            id: "github:acme/api#41", prNumber: 41, title: "Review me", url: Self.reviewURL, repo: "acme/api",
            author: "alice", headBranch: "feature", baseBranch: "main")])
        let after = try await push()
        #expect(after.body["reviews"]?.arrayValue?.compactMap { $0.objectValue?["url"]?.stringValue } == [Self.reviewURL])
        #expect(after.session["stuck_reasons"] == .array([.string("checks_failing")]))

        // Once read, empty lists are an answer, and a later failed poll keeps them.
        poll(checks: "SUCCESS")
        poll(prQueryFailed: true)
        let healthy = try await push()
        #expect(healthy.body["reviews"] == .array([]))
        #expect(healthy.session["stuck_reasons"] == .array([]))
    }
}
