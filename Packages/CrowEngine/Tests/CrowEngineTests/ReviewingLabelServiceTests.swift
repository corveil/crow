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
    var status = ReviewingStatus(headSHA: "head-1", reviewer: nil, viewerLogin: "ada")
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
    func setReviewingStatus(prURL: String, headSHA: String, inProgress: Bool) async throws {
        log.writes.append(Write(url: prURL, head: headSHA, inProgress: inProgress))
        if let writeError { throw writeError }
    }
    func removeReviewingLabel(prURL: String) async throws {
        log.labelsRemoved.append(prURL)
        if let writeError { throw writeError }
    }
    func listOpenReviewingLabels() async throws -> ReviewingLabelListing {
        ReviewingLabelListing(viewerLogin: status.viewerLogin, candidates: candidates)
    }
}

@Suite("ReviewingLabelService", .serialized)
@MainActor
struct ReviewingLabelServiceTests {
    private typealias Write = RecordingReviewBackend.Write
    private let url = "https://github.com/acme/app/pull/9"

    private func backend(reviewer: String? = nil, viewer: String = "ada") -> RecordingReviewBackend {
        RecordingReviewBackend(status: ReviewingStatus(headSHA: "head-1", reviewer: reviewer, viewerLogin: viewer))
    }

    // MARK: Start and end

    @Test func aReviewSetsTheStatusAtItsStartAndEndsItAfter() async {
        let start = backend()
        await ReviewingLabelService.markStarted(prURL: url, backend: start, enabled: true)
        #expect(start.log.writes == [Write(url: url, head: "head-1", inProgress: true)])

        let end = backend(reviewer: "ada")
        await ReviewingLabelService.markEnded(prURL: url, backend: end, enabled: true)
        #expect(end.log.writes == [Write(url: url, head: "head-1", inProgress: false)])
    }

    @Test func onlyTheAccountThatSetTheStatusEndsIt() async {
        for reviewer in ["bob", nil] {
            let backend = backend(reviewer: reviewer)
            await ReviewingLabelService.markEnded(prURL: url, backend: backend, enabled: true)
            #expect(backend.log.writes.isEmpty)
        }
    }

    @Test func aRoundInFlightKeepsTheStatus() async {
        let backend = backend(reviewer: "ada")
        ReviewingLabelService.hold(url)
        defer { ReviewingLabelService.release(url) }
        await ReviewingLabelService.markEnded(prURL: url, backend: backend, enabled: true)
        #expect(backend.log.writes.isEmpty)
    }

    @Test func nothingHappensWhileTheToggleIsOff() async {
        var backend = backend(reviewer: "ada")
        backend.candidates = [.init(url: url, latestActor: "ada")]
        await ReviewingLabelService.markStarted(prURL: url, backend: backend, enabled: false)
        await ReviewingLabelService.markEnded(prURL: url, backend: backend, enabled: false)
        await ReviewingLabelService.correct(
            polled: [.init(url: url, headSHA: "head-1", statusBy: "ada")], livePRURLs: [], viewerLogin: "ada",
            backend: backend, enabled: false)
        _ = await ReviewingLabelService.cleanUpLabels(livePRURLs: [], backend: backend, enabled: false)
        #expect(backend.log.writes.isEmpty && backend.log.labelsRemoved.isEmpty && backend.log.reads == 0)
    }

    // MARK: What the poll puts right

    @Test func aPushDuringAReviewGetsTheStatusOnTheNewHead() async {
        let backend = backend()
        await ReviewingLabelService.correct(
            polled: [.init(url: url, headSHA: "head-2", statusBy: nil)], livePRURLs: [url], viewerLogin: "ada",
            backend: backend, enabled: true)
        #expect(backend.log.writes == [Write(url: url, head: "head-2", inProgress: true)])
    }

    @Test func aStatusLeftByAReviewThatIsGoneIsEnded() async {
        let mine = backend(reviewer: "ada")
        await ReviewingLabelService.correct(
            polled: [.init(url: url, headSHA: "head-1", statusBy: "ada")], livePRURLs: [], viewerLogin: "ada",
            backend: mine, enabled: true)
        #expect(mine.log.writes == [Write(url: url, head: "head-1", inProgress: false)])

        // Somebody else's review started after the poll read the PR.
        let taken = backend(reviewer: "bob")
        await ReviewingLabelService.correct(
            polled: [.init(url: url, headSHA: "head-1", statusBy: "ada")], livePRURLs: [], viewerLogin: "ada",
            backend: taken, enabled: true)
        #expect(taken.log.writes.isEmpty)
    }

    @Test func aPollWithNothingWrongMakesNoRequest() async {
        let backend = backend()
        await ReviewingLabelService.correct(
            polled: [
                .init(url: url, headSHA: "head-1", statusBy: "ada"),
                .init(url: "https://github.com/acme/app/pull/10", headSHA: "head-1", statusBy: "bob"),
                .init(url: "https://github.com/acme/app/pull/11", headSHA: "head-1", statusBy: nil),
            ],
            livePRURLs: [url], viewerLogin: "ada", backend: backend, enabled: true)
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
                    polled: [.init(url: url, headSHA: head, statusBy: nil)], livePRURLs: [url], viewerLogin: "ada",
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
        func record(_ n: Int, _ state: String = "OPEN", by login: String? = nil) -> PRRecord {
            PRRecord(number: n, url: "pr/\(n)", state: state, headRefOid: "h\(n)", reviewingStatusBy: login)
        }
        func row(_ n: Int, _ state: String = "OPEN", by login: String? = nil) -> ReviewRequest {
            ReviewRequest(
                id: "\(n)", prNumber: n, title: "", url: "pr/\(n)", repo: "", author: "", headBranch: "",
                baseBranch: "", headRefOid: "h\(n)", reviewingBy: "label", reviewingStatusBy: login, state: state)
        }
        let polled = IssueTracker.reviewingPolled(
            BoardPoller.ConsolidatedGitHubResponse(
                openIssues: [], closedIssues: [], closedTotalCount: 0, viewerPRs: [record(1, by: "ada")],
                reviewRequests: [row(3)], reviewedPRs: [row(4, by: "bob"), row(5, "MERGED")], viewerLogin: "ada",
                rateLimit: nil),
            sessionPRs: [record(2), record(6, "MERGED")])
        #expect(polled == [
            .init(url: "pr/1", headSHA: "h1", statusBy: "ada"), .init(url: "pr/2", headSHA: "h2", statusBy: nil),
            .init(url: "pr/3", headSHA: "h3", statusBy: nil), .init(url: "pr/4", headSHA: "h4", statusBy: "bob"),
        ])
    }

    // MARK: Who reads it

    @Test func aSessionRowNamesTheReviewerFromTheStatusOrAnOlderBuildsLabel() {
        func reviewer(status: String?, label: String?) -> String? {
            PRStatusController.buildPRStatus(from: PRRecord(
                number: 1, url: url, state: "OPEN", reviewingBy: label, reviewingStatusBy: status)).reviewingBy
        }
        #expect(reviewer(status: "ada", label: "bob") == "ada")
        #expect(reviewer(status: nil, label: "bob") == "bob")
        #expect(reviewer(status: nil, label: nil) == nil)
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
        #expect(github.record(1)?.reviewingStatusBy == "crow")
        await ReviewingLabelService.markEnded(prURL: pr, backend: backend, enabled: true)
        #expect(github.record(1)?.reviewingStatusBy == nil)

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
