import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// Records what the service writes. The rest of `CodeBackend` is unused.
private struct RecordingReviewBackend: CodeBackend, @unchecked Sendable {
    let provider: Provider = .github
    let cliName: String = "gh"
    let capabilities: Set<CodeCapability> = [.reviewInProgressLabel]
    var status = ReviewingStatus(headSHA: "head-1", running: nil)
    var candidates: [ReviewingLabel.Candidate] = []
    var writeError: Error?

    struct Write: Equatable {
        var url: String
        var head: String
        var inProgress: Bool
    }
    final class Log: @unchecked Sendable {
        var writes: [Write] = []
        var reads = 0
        var labelsRemoved: [String] = []
    }
    let log = Log()

    func linkedPR(repo: String, branch: String) async throws -> LinkedPR? { nil }
    func ensureMergeLabel(repo: String) async throws {}
    func listMonitoredPRs() async throws -> MonitoredPRListing {
        MonitoredPRListing(viewerPRs: [], reviewRequests: [], viewerLogin: "")
    }
    func prStates(refs: [PRRef], viewerLogin: String?) async throws -> [PRRef: PRRecord] { [:] }
    func fetchCrowAuthoredCommits(prURL: String, repoSlug: String, prNumber: Int) async throws -> [CommitInfo] { [] }
    func findRecentPRsForBranches(_ candidates: [BranchCandidate]) async throws -> [BranchPRMatch] { [] }
    func enableAutoMerge(prURL: String) async throws {}
    func updateBranch(prURL: String) async throws {}
    func fetchPRMetadata(prURL: String) async throws -> PRMetadata {
        PRMetadata(title: "", number: 0, headRefName: "", headRefOid: "", baseRefName: "")
    }

    func reviewingStatus(prURL: String) async throws -> ReviewingStatus {
        log.reads += 1
        return status
    }
    func setReviewingStatus(prURL: String, headSHA: String, machine: String, inProgress: Bool) async throws {
        log.writes.append(Write(url: prURL, head: headSHA, inProgress: inProgress))
        if let writeError { throw writeError }
    }
    func removeReviewingLabel(prURL: String) async throws {
        log.labelsRemoved.append(prURL)
        if let writeError { throw writeError }
    }
    func listOpenReviewingLabels() async throws -> ReviewingLabelListing {
        ReviewingLabelListing(viewerLogin: "ada", candidates: candidates)
    }
}

/// GitHub's side of `crow/reviewing`: one status per commit, whichever PRs have
/// that commit as their head. A re-read sees what the last write left.
private final class SharedHeads: CodeBackend, @unchecked Sendable {
    let provider: Provider = .github
    let cliName: String = "gh"
    let capabilities: Set<CodeCapability> = [.reviewInProgressLabel]
    /// PR URL to head commit.
    var heads: [String: String]
    private var statuses: [String: ReviewingLabel.Running] = [:]
    private(set) var writes: [String] = []

    init(_ heads: [String: String]) { self.heads = heads }

    func running(_ head: String) -> ReviewingLabel.Running? { statuses[head] }
    var polled: [ReviewingLabel.PolledPR] {
        heads.keys.sorted().map { .init(url: $0, headSHA: heads[$0]!, status: statuses[heads[$0]!]) }
    }

    func linkedPR(repo: String, branch: String) async throws -> LinkedPR? { nil }
    func ensureMergeLabel(repo: String) async throws {}
    func listMonitoredPRs() async throws -> MonitoredPRListing {
        MonitoredPRListing(viewerPRs: [], reviewRequests: [], viewerLogin: "")
    }
    func prStates(refs: [PRRef], viewerLogin: String?) async throws -> [PRRef: PRRecord] { [:] }
    func fetchCrowAuthoredCommits(prURL: String, repoSlug: String, prNumber: Int) async throws -> [CommitInfo] { [] }
    func findRecentPRsForBranches(_ candidates: [BranchCandidate]) async throws -> [BranchPRMatch] { [] }
    func enableAutoMerge(prURL: String) async throws {}
    func updateBranch(prURL: String) async throws {}
    func fetchPRMetadata(prURL: String) async throws -> PRMetadata {
        PRMetadata(title: "", number: 0, headRefName: "", headRefOid: "", baseRefName: "")
    }

    func reviewingStatus(prURL: String) async throws -> ReviewingStatus {
        guard let head = heads[prURL] else { throw ProviderError.commandFailed("HTTP 404") }
        return ReviewingStatus(headSHA: head, running: statuses[head])
    }
    func setReviewingStatus(prURL: String, headSHA: String, machine: String, inProgress: Bool) async throws {
        writes.append("\(inProgress ? "start" : "end") \(prURL.split(separator: "/").last!)")
        statuses[headSHA] = inProgress ? .init(reviewer: "ada", prURL: prURL, machine: machine) : nil
    }
}

@Suite("ReviewingLabelService", .serialized)
@MainActor
struct ReviewingLabelServiceTests {
    private typealias Write = RecordingReviewBackend.Write
    private let url = "https://github.com/acme/app/pull/9"

    /// A review of `url`, on this machine unless `machine` says otherwise.
    private func running(
        _ reviewer: String = "ada", on prURL: String? = nil, machine: String = ReviewingLabelService.thisMachine
    ) -> ReviewingLabel.Running {
        .init(reviewer: reviewer, prURL: prURL ?? url, machine: machine)
    }

    private func backend(_ running: ReviewingLabel.Running? = nil) -> RecordingReviewBackend {
        RecordingReviewBackend(status: ReviewingStatus(headSHA: "head-1", running: running))
    }

    // MARK: Start and end

    @Test func aReviewSetsTheStatusAtItsStartAndEndsItAfter() async {
        let start = backend()
        await ReviewingLabelService.markStarted(prURL: url, backend: start, enabled: true)
        #expect(start.log.writes == [Write(url: url, head: "head-1", inProgress: true)])

        let end = backend(running())
        await ReviewingLabelService.markEnded(prURL: url, backend: end, enabled: true)
        #expect(end.log.writes == [Write(url: url, head: "head-1", inProgress: false)])
    }

    @Test func aReviewEndsOnlyTheStatusItSet() async {
        let others = [
            nil, running("bob", machine: "m2"), running(machine: "m2"), running(on: "https://github.com/acme/app/pull/10"),
        ]
        for other in others {
            let backend = backend(other)
            await ReviewingLabelService.markEnded(prURL: url, backend: backend, enabled: true)
            #expect(backend.log.writes.isEmpty)
        }
    }

    @Test func aRoundInFlightKeepsTheStatus() async {
        let backend = backend(running())
        ReviewingLabelService.hold(url)
        defer { ReviewingLabelService.release(url) }
        await ReviewingLabelService.markEnded(prURL: url, backend: backend, enabled: true)
        #expect(backend.log.writes.isEmpty)
    }

    @Test func nothingHappensWhileTheToggleIsOff() async {
        var backend = backend(running())
        backend.candidates = [.init(url: url, latestActor: "ada")]
        await ReviewingLabelService.markStarted(prURL: url, backend: backend, enabled: false)
        await ReviewingLabelService.markEnded(prURL: url, backend: backend, enabled: false)
        await ReviewingLabelService.correct(
            polled: [.init(url: url, headSHA: "head-1", status: running())], livePRURLs: [],
            backend: backend, enabled: false)
        _ = await ReviewingLabelService.cleanUpLabels(livePRURLs: [], backend: backend, enabled: false)
        #expect(backend.log.writes.isEmpty && backend.log.labelsRemoved.isEmpty && backend.log.reads == 0)
    }

    // MARK: What the poll puts right

    @Test func aPushDuringAReviewGetsTheStatusOnTheNewHead() async {
        let backend = backend()
        await ReviewingLabelService.correct(
            polled: [.init(url: url, headSHA: "head-2", status: nil)], livePRURLs: [url],
            backend: backend, enabled: true)
        #expect(backend.log.writes == [Write(url: url, head: "head-2", inProgress: true)])
    }

    @Test func aStatusLeftByAReviewThatIsGoneIsEnded() async {
        let mine = backend(running())
        await ReviewingLabelService.correct(
            polled: [.init(url: url, headSHA: "head-1", status: running())], livePRURLs: [],
            backend: mine, enabled: true)
        #expect(mine.log.writes == [Write(url: url, head: "head-1", inProgress: false)])

        // Somebody else's review started after the poll read the PR.
        let taken = backend(running("bob", machine: "m2"))
        await ReviewingLabelService.correct(
            polled: [.init(url: url, headSHA: "head-1", status: running())], livePRURLs: [],
            backend: taken, enabled: true)
        #expect(taken.log.writes.isEmpty)
    }

    @Test func aPollWithNothingWrongMakesNoRequest() async {
        let backend = backend()
        await ReviewingLabelService.correct(
            polled: [
                .init(url: url, headSHA: "head-1", status: running()),
                .init(url: "https://github.com/acme/app/pull/10", headSHA: "head-2", status: running("bob", machine: "m2")),
                .init(url: "https://github.com/acme/app/pull/11", headSHA: "head-3", status: nil),
            ],
            livePRURLs: [url], backend: backend, enabled: true)
        #expect(backend.log.writes.isEmpty && backend.log.reads == 0)
    }

    /// Without write access the same call would fail on every poll, so one
    /// refusal is enough for that head. An outage is tried until it passes.
    @Test func aRefusedStatusIsTriedOncePerHeadAndAnOutageUntilItPasses() async {
        func tries(_ url: String, _ output: String) async -> [String] {
            var backend = backend()
            backend.writeError = ShellRunnerError.nonZeroExit(exitCode: 1, output: output)
            await ReviewingLabelService.markStarted(prURL: url, backend: backend, enabled: true)
            for head in ["head-1", "head-1", "head-1", "head-2", "head-2"] {
                await ReviewingLabelService.correct(
                    polled: [.init(url: url, headSHA: head, status: nil)], livePRURLs: [url],
                    backend: backend, enabled: true)
            }
            return backend.log.writes.map(\.head)
        }
        #expect(await tries("https://github.com/acme/read-only/pull/1", "gh: Not Found (HTTP 404)")
            == ["head-1", "head-2"])
        #expect(await tries("https://github.com/acme/app/pull/12", "gh: Server Error (HTTP 502)").count == 6)
    }

    /// Every list the poll read feeds the check, and closed PRs don't.
    @Test func thePollChecksTheViewersTheSessionsAndTheBoardsPRs() {
        let ada = running(), bob = running("bob")
        func record(_ n: Int, _ state: String = "OPEN", by running: ReviewingLabel.Running? = nil) -> PRRecord {
            PRRecord(number: n, url: "pr/\(n)", state: state, headRefOid: "h\(n)", reviewingStatus: running)
        }
        func row(_ n: Int, _ state: String = "OPEN", by running: ReviewingLabel.Running? = nil) -> ReviewRequest {
            ReviewRequest(
                id: "\(n)", prNumber: n, title: "", url: "pr/\(n)", repo: "", author: "", headBranch: "",
                baseBranch: "", headRefOid: "h\(n)", reviewingBy: "label", reviewingStatus: running, state: state)
        }
        let polled = IssueTracker.reviewingPolled(
            BoardPoller.ConsolidatedGitHubResponse(
                openIssues: [], closedIssues: [], closedTotalCount: 0, viewerPRs: [record(1, by: ada)],
                reviewRequests: [row(3)], reviewedPRs: [row(4, by: bob), row(5, "MERGED")], viewerLogin: "ada",
                rateLimit: nil),
            sessionPRs: [record(2), record(6, "MERGED")])
        #expect(polled == [
            .init(url: "pr/1", headSHA: "h1", status: ada), .init(url: "pr/2", headSHA: "h2", status: nil),
            .init(url: "pr/3", headSHA: "h3", status: nil), .init(url: "pr/4", headSHA: "h4", status: bob),
        ])
    }

    // MARK: Two Crows, or two PRs, on one head

    /// Six rounds of every daemon's poll, each against what the last left on
    /// GitHub. Returns the writes.
    private func poll(
        _ github: SharedHeads, _ daemons: [(machine: String, live: Set<String>)]
    ) async -> [String] {
        let before = github.writes.count
        for _ in 0..<6 {
            for daemon in daemons {
                await ReviewingLabelService.correct(
                    polled: github.polled, livePRURLs: daemon.live, machine: daemon.machine, backend: github,
                    enabled: true)
            }
        }
        return Array(github.writes[before...])
    }

    /// One account on two machines ("Send work to another machine").
    @Test func anotherMachinesReviewIsLeftRunning() async {
        let github = SharedHeads([url: "h"])
        await ReviewingLabelService.markStarted(prURL: url, machine: "m1", backend: github, enabled: true)
        #expect(await poll(github, [("m2", []), ("m1", [url])]).isEmpty)
        // m2 closes an old session of its own on the same PR.
        await ReviewingLabelService.markEnded(prURL: url, machine: "m2", backend: github, enabled: true)
        #expect(github.running("h")?.machine == "m1")
        // m1 quit mid-review. m2 leaves it, and m1 ends it when it is back.
        #expect(await poll(github, [("m2", [])]).isEmpty)
        #expect(await poll(github, [("m2", []), ("m1", [])]) == ["end 9"])
    }

    @Test func twoMachinesReviewingOnePRSettle() async {
        let github = SharedHeads([url: "h"])
        for machine in ["m1", "m2"] {
            await ReviewingLabelService.markStarted(prURL: url, machine: machine, backend: github, enabled: true)
        }
        #expect(await poll(github, [("m1", [url]), ("m2", [url])]).isEmpty)
        // m2 finishes first: m1's review shows again, once.
        await ReviewingLabelService.markEnded(prURL: url, machine: "m2", backend: github, enabled: true)
        #expect(await poll(github, [("m2", []), ("m1", [url])]) == ["start 9"])
        #expect(github.running("h")?.machine == "m1")
    }

    @Test func aReviewOfOnePRIsLeftRunningWhenAnotherHasTheSameHead() async {
        let other = "https://github.com/acme/app/pull/10"
        let github = SharedHeads([url: "h", other: "h"])
        await ReviewingLabelService.markStarted(prURL: url, machine: "m1", backend: github, enabled: true)
        #expect(await poll(github, [("m1", [url])]).isEmpty)
        #expect(github.running("h")?.reviewer(of: other) == nil)
        // Both under review: the head can name one, and it doesn't alternate.
        await ReviewingLabelService.markStarted(prURL: other, machine: "m1", backend: github, enabled: true)
        #expect(await poll(github, [("m1", [url, other])]).isEmpty)
        // When that one ends, the other shows.
        await ReviewingLabelService.markEnded(prURL: other, machine: "m1", backend: github, enabled: true)
        #expect(await poll(github, [("m1", [url])]) == ["start 9"])
        // Its PR closes with the status still up: the open one's row clears it.
        github.heads[url] = nil
        #expect(await poll(github, [("m1", [])]) == ["end 9"])
        #expect(github.running("h") == nil)
    }

    // MARK: Who reads it

    @Test func aSessionRowNamesTheReviewerFromTheStatusOrAnOlderBuildsLabel() {
        func reviewer(status: ReviewingLabel.Running?, label: String?) -> String? {
            PRStatusController.buildPRStatus(from: PRRecord(
                number: 1, url: url, state: "OPEN", reviewingBy: label, reviewingStatus: status)).reviewingBy
        }
        #expect(reviewer(status: running(), label: "bob") == "ada")
        #expect(reviewer(status: nil, label: "bob") == "bob")
        #expect(reviewer(status: nil, label: nil) == nil)
        #expect(reviewer(status: running(on: "https://github.com/acme/app/pull/10"), label: nil) == nil)
    }

    /// The CI queue reads the rollup itself: a head where only Crow's own
    /// status has reported has no checks for the merge gate to count.
    @Test func theQueueDoesNotCountTheStatusAsACheck() throws {
        func checksState(_ contexts: [[String: Any]]) throws -> String {
            let pr: [String: Any] = [
                "number": 1, "url": url, "title": "t", "state": "OPEN", "createdAt": "2026-10-23T09:00:00Z",
                "headRefOid": "h1",
                "commits": ["nodes": [["commit": [
                    "statusCheckRollup": ["state": "SUCCESS", "contexts": ["nodes": contexts]] as [String: Any],
                ]]]],
            ]
            let data = try JSONSerialization.data(withJSONObject: ["data": ["repository": ["pullRequest": pr]]])
            return try CIQueueGitHubParse.parsePR(String(decoding: data, as: UTF8.self)).checksState
        }
        let status = ["context": ReviewingLabel.statusContext, "state": "SUCCESS"]
        #expect(try checksState([status]) == "")
        #expect(try checksState([status, ["name": "Test"]]) == "SUCCESS")
    }

    // MARK: Labels older builds left

    @Test func cleanupTakesOffTheViewersOldLabelsAndSaysWhenNoneAreLeft() async {
        let live = "https://github.com/acme/app/pull/1"
        let stale = "https://github.com/acme/app/pull/2"
        let theirs = "https://github.com/acme/app/pull/3"
        var backend = backend()
        backend.candidates = [
            .init(url: live, latestActor: "ada"), .init(url: stale, latestActor: "ada"),
            .init(url: theirs, latestActor: "bob"),
        ]
        #expect(await ReviewingLabelService.cleanUpLabels(livePRURLs: [live], backend: backend, enabled: true) == false)
        #expect(backend.log.labelsRemoved == [stale])

        backend.candidates = [.init(url: theirs, latestActor: "bob")]
        #expect(await ReviewingLabelService.cleanUpLabels(livePRURLs: [], backend: backend, enabled: true))
        #expect(backend.log.labelsRemoved == [stale])
    }

    @Test func aFailedCleanupIsTriedAgain() async {
        var backend = backend()
        backend.candidates = [.init(url: url, latestActor: "ada")]
        backend.writeError = ProviderError.commandFailed("HTTP 502")
        #expect(await ReviewingLabelService.cleanUpLabels(livePRURLs: [], backend: backend, enabled: true) == false)
    }

    // MARK: Against GitHub's rules

    /// A whole review, and an old label's cleanup, on a PR with `ci:full`.
    @Test func neitherAReviewNorTheCleanupStartsASuite() async {
        let github = SimulatedGitHub()
        let backend = SimulatedCodeBackend(github: github, sessionIDs: [:])
        let pr = SimulatedGitHub.url(1)
        github.open(1, labels: [CIGateConvention.fullSuiteLabel, ReviewingLabel.name])
        let labels = github.prs[1]?.labels
        #expect(github.suites.count == 1)

        await ReviewingLabelService.markStarted(prURL: pr, backend: backend, enabled: true)
        #expect(github.record(1)?.reviewingStatus?.reviewer == "crow")
        await ReviewingLabelService.markEnded(prURL: pr, backend: backend, enabled: true)
        #expect(github.record(1)?.reviewingStatus == nil)

        #expect(await ReviewingLabelService.cleanUpLabels(livePRURLs: [], backend: backend, enabled: true) == false)
        #expect(github.suites.count == 1)
        #expect(github.prs[1]?.labels == labels)

        // Once `ci:full` is off, the old label goes, and still no suite starts.
        github.setLabel(1, CIGateConvention.fullSuiteLabel, on: false)
        #expect(await ReviewingLabelService.cleanUpLabels(livePRURLs: [], backend: backend, enabled: true))
        #expect(github.prs[1]?.labels == [])
        #expect(github.suites.count == 1)
    }
}
