import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// CROW-1767: in a repo a workspace lists in `selfReviewRepos`, Crow reviews
/// the PRs its own work sessions open and holds the direct merge until that
/// review's `crow/review` status passes on the head.
///
/// Before this, a repo on a merge-without-review list (CROW-1763) merged a
/// green PR with nothing reviewing it, and a PR whose self-review hadn't
/// started had no `crow/review` status at all, so `checksState == "SUCCESS"`
/// couldn't hold it.
@Suite("Self-review gates the direct merge (CROW-1767)")
struct SelfReviewMergeGatePolicyTests {

    static func makePR(
        reviewDecision: String = "",
        latestReviewStates: [String] = [],
        checksState: String = "SUCCESS",
        selfReviewState: SelfReviewState = .missing,
        selfReviewAt: Date? = nil,
        headRefOid: String = "abc1234",
        repo: String = "acme/tools"
    ) -> IssueTracker.ViewerPR {
        let base = AutoMergeWithoutReviewPolicyTests.makePR(
            reviewDecision: reviewDecision, checksState: checksState,
            latestReviewStates: latestReviewStates, repo: repo)
        return PRRecord(
            number: base.number, url: base.url, state: base.state, mergeable: base.mergeable,
            mergeStateStatus: base.mergeStateStatus, reviewDecision: base.reviewDecision,
            isDraft: base.isDraft, headRefName: base.headRefName, headRefOid: headRefOid,
            baseRefName: base.baseRefName, repoNameWithOwner: base.repoNameWithOwner,
            labels: base.labels, checksState: base.checksState,
            latestReviewStates: base.latestReviewStates, reviewsFetched: base.reviewsFetched,
            repoAutoMergeAllowed: base.repoAutoMergeAllowed, selfReviewState: selfReviewState,
            selfReviewAt: selfReviewAt)
    }

    private let session = Session(id: UUID(), name: "session")

    // MARK: - The gate

    @Test func aMissingSelfReviewHoldsAGreenPR() {
        // The race the ticket names: CI went green before the review started.
        let pr = Self.makePR(selfReviewState: .missing)
        #expect(!IssueTracker.shouldDirectMerge(
            pr: pr, session: session, mergeWithoutReview: true, selfReview: true))
    }

    @Test func aPendingSelfReviewHolds() {
        // On GitHub a pending status also keeps the rollup PENDING. The gate
        // refuses on the status itself too, so it doesn't lean on that.
        for checks in ["PENDING", "SUCCESS"] {
            let pr = Self.makePR(checksState: checks, selfReviewState: .pending)
            #expect(!IssueTracker.shouldDirectMerge(
                pr: pr, session: session, mergeWithoutReview: true, selfReview: true))
        }
    }

    @Test func aFailingSelfReviewHolds() {
        for checks in ["FAILURE", "SUCCESS"] {
            let pr = Self.makePR(checksState: checks, selfReviewState: .failing)
            #expect(!IssueTracker.shouldDirectMerge(
                pr: pr, session: session, mergeWithoutReview: true, selfReview: true))
        }
    }

    @Test func aPassingSelfReviewMerges() {
        let pr = Self.makePR(selfReviewState: .passing)
        #expect(IssueTracker.shouldDirectMerge(
            pr: pr, session: session, mergeWithoutReview: true, selfReview: true))
        #expect(IssueTracker.directMergeGatesPass(
            pr: pr, session: session, mergeWithoutReview: true, selfReview: true))
    }

    @Test func aPassingSelfReviewKeepsEveryOtherGate() {
        // It replaces the missing human review, nothing else.
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(checksState: "PENDING", selfReviewState: .passing),
            session: session, mergeWithoutReview: true, selfReview: true))
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(reviewDecision: "CHANGES_REQUESTED", selfReviewState: .passing),
            session: session, mergeWithoutReview: true, selfReview: true))
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(selfReviewState: .passing),
            session: session, mergeWithoutReview: false, selfReview: true),
            "without merge-without-review, an approval is still required")
    }

    @Test func aRepoThatDoesNotSelfReviewIsUnchanged() {
        // CROW-1763's gate: no `crow/review` exists or is expected.
        #expect(IssueTracker.shouldDirectMerge(
            pr: Self.makePR(selfReviewState: .missing),
            session: session, mergeWithoutReview: true, selfReview: false))
        #expect(IssueTracker.shouldDirectMerge(
            pr: Self.makePR(selfReviewState: .missing),
            session: session, mergeWithoutReview: true))
        #expect(!IssueTracker.shouldDirectMerge(
            pr: Self.makePR(selfReviewState: .missing),
            session: session, mergeWithoutReview: false, selfReview: false))
    }

    @Test func theApprovedPathIsUnchanged() {
        let approved = Self.makePR(
            reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"], selfReviewState: .missing)
        #expect(IssueTracker.shouldDirectMerge(
            pr: approved, session: session, mergeWithoutReview: true, selfReview: true))
        #expect(IssueTracker.shouldDirectMerge(
            pr: approved, session: session, mergeWithoutReview: false, selfReview: true))
    }

    // MARK: - The pending message

    @Test func theHoldIsNamedOnlyWhereTheGateApplies() {
        let missing = Self.makePR(selfReviewState: .missing)
        #expect(AutoMergeController.pendingSelfReviewHold(
            pr: missing, mergeWithoutReview: true, selfReview: true) == .missing)
        #expect(AutoMergeController.pendingSelfReviewHold(
            pr: missing, mergeWithoutReview: false, selfReview: true) == nil)
        #expect(AutoMergeController.pendingSelfReviewHold(
            pr: missing, mergeWithoutReview: true, selfReview: false) == nil)
        #expect(AutoMergeController.pendingSelfReviewHold(
            pr: Self.makePR(selfReviewState: .passing), mergeWithoutReview: true, selfReview: true) == nil)
        #expect(AutoMergeController.pendingSelfReviewHold(
            pr: Self.makePR(reviewDecision: "APPROVED", selfReviewState: .failing),
            mergeWithoutReview: true, selfReview: true) == nil)
    }

    @Test func thePendingMessageSaysWhichSelfReviewStateHolds() {
        let reason = IssueTracker.AutoMergeSkipReason.repoDisallowsAutoMergePending
        let expected: [(SelfReviewState, String)] = [
            (.missing, "no self-review has reported on this commit yet"),
            (.pending, "the self-review of this commit is still running"),
            (.failing, "the self-review requested changes"),
        ]
        for (hold, phrase) in expected {
            let state = reason.state(repo: "acme/tools", mergesWithoutReview: true, selfReviewHold: hold)
            let message = state?.message ?? ""
            #expect(message.contains("Held on crow/review"))
            #expect(message.contains(phrase))
            #expect(message.contains("once checks pass and Crow's self-review passes"))
            #expect(!message.contains("\n"))
            #expect(state?.phase == .stalled)
            #expect(state?.permanent == false)
        }
    }

    @Test func thePendingMessageWithoutAHoldIsCROW1763s() {
        let state = IssueTracker.AutoMergeSkipReason.repoDisallowsAutoMergePending
            .state(repo: "acme/tools", mergesWithoutReview: true)
        #expect(state?.message.contains("crow/review") == false)
        #expect(state?.message.contains("without a review") == true)
    }

    // MARK: - Review sessions never merge

    @Test func reviewSessionsAreNotAutoMergeCandidates() {
        #expect(AutoMergeController.sessionEligibleForAutoMerge(Session(name: "w", kind: .work)))
        #expect(AutoMergeController.sessionEligibleForAutoMerge(Session(name: "j", kind: .job)))
        #expect(!AutoMergeController.sessionEligibleForAutoMerge(Session(name: "r", kind: .review)))
        #expect(!AutoMergeController.sessionEligibleForAutoMerge(Session(name: "m", kind: .manager)))
    }

    // MARK: - The record keeps the status

    @Test func mergingRecordsKeepsTheStatusOnlyForTheSameHead() {
        let viewer = Self.makePR(selfReviewState: .missing)
        let stale = Self.makePR(selfReviewState: .passing)
        #expect(IssueTracker.mergePRRecords(viewer, stale).selfReviewState == .passing)
        #expect(IssueTracker.mergePRRecords(stale, viewer).selfReviewState == .passing)
        // A status belongs to one commit: an older head's pass never opens the
        // gate for a newer one.
        let olderHead = Self.makePR(selfReviewState: .passing, headRefOid: "old0000")
        #expect(IssueTracker.mergePRRecords(viewer, olderHead).selfReviewState == .missing)
    }

    @Test func mergingRecordsKeepsTheStatusTimeWithItsState() {
        // CROW-1770: the time travels with the state it times, under the same
        // same-head rule, so rule 4 of `decideReviewCompletions` never pairs
        // one record's verdict with another's timestamp.
        let setAt = Date(timeIntervalSince1970: 1_800_000_000)
        let viewer = Self.makePR(selfReviewState: .missing)
        let stale = Self.makePR(selfReviewState: .passing, selfReviewAt: setAt)
        #expect(IssueTracker.mergePRRecords(viewer, stale).selfReviewAt == setAt)
        #expect(IssueTracker.mergePRRecords(stale, viewer).selfReviewAt == setAt)
        let olderHead = Self.makePR(selfReviewState: .passing, selfReviewAt: setAt, headRefOid: "old0000")
        #expect(IssueTracker.mergePRRecords(viewer, olderHead).selfReviewAt == nil)
    }

    @Test func copyHelpersPreserveTheStatus() {
        let setAt = Date(timeIntervalSince1970: 1_800_000_000)
        let pr = Self.makePR(selfReviewState: .failing, selfReviewAt: setAt)
        #expect(IssueTracker.withLabels(pr, labels: []).selfReviewState == .failing)
        #expect(BoardPoller.withURL(pr, url: "https://github.com/acme/tools/pull/1").selfReviewState == .failing)
        #expect(IssueTracker.withLabels(pr, labels: []).selfReviewAt == setAt)
        #expect(BoardPoller.withURL(pr, url: "https://github.com/acme/tools/pull/1").selfReviewAt == setAt)
    }

    // MARK: - PRStatus

    @Test func aLoneSelfReviewRedIsNotFailingCI() {
        // The parser keeps `crow/review` out of `failedCheckNames`, so a rollup
        // that is red only because of it has no failed check names.
        let pr = Self.makePR(checksState: "FAILURE", selfReviewState: .failing)
        let status = IssueTracker.buildPRStatus(from: pr)
        #expect(status.checksPass == .unknown)
        #expect(status.selfReviewState == .failing)
        let transitions = PRStatus.transitions(
            from: nil, to: status, sessionID: UUID(), prURL: pr.url, prNumber: pr.number)
        #expect(transitions.map(\.kind) == [.selfReviewFailed])
    }
}

/// The watcher reads `selfReviewRepos` and names the hold on the PR's chip.
@Suite("Auto-merge watcher reads selfReviewRepos (CROW-1767)")
@MainActor
struct SelfReviewMergeGateWatcherTests {
    private static func tempStore() -> JSONStore {
        JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-self-review-gate-\(UUID().uuidString)"))
    }

    private func evaluate(
        _ pr: PRRecord, config: AppConfig, kind: SessionKind = .work
    ) -> (outcome: AutoMergeController.AutoMergeOutcome, message: String?, tracker: IssueTracker) {
        let state = AppState()
        let session = Session(name: "feature/x", kind: kind)
        state.sessions = [session]
        state.links[session.id] = [
            SessionLink(sessionID: session.id, label: "PR #365", url: pr.url, linkType: .pr)
        ]
        let tracker = IssueTracker(appState: state, providerManager: ProviderManager(), store: Self.tempStore())
        tracker.autoMergeWatcherEnabledProvider = { true }
        tracker.mergeWithoutReviewConfigProvider = { config }
        let outcome = tracker.evaluateAutoMerge(session: session, byURL: [pr.url: pr])
        return (outcome, state.autoMergeState[session.id]?.message, tracker)
    }

    private static let selfReviewing = AppConfig(workspaces: [
        WorkspaceInfo(
            name: "Solo", mergeWithoutReviewRepos: ["acme/tools"], selfReviewRepos: ["acme/*"]),
    ])

    @Test func aGreenPRWithNoSelfReviewWaitsAndSaysSo() {
        let pr = SelfReviewMergeGatePolicyTests.makePR(selfReviewState: .missing)
        let (outcome, message, tracker) = evaluate(pr, config: Self.selfReviewing)
        #expect(outcome.dispatch == .none)
        #expect(outcome.skip == "#365:repo-disallows-auto-merge-not-yet-mergeable")
        #expect(message?.contains("no self-review has reported on this commit yet") == true)
        #expect(!tracker.autoMergeInFlight.contains(pr.url))
    }

    @Test func aFailingSelfReviewWaitsAndSaysSo() {
        let pr = SelfReviewMergeGatePolicyTests.makePR(checksState: "FAILURE", selfReviewState: .failing)
        let (outcome, message, _) = evaluate(pr, config: Self.selfReviewing)
        #expect(outcome.dispatch == .none)
        #expect(message?.contains("the self-review requested changes") == true)
    }

    @Test func aRepoThatOnlyMergesWithoutReviewSaysNothingAboutCrowReview() {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Solo", mergeWithoutReviewRepos: ["acme/tools"]),
        ])
        let pr = SelfReviewMergeGatePolicyTests.makePR(checksState: "PENDING", selfReviewState: .missing)
        let (outcome, message, _) = evaluate(pr, config: config)
        #expect(outcome.dispatch == .none)
        #expect(message?.contains("crow/review") == false)
    }
}

// MARK: - Kickoff

@Suite("Self-review kickoff candidates (CROW-1767)")
struct SelfReviewKickoffTests {
    static let url = "https://github.com/acme/tools/pull/365"

    static func pr(
        url: String = url, repo: String = "acme/tools", state: String = "OPEN",
        isDraft: Bool = false, head: String = "abc1234", selfReview: SelfReviewState = .missing
    ) -> PRRecord {
        PRRecord(
            number: Int(url.split(separator: "/").last ?? "") ?? 0, url: url, state: state,
            isDraft: isDraft, headRefOid: head, repoNameWithOwner: repo, selfReviewState: selfReview)
    }

    private static func optedIn(_ repo: String) -> Bool {
        AppConfig(workspaces: [WorkspaceInfo(name: "Solo", selfReviewRepos: ["acme/*"])])
            .selfReviews(repoSlug: repo)
    }

    @Test func yourOwnPRInAnOptedInRepoStarts() {
        let candidates = SelfReviewKickoff.candidates(
            viewerPRs: [Self.pr()], workSessionPRURLs: [Self.url], selfReviews: Self.optedIn)
        #expect(candidates == [SelfReviewKickoff.Candidate(
            id: "github:acme/tools#365", url: Self.url, repo: "acme/tools", headRefOid: "abc1234")])
    }

    @Test func aRepoThatIsNotOptedInDoesNotStart() {
        let other = "https://github.com/other/app/pull/9"
        let candidates = SelfReviewKickoff.candidates(
            viewerPRs: [Self.pr(url: other, repo: "other/app")],
            workSessionPRURLs: [other], selfReviews: Self.optedIn)
        #expect(candidates.isEmpty)
    }

    @Test func aPRNoWorkSessionOpenedDoesNotStart() {
        let candidates = SelfReviewKickoff.candidates(
            viewerPRs: [Self.pr()], workSessionPRURLs: [], selfReviews: Self.optedIn)
        #expect(candidates.isEmpty)
    }

    @Test func draftsClosedPRsAndUnknownHeadsDoNotStart() {
        for pr in [Self.pr(isDraft: true), Self.pr(state: "MERGED"), Self.pr(state: "CLOSED"), Self.pr(head: "")] {
            #expect(SelfReviewKickoff.candidates(
                viewerPRs: [pr], workSessionPRURLs: [Self.url], selfReviews: Self.optedIn).isEmpty)
        }
    }

    @Test func aHeadWithAVerdictIsNotReviewedAgain() {
        // A restart forgets the queue's dedup; the status on the head doesn't.
        for done in [SelfReviewState.passing, .failing] {
            #expect(SelfReviewKickoff.candidates(
                viewerPRs: [Self.pr(selfReview: done)], workSessionPRURLs: [Self.url],
                selfReviews: Self.optedIn).isEmpty)
        }
        // A pending one may be a review that died: `createReviewSession`
        // decides, reusing a live round on the same head.
        #expect(SelfReviewKickoff.candidates(
            viewerPRs: [Self.pr(selfReview: .pending)], workSessionPRURLs: [Self.url],
            selfReviews: Self.optedIn).count == 1)
    }

    @Test func aGitLabMRIsNotSelfReviewed() {
        let mr = "https://gitlab.example.com/acme/tools/-/merge_requests/4"
        #expect(SelfReviewKickoff.candidates(
            viewerPRs: [Self.pr(url: mr)], workSessionPRURLs: [mr], selfReviews: { _ in true }).isEmpty)
    }

    @Test func onlyLiveWorkSessionsCount() {
        let work = Session(name: "work", kind: .work)
        let review = Session(name: "review", kind: .review)
        let done = Session(name: "done", status: .completed, kind: .work)
        let job = Session(name: "job", kind: .job)
        let links: [UUID: [SessionLink]] = [
            work.id: [SessionLink(sessionID: work.id, label: "PR", url: "https://x/a/b/pull/1", linkType: .pr)],
            review.id: [SessionLink(sessionID: review.id, label: "PR", url: "https://x/a/b/pull/2", linkType: .pr)],
            done.id: [SessionLink(sessionID: done.id, label: "PR", url: "https://x/a/b/pull/3", linkType: .pr)],
            job.id: [SessionLink(sessionID: job.id, label: "PR", url: "https://x/a/b/pull/4", linkType: .pr)],
        ]
        let urls = SelfReviewKickoff.workSessionPRURLs(
            sessions: [work, review, done, job], links: { links[$0] ?? [] })
        #expect(urls == ["https://x/a/b/pull/1"])
    }
}

/// The tracker hands the daemon candidates from the viewer's own PRs only.
@Suite("IssueTracker.onSelfReviewCandidates (CROW-1767)")
@MainActor
struct SelfReviewKickoffTrackerTests {
    private static func tempStore() -> JSONStore {
        JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-self-review-kickoff-\(UUID().uuidString)"))
    }

    private static func fetch(viewerPRs: [PRRecord], stalePRs: [PRRecord]) -> BoardPoller.BoardPollFetch {
        BoardPoller.BoardPollFetch(
            issues: [], doneCount: 0,
            ghResult: BoardPoller.ConsolidatedGitHubResponse(
                openIssues: [], closedIssues: [], closedTotalCount: 0,
                viewerPRs: viewerPRs, reviewRequests: [], reviewedPRs: [],
                viewerLogin: "me", rateLimit: nil),
            githubEvents: [],
            staleFetch: .init(prs: stalePRs, complete: true))
    }

    @Test func onlyTheViewersOwnPRsInOptedInReposAreCandidates() {
        let mine = SelfReviewKickoffTests.pr()
        let notOptedURL = "https://github.com/other/app/pull/9"
        let notOpted = SelfReviewKickoffTests.pr(url: notOptedURL, repo: "other/app")
        // Someone else's PR, linked to a work session here, reaches the tracker
        // only through the stale-PR query.
        let theirsURL = "https://github.com/acme/tools/pull/400"
        let theirs = SelfReviewKickoffTests.pr(url: theirsURL)

        let state = AppState()
        let sessions = [mine.url, notOptedURL, theirsURL].map { _ in Session(name: "work", kind: .work) }
        state.sessions = sessions
        for (session, url) in zip(sessions, [mine.url, notOptedURL, theirsURL]) {
            state.links[session.id] = [SessionLink(sessionID: session.id, label: "PR", url: url, linkType: .pr)]
        }
        let tracker = IssueTracker(appState: state, providerManager: ProviderManager(), store: Self.tempStore())
        var received: [[SelfReviewKickoff.Candidate]] = []
        tracker.onSelfReviewCandidates = { received.append($0) }

        tracker.applyFetchedBoard(
            Self.fetch(viewerPRs: [mine, notOpted], stalePRs: [theirs]),
            config: AppConfig(workspaces: [WorkspaceInfo(name: "Solo", selfReviewRepos: ["acme/*"])]))

        #expect(received.count == 1)
        #expect(received.first?.map(\.url) == [mine.url])
    }
}

// MARK: - Auto-respond

/// Only `provider` and `cliName` are read by the prompt builder.
private struct SelfReviewFakeGitHub: CodeBackend {
    let provider: Provider = .github
    let cliName = "gh"
    let capabilities: Set<CodeCapability> = []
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
}

@Suite("Auto-respond to a failing self-review (CROW-1767)")
@MainActor
struct SelfReviewAutoRespondTests {
    final class Box: @unchecked Sendable { var delivered: [String] = [] }

    private func coordinator(
        respondToChangesRequested: Bool, respondToFailedChecks: Bool = true, kind: SessionKind = .work
    ) -> (AutoRespondCoordinator, Session, Box) {
        let appState = AppState()
        let session = Session(name: "work", kind: kind)
        appState.sessions = [session]
        let terminal = SessionTerminal(sessionID: session.id, name: "Claude", cwd: "/work", isManaged: true)
        appState.terminals[session.id] = [terminal]
        appState.terminalReadiness[terminal.id] = .agentLaunched
        appState.hookState(for: session.id).activityState = .idle
        let box = Box()
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: {
                AutoRespondSettings(
                    respondToChangesRequested: respondToChangesRequested,
                    respondToFailedChecks: respondToFailedChecks)
            },
            delivery: .init(
                canSend: { _ in true },
                deliver: { _, text in box.delivered.append(text) },
                paneCommand: { _ in "claude" }))
        return (coordinator, session, box)
    }

    private func transition(_ session: Session) -> PRStatusTransition {
        PRStatusTransition(
            kind: .selfReviewFailed, sessionID: session.id,
            prURL: SelfReviewKickoffTests.url, prNumber: 365, headSha: "abc1234def5678")
    }

    @Test func itRidesTheChangesRequestedToggle() {
        let (on, session, box) = coordinator(respondToChangesRequested: true, respondToFailedChecks: false)
        on.handle([transition(session)])
        #expect(box.delivered.count == 1)

        let (off, offSession, offBox) = coordinator(respondToChangesRequested: false, respondToFailedChecks: true)
        off.handle([transition(offSession)])
        #expect(offBox.delivered.isEmpty)
    }

    @Test func aReviewSessionIsNeverPrompted() {
        let (coordinator, session, box) = coordinator(respondToChangesRequested: true, kind: .review)
        coordinator.handle([transition(session)])
        #expect(box.delivered.isEmpty)
    }

    @Test func thePromptPointsAtTheSelfReviewAndAsksForAPush() {
        let prompt = AutoRespondPrompts.build(
            for: PRStatusTransition(
                kind: .selfReviewFailed, sessionID: UUID(),
                prURL: SelfReviewKickoffTests.url, prNumber: 365, headSha: "abc1234def5678"),
            codeBackend: SelfReviewFakeGitHub())
        #expect(prompt.contains("Crow's self-review of PR #365"))
        #expect(prompt.contains("`crow/review` status is failing on abc1234def56"))
        #expect(prompt.contains("gh pr view \(SelfReviewKickoffTests.url) --json state,body,reviews"))
        #expect(prompt.contains("**Recommendation:** Request Changes"))
        #expect(prompt.contains("Address every finding in code"))
        #expect(prompt.contains("reply on the PR with evidence"))
        #expect(prompt.contains("starts a fresh self-review of the new head"))
        // Nobody to re-request: the reviewer is your own account.
        #expect(!prompt.contains("--add-reviewer"))
        #expect(prompt.hasSuffix("\n"))
        #expect(!prompt.dropLast().contains("\n"))
    }
}
