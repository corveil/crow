import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// #888: a `crow:merge` label used to be able to land on a PR that would never
/// merge, with the reason visible only in `crowd-automation.log`. Two halves of
/// the fix are pure and pinned here: what stands between a Ship PR and an
/// irreversible merge, and the skip-reason taxonomy that carries a verdict to
/// the UI.
@Suite("What Crow merges, and the skip-reason taxonomy (#888)")
struct IssueTrackerDirectMergeTests {

    private static let crowMergeLabel = LabelInfo(name: "crow:merge", color: "0E8A16")

    /// corveil#1866's shape: CLEAN, MERGEABLE, green checks, and approved on
    /// its head.
    private func makePR(
        state: String = "OPEN",
        mergeable: String = "MERGEABLE",
        mergeStateStatus: String = "CLEAN",
        reviewDecision: String = "APPROVED",
        isDraft: Bool = false,
        labels: [LabelInfo] = [crowMergeLabel],
        checksState: String = "SUCCESS",
        repoAutoMergeAllowed: Bool? = false
    ) -> IssueTracker.ViewerPR {
        IssueTracker.ViewerPR(
            number: 1866,
            url: "https://github.com/corveil/corveil/pull/1866",
            state: state,
            mergeable: mergeable,
            mergeStateStatus: mergeStateStatus,
            reviewDecision: reviewDecision,
            isDraft: isDraft,
            headRefName: "feature/x",
            headRefOid: "abc1234",
            baseRefName: "main",
            repoNameWithOwner: "corveil/corveil",
            labels: labels,
            linkedIssueReferences: [],
            checksState: checksState,
            failedCheckNames: [],
            latestReviewStates: reviewDecision == "APPROVED" ? ["APPROVED"] : [],
            approvedCommitOids: reviewDecision == "APPROVED" ? ["abc1234"] : [],
            reviewsFetched: true,
            repoAutoMergeAllowed: repoAutoMergeAllowed
        )
    }

    private func makeSession(autoMergeEnabledAt: Date? = nil) -> Session {
        Session(id: UUID(), name: "session", autoMergeEnabledAt: autoMergeEnabledAt)
    }

    // MARK: - The green PR

    /// Whatever the repo says about GitHub's own auto-merge (crow#1977).
    @Test(arguments: [true, false, nil] as [Bool?])
    func mergesAFullyGreenPR(repoAutoMergeAllowed: Bool?) {
        #expect(shipMerges(pr: makePR(repoAutoMergeAllowed: repoAutoMergeAllowed), session: makeSession()))
    }

    // MARK: - Green-state gates

    @Test func refusesWhenChecksAreNotGreen() {
        for checks in ["PENDING", "FAILURE", "ERROR", "EXPECTED", ""] {
            #expect(!shipMerges(
                pr: makePR(checksState: checks), session: makeSession()),
                "checksState \(checks) must not merge")
        }
    }

    @Test func refusesEveryNonCleanMergeState() {
        // BLOCKED/UNSTABLE/BEHIND/HAS_HOOKS/DIRTY all mean GitHub itself would
        // not have shown a green merge button.
        for status in ["BLOCKED", "UNSTABLE", "BEHIND", "HAS_HOOKS", "DIRTY", "UNKNOWN"] {
            #expect(!shipMerges(
                pr: makePR(mergeStateStatus: status), session: makeSession()),
                "mergeStateStatus \(status) must not merge")
        }
    }

    @Test func refusesWithoutAnApproval() {
        // Includes the empty string — a repo with no required reviewers and
        // nobody's approval.
        for decision in ["", "REVIEW_REQUIRED", "CHANGES_REQUESTED"] {
            #expect(!shipMerges(
                pr: makePR(reviewDecision: decision), session: makeSession()),
                "reviewDecision '\(decision)' must not merge")
        }
    }

    @Test func refusesWhenNotMergeable() {
        #expect(!shipMerges(
            pr: makePR(mergeable: "UNKNOWN"), session: makeSession()))
        #expect(!shipMerges(
            pr: makePR(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY"), session: makeSession()))
    }

    @Test func refusesDraftsClosedPRsAndUnlabeledPRs() {
        #expect(!shipMerges(pr: makePR(isDraft: true), session: makeSession()))
        #expect(!shipMerges(pr: makePR(state: "CLOSED"), session: makeSession()))
        #expect(!shipMerges(pr: makePR(labels: []), session: makeSession()))
    }

    @Test func refusesWhenTheOneShotGuardIsAlreadyBurnt() {
        // `autoMergeEnabledAt` set means Crow already acted on this session —
        // the guard that stops a second merge attempt.
        #expect(!shipMerges(pr: makePR(), session: makeSession(autoMergeEnabledAt: Date())))
    }

    // MARK: - Log-string stability

    @Test func skipReasonRawValuesStayGreppable() {
        // These strings are documented in docs/troubleshooting.md and greppable
        // in crowd-automation.log. Folding the six ad-hoc literals into the enum
        // (#888) must not have renamed any of them.
        let expected: Set<String> = [
            "already-enabled", "not-open", "draft", "no-crow-merge-label", "conflicting",
            "changes-requested", "in-flight", "not-in-viewer-prs",
            "update-branch-already-attempted-for-head", "no-crow-session-trailer",
            "backend-lacks-auto-merge-capability", "watcher-off", "direct-merge-failed", "merge-gate-hold",
            "setting-not-applied", "merge-train", "merge-train-failed", "ci-full-not-added",
        ]
        let actual = Set([
            IssueTracker.AutoMergeSkipReason.alreadyEnabled, .notOpen, .draft, .noMergeLabel,
            .conflicting, .changesRequested, .inFlight, .notInViewerPRs,
            .updateBranchAlreadyAttempted, .noCrowSessionTrailer, .backendLacksAutoMerge,
            .watcherOff, .directMergeFailed, .mergeGateHold,
            .settingNotApplied, .mergeTrain, .mergeTrainFailed, .fullSuiteLabelFailed,
        ].map(\.rawValue))
        #expect(actual == expected)
    }

    /// A PR is normally set to Ship while CI is still running, so the hold must
    /// not latch: the PR would be frozen before it could ever pass.
    @Test func theGatesHoldIsTransientNotPermanent() {
        let reason = IssueTracker.AutoMergeSkipReason.mergeGateHold
        #expect(!reason.isPermanent)
        let state = reason.state(repo: "corveil/corveil", gateReasons: "its checks aren't all passing")
        #expect(state?.phase == .stalled)
        #expect(state?.message == "Ship: Crow merges this PR once the merge gate passes. "
            + "Waiting on: its checks aren't all passing.")
    }

    // MARK: - Which reasons reach the UI

    @Test func suppressesReasonsThePRPillAlreadyRenders() {
        // A conflicting PR draws the conflict chip; a CHANGES_REQUESTED one
        // draws a red review chip; an unlabeled one simply has no 🏷. A second
        // chip saying the same thing is the "two surfaces disagreeing" failure
        // CROW-773 consolidated the vocabulary to avoid.
        for reason: IssueTracker.AutoMergeSkipReason in
            [.notOpen, .draft, .noMergeLabel, .conflicting, .changesRequested] {
            #expect(reason.state(repo: "corveil/corveil") == nil,
                    "\(reason.rawValue) is already on screen and must not be re-reported")
        }
    }

    @Test func publishesTheReasonsNothingElseCanTellYou() {
        let published: [IssueTracker.AutoMergeSkipReason: AutoMergeState.Phase] = [
            .alreadyEnabled: .enabled,
            .watcherOff: .off,
            .inFlight: .stalled,
            .notInViewerPRs: .stalled,
            .updateBranchAlreadyAttempted: .stalled,
            .mergeGateHold: .stalled,
            .noCrowSessionTrailer: .blocked,
            .backendLacksAutoMerge: .blocked,
            .directMergeFailed: .blocked,
            .mergeTrain: .stalled,
            .mergeTrainFailed: .blocked,
            .fullSuiteLabelFailed: .blocked,
        ]
        for (reason, phase) in published {
            let state = reason.state(repo: "corveil/corveil")
            #expect(state != nil, "\(reason.rawValue) must publish a verdict")
            #expect(state?.phase == phase, "\(reason.rawValue) should publish \(phase.rawValue)")
            #expect(state?.reason == reason.rawValue, "the machine token must match the log string")
            #expect(state?.permanent == reason.isPermanent)
            #expect(!(state?.message.isEmpty ?? true), "\(reason.rawValue) needs a human sentence")
        }
    }

    @Test func onlyBlockedVerdictsArePermanent() {
        // The notification fires on permanence, so a stalled reason marked
        // permanent would chime for something that fixes itself.
        for reason: IssueTracker.AutoMergeSkipReason in
            [.inFlight, .notInViewerPRs, .watcherOff, .mergeGateHold, .mergeTrain, .mergeTrainFailed] {
            #expect(!reason.isPermanent)
        }
        for reason: IssueTracker.AutoMergeSkipReason in
            [.noCrowSessionTrailer, .backendLacksAutoMerge, .directMergeFailed, .fullSuiteLabelFailed] {
            #expect(reason.isPermanent)
        }
    }
}
