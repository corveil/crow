import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// crow#1896: a Ship PR in a self-review repo waits for `crow/review` on the
/// merge gate, even when GitHub reports `autoMergeAllowed: true`, and only the
/// head the gate checked merges. A workspace had to ask for that with
/// `holdMergeForSelfReview`; every Ship PR gets it since crow#1977.
@Suite("A Ship PR waits until crow/review passes (crow#1896)")
@MainActor
struct HoldMergeForSelfReviewTests {
    typealias Base = SessionAutonomyEngineTests

    private static func workspace(
        withoutReview: [String] = ["acme/tools"]
    ) -> WorkspaceInfo {
        WorkspaceInfo(
            name: "Solo", mergeWithoutReviewRepos: withoutReview, selfReviewRepos: ["acme/tools"])
    }

    private static func pr(
        review: SelfReviewState, checks: String = "SUCCESS", mergeState: String = "CLEAN",
        decision: String = "", allowed: Bool? = true, labeled: Bool = true, head: String = "abc1234"
    ) -> PRRecord {
        PRRecord(
            number: 42, url: Base.prURL, state: "OPEN", mergeable: "MERGEABLE",
            mergeStateStatus: mergeState, reviewDecision: decision, isDraft: false,
            headRefName: "feature/x", headRefOid: head, baseRefName: "main", repoNameWithOwner: "acme/tools",
            labels: labeled ? [LabelInfo(name: "crow:merge", color: "0E8A16")] : [],
            checksState: checks, latestReviewStates: decision == "APPROVED" ? ["APPROVED"] : [],
            approvedCommitOids: decision == "APPROVED" ? [head] : [], reviewsFetched: true, repoAutoMergeAllowed: allowed, selfReviewState: review)
    }

    private static func merges(_ h: Base.Harness) -> [[String]] {
        h.shell.calls.filter { $0.starts(with: ["gh", "pr", "merge"]) }
    }

    private static func pinned(_ head: String) -> [String] {
        ["gh", "pr", "merge", Base.prURL, "--squash", "--delete-branch", "--match-head-commit", head]
    }

    private func evaluate(_ h: Base.Harness, _ pr: PRRecord) -> AutoMergeController.AutoMergeOutcome {
        h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr])
    }

    // MARK: - Held

    @Test(arguments: [
        (SelfReviewState.missing, "SUCCESS", "CLEAN", "self-review-missing", "no self-review (crow/review)"),
        (.pending, "PENDING", "UNSTABLE", "checks-not-passing,not-clean,self-review-pending", "still running"),
        (.failing, "FAILURE", "UNSTABLE", "checks-not-passing,not-clean,self-review-failing", "requested changes"),
        (.passing, "PENDING", "UNSTABLE", "checks-not-passing,not-clean", "checks aren't all passing"),
        (.passing, "FAILURE", "UNSTABLE", "checks-not-passing,not-clean", "checks aren't all passing"),
    ])
    func aPRTheGateRefusesIsHeld(
        review: SelfReviewState, checks: String, mergeState: String, codes: String, phrase: String
    ) async {
        // `false` too: the same hold and wording whatever the flag says.
        for allowed in [true, false, nil] as [Bool?] {
            let h = Base.harness(workspaces: [Self.workspace()])
            let pr = Self.pr(review: review, checks: checks, mergeState: mergeState, allowed: allowed)
            let outcome = evaluate(h, pr)
            #expect(outcome.dispatch == .none)
            #expect(outcome.skip == "#42:merge-gate-hold(\(codes))")
            #expect(!h.tracker.autoMergeInFlight.contains(pr.url), "not latched")
            let state = h.state.autoMergeState[h.session.id]
            #expect(state?.reason == "merge-gate-hold")
            #expect(state?.phase == .stalled)
            #expect(state?.permanent == false)
            #expect(state?.message.contains(phrase) == true)
            #expect(state?.message.contains("Allow auto-merge") == false)
            await Base.settle()
            #expect(h.shell.calls.isEmpty, "nothing reached GitHub")
        }
    }

    /// `crow/review` stands in for an approval only in a merge-without-review
    /// repo, the merge gate's own rule: the chip names the Crow command.
    @Test func aRepoThatNeedsAnApprovalNamesTheOptIn() async throws {
        let h = Base.harness(workspaces: [Self.workspace(withoutReview: [])])
        #expect(evaluate(h, Self.pr(review: .passing)).skip == "#42:merge-gate-hold(not-approved)")
        #expect(h.state.autoMergeState[h.session.id]?.message
            .contains("--merge-without-review-repo acme/tools") == true)
        #expect(evaluate(h, Self.pr(review: .passing, decision: "APPROVED")).dispatch == .directMerge)
        try await Base.drain(h)
    }

    // MARK: - Merged

    @Test(arguments: [true, false])
    func aGreenPRMergesOncePinnedToItsHead(allowed: Bool) async throws {
        let h = Base.harness(workspaces: [Self.workspace()])
        h.shell.crowSession = h.session.id
        let pr = Self.pr(review: .passing, allowed: allowed)
        #expect(evaluate(h, pr).dispatch == .directMerge)
        try await Base.drain(h)
        let merged = try #require(h.state.sessions.first)
        _ = h.tracker.evaluateAutoMerge(session: merged, byURL: [pr.url: pr])
        try await Base.drain(h)
        #expect(Self.merges(h) == [Self.pinned("abc1234")])
    }

    @Test func aPushAfterTheReviewPassedWaitsForTheNewHead() async throws {
        // The push lands between the check and the merge: GitHub refuses it.
        let h = Base.harness(
            workspaces: [Self.workspace()],
            shell: Base.ScriptedGitHub(
                failing: ["abc1234"], failureOutput: "GraphQL: Head branch was modified. (mergePullRequest)"))
        h.shell.crowSession = h.session.id
        #expect(evaluate(h, Self.pr(review: .passing)).dispatch == .directMerge)
        try await Base.drain(h)
        #expect(h.state.sessions.first?.autoMergeEnabledAt == nil)

        let pushed = Self.pr(review: .missing, head: "def5678")
        #expect(evaluate(h, pushed).skip == "#42:merge-gate-hold(self-review-missing)")
        #expect(evaluate(h, Self.pr(review: .passing, head: "def5678")).dispatch == .directMerge)
        try await Base.drain(h)
        #expect(Self.merges(h) == [Self.pinned("abc1234"), Self.pinned("def5678")])
    }

    @Test func aFailedMergeDoesNotBlameTheRepoSetting() async throws {
        let h = Base.harness(
            workspaces: [Self.workspace()],
            shell: Base.ScriptedGitHub(failing: ["--match-head-commit"], failureOutput: "Resource not accessible"))
        h.shell.crowSession = h.session.id
        for _ in 1...AutoMergeController.maxMergeFailures {
            _ = evaluate(h, Self.pr(review: .passing))
            try await Base.drain(h)
        }
        let state = h.state.autoMergeState[h.session.id]
        #expect(state?.reason == "direct-merge-failed")
        #expect(state?.message.contains("forbids") == false)
    }

    // MARK: - The label pass and the report

    @Test func thePassAfterAddMergeLabelObeysTheHold() async throws {
        let h = Base.harness(workspaces: [Self.workspace()])
        // The fetch still reads the PR as unlabeled, right after the add.
        let pr = Self.pr(review: .pending, checks: "PENDING", mergeState: "UNSTABLE", labeled: false)
        h.tracker.autoMerge.targetedPRFetch = { _ in BoardPoller.StalePRFetchResult(prs: [pr], complete: true) }
        _ = try await h.tracker.addMergeLabel(sessionID: h.session.id)
        try await Base.drain(h)
        #expect(h.shell.calls.contains { $0.contains("--add-label") })
        #expect(Self.merges(h).isEmpty)
        #expect(h.state.autoMergeState[h.session.id]?.reason == "merge-gate-hold")
    }
}
