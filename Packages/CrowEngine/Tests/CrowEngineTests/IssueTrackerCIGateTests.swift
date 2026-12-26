import Foundation
import Testing
import CrowCore
@testable import CrowProvider
@testable import CrowEngine

/// CROW-3716 / ADR 0082 — Crow must understand corveil/corveil's fail-closed
/// `CI Gate`:
///   * `buildPRStatus` must not report an *expected* `CI Gate` red as failing,
///     so the `.checksFailing` transition (and its notification /
///     respond-to-failed-checks dispatch) never fires on a pre-approval or
///     in-flight PR (point 4); and
///   * the auto-merge watcher must treat `CI Gate` like any required check —
///     never direct-merging while it's red/pending, and never bailing on the
///     native path (point 3).
@Suite("IssueTracker CI Gate awareness (CROW-3716)")
struct IssueTrackerCIGateTests {

    private static let crowMergeLabel = LabelInfo(name: "crow:merge", color: "1D76DB")
    private static let ciFullLabel = LabelInfo(name: "ci:full", color: "0E8A16")

    private func makePR(
        state: String = "OPEN",
        mergeable: String = "MERGEABLE",
        mergeStateStatus: String = "CLEAN",
        reviewDecision: String = "APPROVED",
        isDraft: Bool = false,
        checksState: String = "SUCCESS",
        failedCheckNames: [String] = [],
        labels: [LabelInfo] = [],
        ciGatePresent: Bool = true,
        anyCheckPending: Bool = false,
        hasNonGateTerminalNonSuccess: Bool = false,
        repoAutoMergeAllowed: Bool? = false
    ) -> IssueTracker.ViewerPR {
        IssueTracker.ViewerPR(
            number: 1,
            url: "https://github.com/corveil/corveil/pull/1",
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
            failedCheckNames: failedCheckNames,
            latestReviewStates: ["APPROVED"],
            repoAutoMergeAllowed: repoAutoMergeAllowed,
            ciGatePresent: ciGatePresent,
            anyCheckPending: anyCheckPending,
            hasNonGateTerminalNonSuccess: hasNonGateTerminalNonSuccess
        )
    }

    private func makeSession(autoMergeEnabledAt: Date? = nil) -> Session {
        Session(id: UUID(), name: "session", autoMergeEnabledAt: autoMergeEnabledAt)
    }

    // MARK: - Point 4: buildPRStatus does not chase an expected CI Gate red

    @Test func preApprovalCIGateRedIsNotFailing() {
        // ci:full absent ⇒ the fail-closed gate is red "on purpose". Report it
        // as not-yet-run, not a regression.
        let status = IssueTracker.buildPRStatus(from: makePR(
            checksState: "FAILURE", failedCheckNames: ["CI Gate"], labels: []))
        #expect(status.checksPass != .failing)
        #expect(status.checksPass == .unknown)
        #expect(status.failedCheckNames.isEmpty)
        #expect(status.usesCIGate)
    }

    @Test func inFlightCIGateRedReadsAsPending() {
        // ci:full present, suite still running: don't act — acting cancels the
        // run about to go green.
        let status = IssueTracker.buildPRStatus(from: makePR(
            checksState: "FAILURE", failedCheckNames: ["CI Gate"],
            labels: [Self.ciFullLabel], anyCheckPending: true))
        #expect(status.checksPass == .pending)
        #expect(status.failedCheckNames.isEmpty)
    }

    @Test func realGatedFailureIsFailing() {
        // ci:full present, run settled, a gated job failed with its own red —
        // the one state where the gate red is real.
        let status = IssueTracker.buildPRStatus(from: makePR(
            checksState: "FAILURE",
            failedCheckNames: ["Test (PostgreSQL)", "CI Gate"],
            labels: [Self.ciFullLabel, Self.crowMergeLabel],
            hasNonGateTerminalNonSuccess: true))
        #expect(status.checksPass == .failing)
        #expect(status.failedCheckNames == ["Test (PostgreSQL)", "CI Gate"])
    }

    @Test func inFlightSiblingFailureStaysPending() {
        // Review of #1300 (Red): a fast worker (Lint) is already FAILURE while
        // another is still running. The run has NOT settled, so the PR must read
        // pending — reacting now would cancel the suite about to finish. This is
        // true whether or not the stale CI Gate is still in the rollup.
        for failed in [["Lint"], ["Lint", "CI Gate"]] {
            let status = IssueTracker.buildPRStatus(from: makePR(
                checksState: "FAILURE",
                failedCheckNames: failed,
                labels: [Self.ciFullLabel],
                anyCheckPending: true,
                hasNonGateTerminalNonSuccess: true))
            #expect(status.checksPass == .pending, "failed=\(failed)")
            #expect(status.failedCheckNames.isEmpty, "failed=\(failed)")
        }
    }

    @Test func settledTimedOutGatedJobIsFailing() {
        // Review of #1300 (Yellow): a gated job hit timeout-minutes ⇒ conclusion
        // TIMED_OUT, which never enters failedCheckNames (FAILURE-only). Once the
        // run settles, only `CI Gate` is named, but the terminal non-success
        // sibling corroborates it as a real failure rather than a stale red.
        let status = IssueTracker.buildPRStatus(from: makePR(
            checksState: "FAILURE",
            failedCheckNames: ["CI Gate"],
            labels: [Self.ciFullLabel, Self.crowMergeLabel],
            anyCheckPending: false,
            hasNonGateTerminalNonSuccess: true))
        #expect(status.checksPass == .failing)
        #expect(status.failedCheckNames == ["CI Gate"])
    }

    @Test func nonConventionRepoIsUnaffected() {
        // No `CI Gate` check ⇒ identical to the pre-CROW-3716 behaviour: a
        // failing check is failing, and the PR does not read as using the
        // convention.
        let status = IssueTracker.buildPRStatus(from: makePR(
            checksState: "FAILURE", failedCheckNames: ["lint"], ciGatePresent: false))
        #expect(status.checksPass == .failing)
        #expect(status.failedCheckNames == ["lint"])
        #expect(!status.usesCIGate)
    }

    // MARK: - Point 4 end-to-end: the .checksFailing transition is suppressed

    @Test func expectedCIGateRedFiresNoChecksFailingTransition() {
        let sessionID = UUID()
        let prURL = "https://github.com/corveil/corveil/pull/1"
        // Was pending, now the (expected) pre-approval CI Gate red.
        let before = IssueTracker.buildPRStatus(from: makePR(checksState: "PENDING"))
        let after = IssueTracker.buildPRStatus(from: makePR(
            checksState: "FAILURE", failedCheckNames: ["CI Gate"], labels: []))
        let transitions = PRStatus.transitions(
            from: before, to: after, sessionID: sessionID, prURL: prURL, prNumber: 1)
        #expect(transitions.isEmpty)
    }

    @Test func inFlightSiblingFailureFiresNoChecksFailingTransition() {
        // Review of #1300 (Red), end to end: a sibling worker failing mid-run
        // must not produce a .checksFailing transition (which would notify and
        // dispatch respond-to-failed-checks).
        let sessionID = UUID()
        let prURL = "https://github.com/corveil/corveil/pull/1"
        let before = IssueTracker.buildPRStatus(from: makePR(
            checksState: "PENDING", labels: [Self.ciFullLabel], anyCheckPending: true))
        let after = IssueTracker.buildPRStatus(from: makePR(
            checksState: "FAILURE",
            failedCheckNames: ["Lint"],
            labels: [Self.ciFullLabel],
            anyCheckPending: true,
            hasNonGateTerminalNonSuccess: true))
        let transitions = PRStatus.transitions(
            from: before, to: after, sessionID: sessionID, prURL: prURL, prNumber: 1)
        #expect(transitions.isEmpty)
    }

    @Test func realGatedFailureFiresChecksFailingTransition() {
        let sessionID = UUID()
        let prURL = "https://github.com/corveil/corveil/pull/1"
        let before = IssueTracker.buildPRStatus(from: makePR(checksState: "PENDING"))
        let after = IssueTracker.buildPRStatus(from: makePR(
            checksState: "FAILURE",
            failedCheckNames: ["Test (PostgreSQL)", "CI Gate"],
            labels: [Self.ciFullLabel],
            hasNonGateTerminalNonSuccess: true))
        let transitions = PRStatus.transitions(
            from: before, to: after, sessionID: sessionID, prURL: prURL, prNumber: 1)
        #expect(transitions.count == 1)
        #expect(transitions.first?.kind == .checksFailing)
        #expect(transitions.first?.failedCheckNames == ["Test (PostgreSQL)", "CI Gate"])
    }

    // MARK: - Point 3: the auto-merge watcher waits for CI Gate green

    @Test func neverDirectMergesWhileCIGateIsPending() {
        // ci:full + crow:merge + approved, but the gate is still running: Crow
        // must NOT merge before `CI Gate` has run on the current SHA.
        let pr = makePR(
            checksState: "PENDING",
            labels: [Self.crowMergeLabel, Self.ciFullLabel],
            anyCheckPending: true)
        #expect(!IssueTracker.shouldDirectMerge(pr: pr, session: makeSession()))
    }

    @Test func neverDirectMergesWhileCIGateIsRed() {
        let pr = makePR(
            mergeStateStatus: "BLOCKED",
            checksState: "FAILURE",
            failedCheckNames: ["CI Gate"],
            labels: [Self.crowMergeLabel, Self.ciFullLabel])
        #expect(!IssueTracker.shouldDirectMerge(pr: pr, session: makeSession()))
    }

    @Test func directMergesOnceCIGateIsGreen() {
        // SUCCESS + CLEAN + APPROVED on a repo that forbids GitHub auto-merge:
        // the gate is green on the current tip, so Crow may merge.
        let pr = makePR(labels: [Self.crowMergeLabel, Self.ciFullLabel])
        #expect(IssueTracker.shouldDirectMerge(pr: pr, session: makeSession()))
    }

    @Test func nativeAutoMergeEnablesWhileCIGatePendingRatherThanBailing() {
        // The native path hands the PR to GitHub's queue and lets GitHub enforce
        // `CI Gate` — so Crow stays eligible to enable auto-merge even while the
        // gate is pending, instead of concluding "no required check / not
        // passing" and bailing (CROW-3716 point 3a).
        let pr = makePR(
            mergeStateStatus: "BLOCKED",
            checksState: "PENDING",
            labels: [Self.crowMergeLabel, Self.ciFullLabel],
            anyCheckPending: true)
        #expect(IssueTracker.shouldAttemptAutoMerge(pr: pr, session: makeSession()))
    }

    // MARK: - CROW-1454: superseded runs on the same head

    /// A `ci:full` PR's rollup as GitHub returns it: `CI Gate` reds and
    /// cancelled jobs from superseded runs, and the latest run of every check
    /// green. GitHub's aggregate `state` is still FAILURE.
    private func parsedRollup(
        _ runs: [(String, String, String)], labels: [String] = ["ci:full"]
    ) throws -> IssueTracker.ViewerPR {
        let contexts: [[String: Any]] = runs.map { name, conclusion, startedAt in
            ["__typename": "CheckRun", "name": name, "conclusion": conclusion,
             "status": "COMPLETED", "startedAt": startedAt,
             "checkSuite": ["workflowRun": ["workflow": ["name": "Tests"]]]]
        }
        let node: [String: Any] = [
            "number": 1, "url": "https://github.com/corveil/corveil/pull/1", "state": "OPEN",
            "mergeable": "MERGEABLE", "mergeStateStatus": "BLOCKED", "reviewDecision": "APPROVED",
            "repository": ["nameWithOwner": "corveil/corveil"],
            "labels": ["nodes": labels.map { ["name": $0, "color": "0E8A16"] }],
            "statusCheckRollup": ["state": "FAILURE", "contexts": ["nodes": contexts]],
        ]
        return try #require(GitHubCodeBackend.parsePRNode(node))
    }

    @Test func supersededCIGateRedsDoNotReadAsFailing() throws {
        let pr = try parsedRollup([
            ("CI Gate", "FAILURE", "2026-11-13T02:33:18Z"),
            ("CI Gate", "FAILURE", "2026-11-13T02:35:39Z"),
            ("CI Gate", "SUCCESS", "2026-11-13T02:45:00Z"),
            ("CI Gate", "SUCCESS", "2026-11-13T05:30:39Z"),
            ("Lint", "CANCELLED", "2026-11-13T02:31:51Z"),
            ("Quick checks", "CANCELLED", "2026-11-13T02:31:51Z"),
            ("Test (PostgreSQL)", "CANCELLED", "2026-11-13T02:32:01Z"),
            ("Test (PostgreSQL)", "CANCELLED", "2026-11-13T02:33:23Z"),
            ("Lint", "SUCCESS", "2026-11-13T05:20:02Z"),
            ("Quick checks", "SUCCESS", "2026-11-13T05:20:02Z"),
            ("Test (PostgreSQL)", "SUCCESS", "2026-11-13T05:20:11Z"),
        ])
        let status = IssueTracker.buildPRStatus(from: pr)
        // `.failing` is what fires respond-to-failed-checks. The latest run of
        // everything passed, so it's a pass, not "No checks" (CROW-1675).
        #expect(status.checksPass == .passing)
        #expect(status.failedCheckNames.isEmpty)
    }

    // MARK: - CROW-1675: PR-level rollup FAILURE, latest gate SUCCESS

    /// corveil/corveil#5909: three fail-closed `CI Gate` reds before `ci:full`,
    /// then the full suite and the latest `CI Gate` green. GitHub's PR-level
    /// rollup is still FAILURE.
    @Test func supersededPreLabelGateRedsWithLatestGateGreenReadPassing() throws {
        let pr = try parsedRollup([
            ("CI Gate", "FAILURE", "2026-12-08T17:35:10Z"),
            ("Test (PostgreSQL)", "SKIPPED", "2026-12-08T17:35:02Z"),
            ("CI Gate", "FAILURE", "2026-12-08T17:36:12Z"),
            ("Test (PostgreSQL)", "SKIPPED", "2026-12-08T17:36:03Z"),
            ("CI Gate", "FAILURE", "2026-12-08T17:37:20Z"),
            ("Test (PostgreSQL)", "SKIPPED", "2026-12-08T17:37:11Z"),
            ("Lint", "SUCCESS", "2026-12-08T17:40:05Z"),
            ("UI Type Check", "SUCCESS", "2026-12-08T17:40:05Z"),
            ("Test (PostgreSQL)", "SUCCESS", "2026-12-08T17:40:09Z"),
            ("CI Gate", "SUCCESS", "2026-12-08T17:56:01Z"),
        ])
        #expect(pr.checksState == "SUCCESS")
        let status = IssueTracker.buildPRStatus(from: pr)
        #expect(status.checksPass == .passing)
        #expect(status.failedCheckNames.isEmpty)
    }

    /// Before `ci:full` the workers skip and the fail-closed gate is the latest
    /// red. That's "not run yet": neither passing nor failing, so
    /// respond-to-failed-checks stays quiet.
    @Test func preFullSuiteGateRedIsStillNotFailing() throws {
        let pr = try parsedRollup([
            ("Test (PostgreSQL)", "SKIPPED", "2026-12-08T17:35:02Z"),
            ("Lint", "SKIPPED", "2026-12-08T17:35:02Z"),
            ("CI Gate", "FAILURE", "2026-12-08T17:35:10Z"),
        ], labels: [])
        #expect(pr.checksState == "FAILURE")
        let status = IssueTracker.buildPRStatus(from: pr)
        #expect(status.checksPass == .unknown)
        #expect(status.failedCheckNames.isEmpty)
    }

    /// A real failure in the latest run still reads failing, with the
    /// superseded pre-label reds around it.
    @Test func latestWorkerRedAfterSupersededGateRedsStillReadsFailing() throws {
        let pr = try parsedRollup([
            ("CI Gate", "FAILURE", "2026-12-08T17:35:10Z"),
            ("Test (PostgreSQL)", "SKIPPED", "2026-12-08T17:35:02Z"),
            ("Lint", "SUCCESS", "2026-12-08T17:40:05Z"),
            ("Test (PostgreSQL)", "FAILURE", "2026-12-08T17:40:09Z"),
            ("CI Gate", "FAILURE", "2026-12-08T17:56:01Z"),
        ])
        #expect(pr.checksState == "FAILURE")
        let status = IssueTracker.buildPRStatus(from: pr)
        #expect(status.checksPass == .failing)
        #expect(status.failedCheckNames == ["Test (PostgreSQL)", "CI Gate"])
    }

    @Test func latestCIGateAndGatedJobRedStillReadAsFailing() throws {
        let pr = try parsedRollup([
            ("CI Gate", "SUCCESS", "2026-11-13T02:45:00Z"),
            ("Test (PostgreSQL)", "SUCCESS", "2026-11-13T02:40:00Z"),
            ("CI Gate", "FAILURE", "2026-11-13T05:30:39Z"),
            ("Test (PostgreSQL)", "FAILURE", "2026-11-13T05:20:11Z"),
        ])
        let status = IssueTracker.buildPRStatus(from: pr)
        #expect(status.checksPass == .failing)
        #expect(status.failedCheckNames == ["CI Gate", "Test (PostgreSQL)"])
    }

    // MARK: - The CI chip's facts (crow#2007)

    @Test func anUnlabeledPRWaitsForTheLabelOnlyWhenNothingElseIsRed() throws {
        let gateOnly = try parsedRollup([
            ("Lint", "SKIPPED", "2026-12-08T17:35:02Z"), ("CI Gate", "FAILURE", "2026-12-08T17:35:10Z"),
        ], labels: [])
        #expect(IssueTracker.buildPRStatus(from: gateOnly).awaitsFullSuite)
        #expect(IssueTracker.buildPRStatus(from: gateOnly).fullSuite == nil)

        let otherRed = try parsedRollup([
            ("Quick checks", "FAILURE", "2026-12-08T17:35:02Z"), ("CI Gate", "FAILURE", "2026-12-08T17:35:10Z"),
        ], labels: [])
        #expect(!IssueTracker.buildPRStatus(from: otherRed).awaitsFullSuite)
        #expect(IssueTracker.buildPRStatus(from: otherRed).checksPass == .failing)
        // No checks at all isn't the label's doing.
        #expect(!IssueTracker.buildPRStatus(from: makePR(checksState: "")).awaitsFullSuite)
    }

    @Test func aLabeledPRReportsItsSuite() throws {
        func suite(_ runs: [(String, String, String)]) throws -> PRStatus.FullSuiteState? {
            IssueTracker.buildPRStatus(from: try parsedRollup(runs)).fullSuite
        }
        let early = "2026-12-08T17:35:02Z", late = "2026-12-08T17:56:01Z"
        #expect(try suite([("Test", "SUCCESS", early), ("CI Gate", "SUCCESS", late)]) == .passed)
        #expect(try suite([("Test", "FAILURE", early), ("CI Gate", "FAILURE", late)]) == .failed)
        // The red from before the label, with no run since.
        #expect(try suite([("Test", "SKIPPED", early), ("CI Gate", "FAILURE", late)]) == .pending)
        // A red check outside the suite doesn't fail it.
        #expect(try suite([("Deploy preview", "FAILURE", early), ("CI Gate", "SUCCESS", late)]) == .passed)
        // A cancelled run is no result, whatever its jobs say.
        #expect(try suite([("Test", "FAILURE", early), ("CI Gate", "CANCELLED", late)]) == .pending)
    }

    @Test func aLabeledPRWithAPendingCheckIsRunning() {
        let label = [LabelInfo(name: "CI:Full", color: nil)]
        for state in ["PENDING", "FAILURE"] {
            let pr = makePR(checksState: state, failedCheckNames: state == "FAILURE" ? ["CI Gate"] : [],
                            labels: label, anyCheckPending: true)
            #expect(IssueTracker.buildPRStatus(from: pr).fullSuite == .running)
        }
        // Labeled before any check exists.
        let bare = makePR(checksState: "", labels: label, ciGatePresent: false)
        #expect(IssueTracker.buildPRStatus(from: bare).fullSuite == .pending)
    }
}
