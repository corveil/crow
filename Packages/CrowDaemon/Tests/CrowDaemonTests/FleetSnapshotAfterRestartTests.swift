import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowDaemon
@testable import CrowEngine

/// crow#1928: a restarted crowd holds no reviews, no PR status and no merge
/// verdict until it has worked them out again, and must not push that as
/// "every review is done and nothing is stuck". Runs the real handlers over a
/// tracker whose polls are applied by hand, and whose merge attempts wait
/// until the test lets them run.
@Suite("Fleet snapshot across a crowd restart (crow#1928)")
@MainActor
final class FleetSnapshotAfterRestartTests {
    static let prURL = "https://github.com/acme/api/pull/40"
    static let reviewURL = "https://github.com/acme/api/pull/41"

    /// The PR's commits carry no Crow-Session trailer, and nothing else works.
    struct NoTrailer: ShellRunner {
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            guard args.contains(where: { $0.hasSuffix("/pulls/40/commits") }) else {
                throw ShellRunnerError.nonZeroExit(exitCode: 1, output: "HTTP 502")
            }
            return #"[{"sha":"abc","commit":{"message":"Fix it"}}]"#
        }
    }

    let appState = AppState()
    let session: Session
    let tracker: IssueTracker
    let router: CommandRouter
    private var attempts: [@MainActor () async -> Void] = []

    init() {
        let store = JSONStore.temporary()
        session = Session(name: "api-12-fix", status: .active, kind: .work, provider: .github)
        appState.sessions = [session]
        appState.links[session.id] = [
            SessionLink(sessionID: session.id, label: "PR #40", url: Self.prURL, linkType: .pr),
        ]
        tracker = IssueTracker(
            appState: appState, providerManager: ProviderManager(shellRunner: NoTrailer()), store: store)
        router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: FileManager.default.temporaryDirectory.appendingPathComponent("fleet-\(UUID().uuidString)").path,
            cockpit: nil, tracker: tracker)
        tracker.mergeIO.spawn = { [unowned self] in attempts.append($0) }
    }

    /// Set the PR to Ship, with the auto-merge watcher on.
    func ship() {
        appState.sessions[0].mergeSetting = StoredMergeSetting(mode: .ship, source: .set)
        tracker.autoMergeWatcherEnabledProvider = { true }
    }

    func runAttempts() async {
        while !attempts.isEmpty { await attempts.removeFirst()() }
    }

    func pr(checks: String = "FAILURE", review: String = "", merge: String = "BLOCKED") -> PRRecord {
        PRRecord(
            number: 40, url: Self.prURL, state: "OPEN", mergeable: "MERGEABLE", mergeStateStatus: merge,
            reviewDecision: review, isDraft: false, headRefName: "fix", headRefOid: "abc", baseRefName: "main",
            repoNameWithOwner: "acme/api", labels: [LabelInfo(name: "crow:merge")], checksState: checks,
            reviewsFetched: true)
    }

    /// What a poll read. Nil is a poll whose PR query failed.
    func poll(_ pr: PRRecord?, reviews: [ReviewRequest] = []) {
        tracker.applyFetchedBoard(
            BoardPoller.BoardPollFetch(
                issues: [], doneCount: 0,
                ghResult: BoardPoller.ConsolidatedGitHubResponse(
                    openIssues: [], closedIssues: [], closedTotalCount: 0,
                    viewerPRs: pr.map { [$0] } ?? [], reviewRequests: reviews, reviewedPRs: [],
                    viewerLogin: "me", rateLimit: nil, prDataAvailable: pr != nil),
                githubEvents: [], staleFetch: .init(prs: [], complete: pr != nil)),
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

    /// The `stuck_reasons` the next push would send, nil when left out.
    func reasons() async throws -> [String]? {
        try await push().session["stuck_reasons"]?.arrayValue?.compactMap(\.stringValue)
    }

    @Test func reviewsAndStuckReasonsWaitForTheFirstPoll() async throws {
        let before = try await push()
        #expect(before.body["reviews"] == nil)
        #expect(before.session["stuck_reasons"] == nil)
        #expect(before.session["pr_url"] == .string(Self.prURL))

        // A poll that couldn't read the PRs knows no more than that.
        poll(nil)
        let failed = try await push()
        #expect(failed.body["reviews"] == nil)
        #expect(failed.session["stuck_reasons"] == nil)

        poll(pr(), reviews: [ReviewRequest(
            id: "github:acme/api#41", prNumber: 41, title: "Review me", url: Self.reviewURL, repo: "acme/api",
            author: "alice", headBranch: "feature", baseBranch: "main")])
        let after = try await push()
        #expect(after.body["reviews"]?.arrayValue?.compactMap { $0.objectValue?["url"]?.stringValue } == [Self.reviewURL])
        #expect(after.session["stuck_reasons"] == .array([.string("checks_failing")]))

        // Once read, empty lists are an answer, and a later failed poll keeps them.
        poll(pr(checks: "SUCCESS"))
        poll(nil)
        let healthy = try await push()
        #expect(healthy.body["reviews"] == .array([]))
        #expect(healthy.session["stuck_reasons"] == .array([]))
    }

    /// The first evaluation starts a branch update and gives no verdict.
    @Test func aPRReadButNotJudgedYetSendsNoFinalList() async throws {
        ship()
        poll(pr(checks: "SUCCESS", review: "APPROVED", merge: "BEHIND"))
        #expect(appState.prStatus[session.id] != nil)
        #expect(appState.autoMergeState[session.id] == nil)
        #expect(try await reasons() == nil)
        // The update ends in the verdict the old crowd had: no Crow trailer.
        await runAttempts()
        #expect(try await reasons() == ["auto_merge_stuck"])
    }

    /// None of these gets a merge verdict, ever, so waiting for one would hide
    /// the failing checks for good.
    @Test(arguments: ["draft", "conflict", "changes requested"])
    func aShipPRWithNoVerdictToShowIsJudged(_ why: String) async throws {
        ship()
        let record = PRRecord(
            number: 40, url: Self.prURL, state: "OPEN", mergeable: why == "conflict" ? "CONFLICTING" : "MERGEABLE",
            mergeStateStatus: "BLOCKED", reviewDecision: why == "changes requested" ? "CHANGES_REQUESTED" : "",
            isDraft: why == "draft", headRefName: "fix", headRefOid: "abc", baseRefName: "main",
            repoNameWithOwner: "acme/api", labels: [LabelInfo(name: "crow:merge")], checksState: "FAILURE",
            reviewsFetched: true)
        poll(record)
        #expect(try await reasons() == ["checks_failing"])
    }
}
