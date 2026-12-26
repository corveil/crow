import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// crow#1973: a PR the merge gate holds only on `approval-stale` has its
/// approvers asked again, once per head. Driven through `applyPRStatuses` with
/// the scripted `gh` from `SessionAutonomyEngineTests`, so the assertions read
/// the `gh pr edit --add-reviewer` calls that would have reached GitHub.
@Suite("AutoReReview stale approval (crow#1973)")
@MainActor
struct AutoReReviewStaleApprovalTests {
    private typealias Base = SessionAutonomyEngineTests
    private let approvedHead = "aaaaaaa1"
    private let newHead = "bbbbbbb2"

    /// An approved full-send PR. `approvedOn` is the commit GitHub reports the
    /// approvals on.
    private func pr(
        head: String, approvedOn: [String], approvers: [String] = ["alice"], pending: [String] = [],
        isDraft: Bool = false, labeled: Bool = true, checks: String = "SUCCESS",
        mergeable: String = "MERGEABLE", mergeState: String = "CLEAN"
    ) -> PRRecord {
        PRRecord(
            number: 42, url: Base.prURL, state: "OPEN", mergeable: mergeable, mergeStateStatus: mergeState,
            reviewDecision: "APPROVED", isDraft: isDraft, headRefName: "feature/x", headRefOid: head,
            baseRefName: "main", repoNameWithOwner: "acme/tools",
            labels: labeled ? [LabelInfo(name: "crow:merge", color: "0E8A16")] : [],
            checksState: checks, latestReviewStates: approvers.map { _ in "APPROVED" },
            approvedCommitOids: approvedOn, approvedReviewerLogins: approvers,
            pendingReviewerLogins: pending, hasPendingReviewRequest: !pending.isEmpty, reviewsFetched: true,
            repoAutoMergeAllowed: true)
    }

    /// The approval left behind on `approvedHead`, everything else green.
    private func stalePR(head: String? = nil, approvers: [String] = ["alice"], pending: [String] = []) -> PRRecord {
        pr(head: head ?? newHead, approvedOn: approvers.map { _ in approvedHead }, approvers: approvers,
           pending: pending)
    }

    private func harness(
        enabled: Bool = true, autonomy: SessionAutonomy? = .send, failing: Set<String> = []
    ) -> Base.Harness {
        let h = Base.harness(
            flagOn: true, autonomy: autonomy, ticket: true,
            shell: Base.ScriptedGitHub(labels: ["crow:merge"], failing: failing))
        h.tracker.autoReRequestReviewProvider = { enabled }
        return h
    }

    /// One poll, with whatever it dispatched run to the end.
    private func poll(_ h: Base.Harness, _ pr: PRRecord) async throws {
        h.tracker.applyPRStatuses(viewerPRs: [pr])
        try await Base.waitFor { h.tracker.autoReRequestInFlight.isEmpty }
        try await Base.drain(h)
    }

    /// The reviewers of each `gh pr edit --add-reviewer` call.
    private func requests(_ h: Base.Harness) -> [[String]] {
        h.shell.calls.filter { $0.contains("--add-reviewer") }.map { args in
            args.indices.filter { args[$0] == "--add-reviewer" }.map { args[$0 + 1] }
        }
    }

    // MARK: - Who is asked, and when

    @Test func aCleanUpdateThatKeepsTheApprovalAsksNobody() async throws {
        // GitHub moved the approval to the new head, so the gate passes.
        let h = harness()
        try await poll(h, pr(head: newHead, approvedOn: [newHead]))
        #expect(requests(h).isEmpty)
    }

    @Test func aConflictRebaseAsksTheApproverOnceTheGateHoldsOnlyOnTheApproval() async throws {
        let h = harness()
        try await poll(h, pr(
            head: approvedHead, approvedOn: [approvedHead], mergeable: "CONFLICTING", mergeState: "DIRTY"))
        // Rebased: the checks of the new head are still running.
        try await poll(h, pr(head: newHead, approvedOn: [approvedHead], checks: "PENDING", mergeState: "BLOCKED"))
        #expect(requests(h).isEmpty, "another push may be coming")

        try await poll(h, stalePR())
        #expect(requests(h) == [["alice"]])
    }

    @Test func newCommitsAskOncePerHead() async throws {
        let h = harness()
        try await poll(h, stalePR())
        try await poll(h, stalePR())
        #expect(requests(h) == [["alice"]], "the same head is asked about once")

        try await poll(h, stalePR(head: "ccccccc3"))
        #expect(requests(h) == [["alice"], ["alice"]])
    }

    @Test func bothApproversAreAskedInOneRequest() async throws {
        let h = harness()
        try await poll(h, stalePR(approvers: ["alice", "bob"]))
        #expect(requests(h) == [["alice", "bob"]])
    }

    @Test func oneApprovalOfTheHeadIsEnough() async throws {
        let h = harness()
        try await poll(h, pr(head: newHead, approvedOn: [approvedHead, newHead], approvers: ["alice", "bob"]))
        #expect(requests(h).isEmpty)
    }

    @Test func aRequestAlreadyPendingIsNotRepeated() async throws {
        let h = harness()
        try await poll(h, stalePR(pending: ["alice"]))
        #expect(requests(h).isEmpty)
        // Even if the gate had let it through, a pending approver is left out.
        let both = stalePR(approvers: ["alice", "bob"], pending: ["alice"])
        #expect(AutoReReviewController.reviewersToReRequest(pr: both, trigger: .approvalStale) == ["bob"])
    }

    // MARK: - Restarts

    @Test func aRestartBetweenThePushAndTheRequestStillAsks() async throws {
        let before = harness()
        try await poll(before, pr(
            head: newHead, approvedOn: [approvedHead], checks: "PENDING", mergeState: "BLOCKED"))
        #expect(requests(before).isEmpty)

        // A new crowd knows nothing about the push and reads it off the PR.
        let after = harness()
        try await poll(after, stalePR())
        #expect(requests(after) == [["alice"]])
    }

    @Test func aRestartAfterTheRequestDoesNotAskAgain() async throws {
        let after = harness()
        try await poll(after, stalePR(pending: ["alice"]))
        #expect(requests(after).isEmpty)
    }

    // MARK: - When nobody is asked

    @Test func theSettingTurnsItOff() async throws {
        let h = harness(enabled: false)
        try await poll(h, stalePR())
        #expect(requests(h).isEmpty)
    }

    @Test func aBusyAgentIsWaitedFor() async throws {
        let h = harness()
        let terminal = SessionTerminal(
            sessionID: h.session.id, name: "Claude", cwd: "/tmp", command: "claude", isManaged: true)
        h.state.terminals[h.session.id] = [terminal]
        h.state.terminalReadiness[terminal.id] = .agentLaunched
        h.state.hookState(for: h.session.id).activityState = .working
        try await poll(h, stalePR())
        #expect(requests(h).isEmpty)

        h.state.hookState(for: h.session.id).activityState = .idle
        try await poll(h, stalePR())
        #expect(requests(h) == [["alice"]])
    }

    @Test func draftsReviewSessionsAndMissingApproversAreSkipped() {
        func reason(_ pr: PRRecord, isReviewSession: Bool = false) -> IssueTracker.AutoReReviewSkipReason? {
            IssueTracker.autoReReviewSkipReason(
                pr: pr, status: IssueTracker.buildPRStatus(from: pr), isReviewSession: isReviewSession,
                agentSettled: true, gateReasons: [.approvalStale])
        }
        #expect(reason(stalePR()) == nil)
        #expect(reason(pr(head: newHead, approvedOn: [approvedHead], isDraft: true)) == .draft)
        #expect(reason(stalePR(), isReviewSession: true) == .reviewSession)
        // Only an App approved: there is no person to ask.
        #expect(reason(pr(head: newHead, approvedOn: [approvedHead], approvers: [])) == .noStaleApprovers)
        // An unread head doesn't make an approval stale.
        #expect(reason(pr(head: "", approvedOn: [approvedHead])) == .notAwaitingReRequest)
    }

    @Test func aPRTheGateDoesNotHoldOnTheApprovalIsLeftAlone() async throws {
        // Nobody asked Crow to merge it.
        let unlabeled = harness()
        // The label rule: GitHub's own decision counts, stale commit or not.
        let labelRule = harness(autonomy: nil)
        let fullStop = harness(autonomy: .stop)
        unlabeled.tracker.applyPRStatuses(viewerPRs: [
            pr(head: newHead, approvedOn: [approvedHead], labeled: false),
        ])
        #expect(unlabeled.tracker.autoReRequestAttempted.isEmpty)
        try await poll(labelRule, stalePR())
        #expect(requests(labelRule).isEmpty)
        try await poll(fullStop, stalePR())
        #expect(requests(fullStop).isEmpty)
    }

    // MARK: - Failures

    @Test func aFailedRequestIsRetriedAndThenGivenUp() async throws {
        let h = harness(failing: ["--add-reviewer"])
        for _ in 0..<6 { try await poll(h, stalePR()) }
        #expect(requests(h).count == IssueTracker.maxAutoReReviewFailureRetries)

        // A new head is a new round, with its own attempts.
        try await poll(h, stalePR(head: "ccccccc3"))
        #expect(requests(h).count == IssueTracker.maxAutoReReviewFailureRetries + 1)
        #expect(h.tracker.autoReReviewFailureCounts.count == 1, "the old head's count is pruned")
    }
}
