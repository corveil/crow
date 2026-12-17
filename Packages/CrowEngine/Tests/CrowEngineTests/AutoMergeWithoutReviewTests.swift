import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// CROW-1763: a repo with GitHub's "Allow auto-merge" off takes the #888
/// direct-merge fallback, which requires `reviewDecision == "APPROVED"`. A repo
/// nobody reviews reports `""`, so its `crow:merge` PRs waited forever. A
/// workspace can now list such a repo in `mergeWithoutReviewRepos`; for it, and
/// only for it, the fallback also accepts an empty review decision. Every other
/// gate stays, and a repo not on any list behaves exactly as before.
@Suite("Direct merge without review for opted-in repos (CROW-1763)")
struct AutoMergeWithoutReviewPolicyTests {

    private static let crowMergeLabel = LabelInfo(name: "crow:merge", color: "0E8A16")

    /// dgershman/pndr#365's shape: labeled, CLEAN, MERGEABLE, green checks, no
    /// review decision at all, in a repo that forbids GitHub auto-merge.
    static func makePR(
        state: String = "OPEN",
        mergeable: String = "MERGEABLE",
        mergeStateStatus: String = "CLEAN",
        reviewDecision: String = "",
        isDraft: Bool = false,
        labels: [LabelInfo] = [crowMergeLabel],
        checksState: String = "SUCCESS",
        latestReviewStates: [String] = [],
        changesRequestedReviewerLogins: [String] = [],
        pendingReviewerLogins: [String] = [],
        hasPendingReviewRequest: Bool = false,
        reviewsFetched: Bool = true,
        repo: String = "acme/tools",
        repoAutoMergeAllowed: Bool? = false
    ) -> IssueTracker.ViewerPR {
        IssueTracker.ViewerPR(
            number: 365,
            url: "https://github.com/\(repo)/pull/365",
            state: state,
            mergeable: mergeable,
            mergeStateStatus: mergeStateStatus,
            reviewDecision: reviewDecision,
            isDraft: isDraft,
            headRefName: "feature/x",
            headRefOid: "abc1234",
            baseRefName: "main",
            repoNameWithOwner: repo,
            labels: labels,
            linkedIssueReferences: [],
            checksState: checksState,
            failedCheckNames: [],
            latestReviewStates: latestReviewStates,
            changesRequestedReviewerLogins: changesRequestedReviewerLogins,
            pendingReviewerLogins: pendingReviewerLogins,
            hasPendingReviewRequest: hasPendingReviewRequest,
            reviewsFetched: reviewsFetched,
            repoAutoMergeAllowed: repoAutoMergeAllowed
        )
    }

    private func makeSession(autoMergeEnabledAt: Date? = nil) -> Session {
        Session(id: UUID(), name: "session", autoMergeEnabledAt: autoMergeEnabledAt)
    }

    // MARK: - The case the opt-in exists for

    @Test func anOptedInRepoMergesAGreenUnreviewedPR() {
        #expect(IssueTracker.shouldDirectMerge(
            pr: Self.makePR(), session: makeSession(), mergeWithoutReview: true))
        #expect(IssueTracker.directMergeGatesPass(
            pr: Self.makePR(), session: makeSession(), mergeWithoutReview: true))
    }

    @Test func anOptedInRepoStillMergesAnApprovedPR() {
        #expect(IssueTracker.shouldDirectMerge(
            pr: Self.makePR(reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"]),
            session: makeSession(), mergeWithoutReview: true))
    }

    // MARK: - No behavior change by default

    @Test func withoutTheOptInAnUnreviewedPRStillWaits() {
        #expect(!IssueTracker.shouldDirectMerge(pr: Self.makePR(), session: makeSession()))
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(), session: makeSession(), mergeWithoutReview: false))
        #expect(!IssueTracker.directMergeGatesPass(pr: Self.makePR(), session: makeSession()))
    }

    @Test func withoutTheOptInTheApprovedPathIsUnchanged() {
        // The APPROVED path takes neither new gate: no checks-ran requirement
        // beyond the existing SUCCESS, and no latest-review scan.
        let approved = Self.makePR(reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"])
        #expect(IssueTracker.shouldDirectMerge(pr: approved, session: makeSession()))
    }

    // MARK: - The review gate is the only one relaxed

    @Test func anOptedInRepoStillRefusesChangesRequestedAndReviewRequired() {
        for decision in ["CHANGES_REQUESTED", "REVIEW_REQUIRED"] {
            #expect(!IssueTracker.shouldDirectMerge(
                pr: Self.makePR(reviewDecision: decision), session: makeSession(),
                mergeWithoutReview: true),
                "reviewDecision \(decision) must not merge even when opted in")
        }
    }

    @Test func anOptedInRepoRefusesALatestReviewThatRequestsChanges() {
        // Without required reviews GitHub can leave reviewDecision empty after
        // someone requested changes, so the per-reviewer states count too.
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(latestReviewStates: ["APPROVED", "CHANGES_REQUESTED"]),
            session: makeSession(), mergeWithoutReview: true))
    }

    @Test func anOptedInRepoRefusesWhenReviewsWereNotFetched() {
        // The stale-PR query (`reevaluateAutoMergeAfterLabel`) selects neither
        // `latestReviews` nor `reviewRequests`, so its empty lists mean "not
        // read", not "nobody objected" (review of #1764).
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(reviewsFetched: false), session: makeSession(),
            mergeWithoutReview: true))
        // The APPROVED path never read these fields and still doesn't.
        #expect(IssueTracker.shouldDirectMerge(
            pr: Self.makePR(reviewDecision: "APPROVED", reviewsFetched: false),
            session: makeSession()))
    }

    @Test func anOptedInRepoRefusesAChangeRequestHiddenByARerequest() {
        // GitHub drops a CHANGES_REQUESTED review from `latestReviews` once its
        // author is re-requested: no visible blocker, one pending request.
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(pendingReviewerLogins: ["alice"], hasPendingReviewRequest: true),
            session: makeSession(), mergeWithoutReview: true))
        // A Team request carries no login; totalCount is the only evidence.
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(hasPendingReviewRequest: true),
            session: makeSession(), mergeWithoutReview: true))
        // A blocker who is visible and re-requested.
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(
                latestReviewStates: ["CHANGES_REQUESTED"], changesRequestedReviewerLogins: ["alice"],
                pendingReviewerLogins: ["alice"], hasPendingReviewRequest: true),
            session: makeSession(), mergeWithoutReview: true))
    }

    @Test func anOptedInRepoRefusesAPRWithNoChecks() {
        // A PR with zero checks reaches Crow as checksState "" (GitHub's
        // statusCheckRollup is null). Nothing says which checks matter in a
        // repo without branch protection, so no checks is not green.
        let noChecks = Self.makePR(checksState: "")
        #expect(!AutoMergeController.atLeastOneCheckRan(pr: noChecks))
        #expect(!IssueTracker.shouldDirectMerge(
            pr: noChecks, session: makeSession(), mergeWithoutReview: true))
    }

    @Test func anOptedInRepoKeepsEveryOtherGate() {
        let failing: [(String, IssueTracker.ViewerPR)] = [
            ("checks pending", Self.makePR(checksState: "PENDING")),
            ("checks failing", Self.makePR(checksState: "FAILURE")),
            ("blocked", Self.makePR(mergeStateStatus: "BLOCKED")),
            ("behind", Self.makePR(mergeStateStatus: "BEHIND")),
            ("unstable", Self.makePR(mergeStateStatus: "UNSTABLE")),
            ("mergeable unknown", Self.makePR(mergeable: "UNKNOWN")),
            ("conflicting", Self.makePR(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY")),
            ("draft", Self.makePR(isDraft: true)),
            ("closed", Self.makePR(state: "CLOSED")),
            ("unlabeled", Self.makePR(labels: [])),
        ]
        for (name, pr) in failing {
            #expect(!IssueTracker.shouldDirectMerge(
                pr: pr, session: makeSession(), mergeWithoutReview: true),
                "\(name) must not merge even when opted in")
        }
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(), session: makeSession(autoMergeEnabledAt: Date()),
            mergeWithoutReview: true),
            "the one-shot guard still holds")
    }

    @Test func theOptInDoesNotRouteARepoThatAllowsOrHidesItsAutoMergePolicy() {
        // Repos that allow GitHub auto-merge keep the `--auto` path, and an
        // unknown policy is never treated as "forbidden".
        for allowed: Bool? in [true, nil] {
            #expect(!IssueTracker.shouldDirectMerge(
                pr: Self.makePR(repoAutoMergeAllowed: allowed), session: makeSession(),
                mergeWithoutReview: true))
        }
    }

    // MARK: - The opt-in hint

    @Test func greenButUnreviewedIsOnlyTheMissingReview() {
        let session = makeSession()
        #expect(AutoMergeController.isGreenButUnreviewed(
            pr: Self.makePR(), session: session, mergeWithoutReview: false))
        // Already opted in: nothing to suggest.
        #expect(!AutoMergeController.isGreenButUnreviewed(
            pr: Self.makePR(), session: session, mergeWithoutReview: true))
        // Still waiting on CI, or on a reviewer who asked for changes, or the
        // repo requires a review: the opt-in wouldn't merge it, so don't offer it.
        for pr in [
            Self.makePR(checksState: "PENDING"),
            Self.makePR(checksState: ""),
            Self.makePR(mergeStateStatus: "BLOCKED"),
            Self.makePR(reviewDecision: "REVIEW_REQUIRED"),
            Self.makePR(latestReviewStates: ["CHANGES_REQUESTED"]),
            Self.makePR(hasPendingReviewRequest: true),
            Self.makePR(reviewsFetched: false),
        ] {
            #expect(!AutoMergeController.isGreenButUnreviewed(
                pr: pr, session: session, mergeWithoutReview: false))
        }
    }

    @Test func theOptInCommandNamesTheClaimingWorkspaceAndKeepsItsList() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Other", alwaysInclude: ["other/*"]),
            WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/*"], mergeWithoutReviewRepos: ["acme/docs"]),
        ])
        #expect(AutoMergeController.mergeWithoutReviewOptInCommand(repo: "acme/tools", config: config)
            == "crow workspace edit --workspace Acme --merge-without-review-repo acme/docs "
            + "--merge-without-review-repo acme/tools")
    }

    @Test func theOptInCommandFallsBackToAPlaceholderWorkspace() {
        #expect(AutoMergeController.mergeWithoutReviewOptInCommand(repo: "acme/tools", config: nil)
            == "crow workspace edit --workspace <workspace> --merge-without-review-repo acme/tools")
        let spaced = AppConfig(workspaces: [WorkspaceInfo(name: "My Org", alwaysInclude: ["acme/tools"])])
        #expect(AutoMergeController.mergeWithoutReviewOptInCommand(repo: "acme/tools", config: spaced)
            == "crow workspace edit --workspace \"My Org\" --merge-without-review-repo acme/tools")
    }

    @Test func thePendingMessageOffersTheOptInOnOneLine() {
        let reason = IssueTracker.AutoMergeSkipReason.repoDisallowsAutoMergePending
        let command = "crow workspace edit --workspace Acme --merge-without-review-repo acme/tools"
        let state = reason.state(repo: "acme/tools", optInCommand: command)
        #expect(state?.phase == .stalled)
        #expect(state?.permanent == false)
        #expect(state?.reason == "repo-disallows-auto-merge-not-yet-mergeable")
        #expect(state?.message.hasSuffix(command) == true)
        #expect(state?.message.contains("unreviewed") == true)
        // One reason, not two: the approval clause is dropped when the opt-in
        // is offered (review of #1764).
        #expect(state?.message.contains("approved") == false)
        #expect(state?.message.contains("\n") == false)
    }

    @Test func thePendingMessageForAnOptedInRepoDropsTheApproval() {
        let state = IssueTracker.AutoMergeSkipReason.repoDisallowsAutoMergePending
            .state(repo: "acme/tools", mergesWithoutReview: true)
        #expect(state?.message.contains("once checks pass") == true)
        #expect(state?.message.contains("approved") == false)
        #expect(state?.message.contains("without a review") == true)
        #expect(state?.message.contains("pending review request") == true)
    }

    @Test func thePendingMessageIsUnchangedByDefault() {
        let state = IssueTracker.AutoMergeSkipReason.repoDisallowsAutoMergePending.state(repo: "acme/tools")
        #expect(state?.message == "acme/tools has GitHub's \"Allow auto-merge\" setting turned off, "
            + "so Crow will merge this PR itself once checks pass and it's approved.")
    }
}

// MARK: - Config matching

@Suite("AppConfig.mergesWithoutReview(repoSlug:) (CROW-1763)")
struct AppConfigMergesWithoutReviewTests {
    @Test func matchesExactAndGlobCaseInsensitivelyAcrossWorkspaces() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "A", mergeWithoutReviewRepos: ["Acme/Tools"]),
            WorkspaceInfo(name: "B", mergeWithoutReviewRepos: ["solo/*"]),
        ])
        #expect(config.mergesWithoutReview(repoSlug: "acme/tools"))
        #expect(config.mergesWithoutReview(repoSlug: "solo/anything"))
        #expect(!config.mergesWithoutReview(repoSlug: "acme/web"))
        #expect(!config.mergesWithoutReview(repoSlug: ""))
    }

    @Test func otherRepoListsDoNotOptARepoIn() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "A", alwaysInclude: ["acme/tools"], autoReviewRepos: ["acme/tools"]),
        ])
        #expect(!config.mergesWithoutReview(repoSlug: "acme/tools"))
    }
}

// MARK: - The watcher reads the opt-in

/// Drives `evaluateAutoMerge` for PRs that land on the pending verdict, so no
/// attempt `Task` is spawned and no backend is reached.
@Suite("Auto-merge watcher reads mergeWithoutReviewRepos (CROW-1763)")
@MainActor
struct AutoMergeWithoutReviewWatcherTests {
    private static func tempStore() -> JSONStore {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-merge-without-review-\(UUID().uuidString)")
        return JSONStore(directory: dir)
    }

    private func makeTracker(
        config: AppConfig?, pr: PRRecord
    ) -> (tracker: IssueTracker, session: Session, state: AppState) {
        let state = AppState()
        let session = Session(name: "feature/x", kind: .work)
        state.sessions = [session]
        state.links[session.id] = [
            SessionLink(sessionID: session.id, label: "PR #365", url: pr.url, linkType: .pr)
        ]
        let tracker = IssueTracker(
            appState: state, providerManager: ProviderManager(), store: Self.tempStore())
        tracker.autoMergeWatcherEnabledProvider = { true }
        tracker.mergeWithoutReviewConfigProvider = { config }
        return (tracker, session, state)
    }

    @Test func aGreenUnreviewedPRInAnUnlistedRepoNamesTheOptInCommand() {
        let pr = AutoMergeWithoutReviewPolicyTests.makePR()
        let config = AppConfig(workspaces: [WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/*"])])
        let (tracker, session, state) = makeTracker(config: config, pr: pr)

        let outcome = tracker.evaluateAutoMerge(session: session, byURL: [pr.url: pr])

        #expect(outcome.dispatch == .none)
        #expect(outcome.skip == "#365:repo-disallows-auto-merge-not-yet-mergeable")
        let message = state.autoMergeState[session.id]?.message ?? ""
        #expect(message.hasSuffix(
            "crow workspace edit --workspace Acme --merge-without-review-repo acme/tools"))
    }

    @Test func noProviderWiredMeansNoRepoIsOptedIn() {
        let pr = AutoMergeWithoutReviewPolicyTests.makePR()
        let (tracker, session, state) = makeTracker(config: nil, pr: pr)

        let outcome = tracker.evaluateAutoMerge(session: session, byURL: [pr.url: pr])

        #expect(outcome.dispatch == .none)
        #expect(state.autoMergeState[session.id]?.message.contains("<workspace>") == true)
    }

    @Test func aListedRepoStillWaitsForChecksAndSaysSo() {
        let pr = AutoMergeWithoutReviewPolicyTests.makePR(checksState: "PENDING")
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"]),
        ])
        let (tracker, session, state) = makeTracker(config: config, pr: pr)

        let outcome = tracker.evaluateAutoMerge(session: session, byURL: [pr.url: pr])

        #expect(outcome.dispatch == .none)
        let message = state.autoMergeState[session.id]?.message ?? ""
        #expect(message.contains("without a review"))
        #expect(!message.contains("crow workspace edit"))
    }

    @Test func aListedRepoWithNoChecksIsNotMerged() {
        let pr = AutoMergeWithoutReviewPolicyTests.makePR(checksState: "")
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/*"]),
        ])
        let (tracker, session, _) = makeTracker(config: config, pr: pr)

        let outcome = tracker.evaluateAutoMerge(session: session, byURL: [pr.url: pr])

        #expect(outcome.dispatch == .none)
        #expect(!tracker.autoMergeInFlight.contains(pr.url))
    }
}

// MARK: - reviewsFetched survives record merging and copying

@Suite("PRRecord.reviewsFetched is carried through merges and copies (CROW-1763)")
struct ReviewsFetchedPropagationTests {
    @Test func mergingAStaleRecordKeepsTheViewerRecordsReviews() {
        let viewer = AutoMergeWithoutReviewPolicyTests.makePR(reviewsFetched: true)
        let stale = AutoMergeWithoutReviewPolicyTests.makePR(reviewsFetched: false)
        #expect(IssueTracker.mergePRRecords(viewer, stale).reviewsFetched)
        #expect(IssueTracker.mergePRRecords(stale, viewer).reviewsFetched)
        #expect(!IssueTracker.mergePRRecords(stale, stale).reviewsFetched)
    }

    @Test func copyHelpersPreserveIt() {
        let pr = AutoMergeWithoutReviewPolicyTests.makePR(reviewsFetched: true)
        #expect(IssueTracker.withLabels(pr, labels: []).reviewsFetched)
        #expect(BoardPoller.withURL(pr, url: "https://github.com/acme/tools/pull/1").reviewsFetched)
    }
}
