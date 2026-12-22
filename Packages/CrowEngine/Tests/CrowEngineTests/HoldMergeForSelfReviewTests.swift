import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// crow#1896: with a workspace's `holdMergeForSelfReview` on, the watcher holds
/// `crow:merge` in its self-review repos on the merge gate, even when GitHub
/// reports `autoMergeAllowed: true`, and merges only the head the gate checked.
@Suite("Hold crow:merge until crow/review passes (crow#1896)")
@MainActor
struct HoldMergeForSelfReviewTests {
    typealias Base = SessionAutonomyEngineTests

    private static func workspace(
        hold: Bool = true, selfReview: [String] = ["acme/tools"], withoutReview: [String] = ["acme/tools"]
    ) -> WorkspaceInfo {
        WorkspaceInfo(
            name: "Solo", mergeWithoutReviewRepos: withoutReview, selfReviewRepos: selfReview,
            holdMergeForSelfReview: hold)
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
            checksState: checks, reviewsFetched: true, repoAutoMergeAllowed: allowed, selfReviewState: review)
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

    // MARK: - Off, or a repo it doesn't cover

    @Test func offOrOutsideTheSelfReviewReposArmsAutoMergeAsBefore() async throws {
        let configs: [[WorkspaceInfo]] = [
            [],
            [Self.workspace(hold: false)],
            [Self.workspace(selfReview: [])],
            [Self.workspace(selfReview: ["acme/other"])],
            // The switch covers its own workspace's list, not another's.
            [Self.workspace(hold: false), WorkspaceInfo(name: "Other", holdMergeForSelfReview: true)],
        ]
        for workspaces in configs {
            let h = Base.harness(flagOn: false, workspaces: workspaces)
            h.shell.crowSession = h.session.id
            #expect(evaluate(h, Self.pr(review: .pending, checks: "PENDING", mergeState: "UNSTABLE")).dispatch == .enable)
            try await Base.drain(h)
            #expect(Self.merges(h).count == 1)
            #expect(Self.merges(h).first?.contains("--auto") == true)
        }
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
            let h = Base.harness(flagOn: false, workspaces: [Self.workspace()])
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
            #expect(state?.message.contains("Full-send") == false)
            #expect(state?.message.contains("Allow auto-merge") == false)
            await Base.settle()
            #expect(h.shell.calls.isEmpty, "nothing reached GitHub")
        }
    }

    /// `crow/review` stands in for an approval only in a merge-without-review
    /// repo, the merge gate's own rule: the chip names the Crow command.
    @Test func aRepoThatNeedsAnApprovalNamesTheOptIn() async throws {
        let h = Base.harness(flagOn: false, workspaces: [Self.workspace(withoutReview: [])])
        #expect(evaluate(h, Self.pr(review: .passing)).skip == "#42:merge-gate-hold(not-approved)")
        #expect(h.state.autoMergeState[h.session.id]?.message
            .contains("--merge-without-review-repo acme/tools") == true)
        // The watcher's approval rule is unchanged.
        #expect(evaluate(h, Self.pr(review: .passing, decision: "APPROVED")).dispatch == .directMerge)
        try await Base.drain(h)
    }

    // MARK: - Merged

    @Test(arguments: [true, false])
    func aGreenPRMergesOncePinnedToItsHead(allowed: Bool) async throws {
        let h = Base.harness(flagOn: false, workspaces: [Self.workspace()])
        h.shell.crowSession = h.session.id
        let pr = Self.pr(review: .passing, allowed: allowed)
        #expect(evaluate(h, pr).dispatch == .directMerge)
        try await Base.drain(h)
        let merged = try #require(h.state.sessions.first)
        _ = h.tracker.evaluateAutoMerge(session: merged, byURL: [pr.url: pr])
        try await Base.drain(h)
        #expect(Self.merges(h) == [Self.pinned("abc1234")])
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("full-send") == false)
    }

    @Test func aPushAfterTheReviewPassedWaitsForTheNewHead() async throws {
        // The push lands between the check and the merge: GitHub refuses it.
        let h = Base.harness(
            flagOn: false, workspaces: [Self.workspace()],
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
            flagOn: false, workspaces: [Self.workspace()],
            shell: Base.ScriptedGitHub(failing: ["--match-head-commit"], failureOutput: "Resource not accessible"))
        h.shell.crowSession = h.session.id
        _ = evaluate(h, Self.pr(review: .passing))
        try await Base.drain(h)
        let state = h.state.autoMergeState[h.session.id]
        #expect(state?.reason == "direct-merge-failed")
        #expect(state?.message.contains("forbids") == false)
    }

    // MARK: - Turning it off, modes, the label pass, the report

    @Test func turningItOffTakesEffectOnTheNextEvaluation() async throws {
        let h = Base.harness(flagOn: false, workspaces: [Self.workspace()])
        let pr = Self.pr(review: .pending, checks: "PENDING", mergeState: "UNSTABLE")
        #expect(evaluate(h, pr).dispatch == .none)
        let off = AppConfig(workspaces: [Self.workspace(hold: false)])
        h.tracker.mergeWithoutReviewConfigProvider = { off }
        #expect(evaluate(h, pr).dispatch == .enable)
        try await Base.drain(h)
    }

    @Test func mergeModesKeepTheirOwnRules() async throws {
        let stop = Base.harness(flagOn: true, autonomy: .stop, workspaces: [Self.workspace()])
        #expect(evaluate(stop, Self.pr(review: .passing)).skip == "#42:full-stop")

        let send = Base.harness(flagOn: true, autonomy: .send, workspaces: [Self.workspace()])
        #expect(evaluate(send, Self.pr(review: .pending)).skip == "#42:merge-gate-hold(self-review-pending)")
        #expect(send.state.autoMergeState[send.session.id]?.message.hasPrefix("Full-send:") == true)
        #expect(evaluate(send, Self.pr(review: .passing)).dispatch == .directMerge)
        try await Base.drain(send)
    }

    @Test func thePassAfterAddMergeLabelObeysTheHold() async throws {
        let h = Base.harness(flagOn: false, workspaces: [Self.workspace()])
        // The fetch still reads the PR as unlabeled, right after the add.
        let pr = Self.pr(review: .pending, checks: "PENDING", mergeState: "UNSTABLE", labeled: false)
        h.tracker.autoMerge.targetedPRFetch = { _ in BoardPoller.StalePRFetchResult(prs: [pr], complete: true) }
        _ = try await h.tracker.addMergeLabel(sessionID: h.session.id)
        try await Base.drain(h)
        #expect(h.shell.calls.contains { $0.contains("--add-label") })
        #expect(Self.merges(h).isEmpty)
        #expect(h.state.autoMergeState[h.session.id]?.reason == "merge-gate-hold")
    }

    /// With the hold or without it (crow#1909): the CI queue reads the
    /// repo's lists either way, and the verb gives its answer.
    @Test func theMergeGateVerbReportsTheReposRules() async throws {
        for hold in [true, false] {
            let h = Base.harness(
                flagOn: false, workspaces: [Self.workspace(hold: hold)],
                shell: Base.ScriptedGitHub(labels: ["crow:merge"]))
            let report = try await h.tracker.mergeGate(prURL: Base.prURL)
            #expect(report.verdict.reasons == [.selfReviewMissing])
        }
    }
}
