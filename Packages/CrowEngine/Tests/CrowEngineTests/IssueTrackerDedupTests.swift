import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

@Suite("IssueTracker PR dedup")
struct IssueTrackerDedupTests {

    private func makeViewerPR(
        url: String,
        state: String,
        number: Int = 1,
        mergeable: String = "UNKNOWN",
        mergeStateStatus: String = "UNKNOWN",
        reviewDecision: String = "",
        isDraft: Bool = false,
        headRefName: String = "",
        headRefOid: String = "",
        baseRefName: String = "",
        repoNameWithOwner: String = "",
        labels: [LabelInfo] = [],
        linkedIssueReferences: [LinkedIssueRef] = [],
        checksState: String = "",
        failedCheckNames: [String] = [],
        latestReviewStates: [String] = [],
        lastChangesRequestedAt: Date? = nil,
        lastSubstantiveCommitAt: Date? = nil,
        changesRequestedReviewerLogins: [String] = [],
        pendingReviewerLogins: [String] = [],
        hasPendingReviewRequest: Bool = false,
        viewerLastReviewedAt: Date? = nil,
        updatedAt: Date? = nil,
        ciGatePresent: Bool = false,
        anyCheckPending: Bool = false,
        hasNonGateTerminalNonSuccess: Bool = false,
        reviewingBy: String? = nil,
        reviewingStatus: ReviewingLabel.Running? = nil
    ) -> IssueTracker.ViewerPR {
        IssueTracker.ViewerPR(
            number: number,
            url: url,
            state: state,
            mergeable: mergeable,
            mergeStateStatus: mergeStateStatus,
            reviewDecision: reviewDecision,
            isDraft: isDraft,
            headRefName: headRefName,
            headRefOid: headRefOid,
            baseRefName: baseRefName,
            repoNameWithOwner: repoNameWithOwner,
            labels: labels,
            linkedIssueReferences: linkedIssueReferences,
            checksState: checksState,
            failedCheckNames: failedCheckNames,
            latestReviewStates: latestReviewStates,
            lastChangesRequestedAt: lastChangesRequestedAt,
            lastSubstantiveCommitAt: lastSubstantiveCommitAt,
            changesRequestedReviewerLogins: changesRequestedReviewerLogins,
            pendingReviewerLogins: pendingReviewerLogins,
            hasPendingReviewRequest: hasPendingReviewRequest,
            viewerLastReviewedAt: viewerLastReviewedAt,
            updatedAt: updatedAt,
            ciGatePresent: ciGatePresent,
            anyCheckPending: anyCheckPending,
            hasNonGateTerminalNonSuccess: hasNonGateTerminalNonSuccess,
            reviewingBy: reviewingBy,
            reviewingStatus: reviewingStatus
        )
    }

    @Test func collapsesExactDuplicates() {
        let url = "https://github.com/corveil/crow/pull/201"
        let prs = [
            makeViewerPR(url: url, state: "OPEN"),
            makeViewerPR(url: url, state: "OPEN"),
        ]
        let deduped = IssueTracker.dedupedByURL(prs)
        #expect(deduped.count == 1)
        #expect(deduped[0].url == url)
    }

    @Test func mergedBeatsOpenRegardlessOfOrder() {
        let url = "https://github.com/corveil/crow/pull/201"
        let open = makeViewerPR(url: url, state: "OPEN")
        let merged = makeViewerPR(url: url, state: "MERGED")

        let openFirst = IssueTracker.dedupedByURL([open, merged])
        let mergedFirst = IssueTracker.dedupedByURL([merged, open])

        #expect(openFirst.count == 1)
        #expect(openFirst[0].state == "MERGED")
        #expect(mergedFirst.count == 1)
        #expect(mergedFirst[0].state == "MERGED")
    }

    @Test func mergedWinnerBackfillsEmptyFieldsFromOpenLoser() {
        let url = "https://github.com/corveil/crow/pull/201"
        let open = makeViewerPR(
            url: url,
            state: "OPEN",
            reviewDecision: "APPROVED",
            headRefName: "feature/x",
            baseRefName: "main",
            repoNameWithOwner: "corveil/crow",
            checksState: "SUCCESS",
            failedCheckNames: ["noop"],
            latestReviewStates: ["APPROVED"]
        )
        let merged = makeViewerPR(url: url, state: "MERGED")

        let result = IssueTracker.dedupedByURL([open, merged])
        #expect(result.count == 1)
        let pr = result[0]
        #expect(pr.state == "MERGED")
        #expect(pr.reviewDecision == "APPROVED")
        #expect(pr.headRefName == "feature/x")
        #expect(pr.baseRefName == "main")
        #expect(pr.repoNameWithOwner == "corveil/crow")
        #expect(pr.checksState == "SUCCESS")
        #expect(pr.failedCheckNames == ["noop"])
        #expect(pr.latestReviewStates == ["APPROVED"])
    }

    @Test func mergedWinsThreeWay() {
        let url = "https://github.com/corveil/crow/pull/201"
        let prs = [
            makeViewerPR(url: url, state: "OPEN"),
            makeViewerPR(url: url, state: "CLOSED"),
            makeViewerPR(url: url, state: "MERGED"),
        ]
        let result = IssueTracker.dedupedByURL(prs)
        #expect(result.count == 1)
        #expect(result[0].state == "MERGED")
    }

    @Test func preservesFirstSeenOrderAcrossDistinctURLs() {
        let a = makeViewerPR(url: "https://example/a", state: "OPEN", number: 1)
        let b = makeViewerPR(url: "https://example/b", state: "OPEN", number: 2)
        let c = makeViewerPR(url: "https://example/c", state: "OPEN", number: 3)

        let result = IssueTracker.dedupedByURL([a, b, c])
        #expect(result.map(\.url) == ["https://example/a", "https://example/b", "https://example/c"])
    }

    @Test func dictionaryUniquingWithMergeRecordsDoesNotTrap() {
        // Guard for the belt-and-suspenders call sites at
        // applyPRStatuses / autoCompleteFinishedSessions. If a future
        // refactor regresses dedup at the assembly site, these call sites
        // must still tolerate duplicates instead of trapping.
        let url = "https://github.com/corveil/crow/pull/201"
        let prs = [
            makeViewerPR(url: url, state: "OPEN"),
            makeViewerPR(url: url, state: "MERGED"),
        ]
        let byURL = Dictionary(
            prs.map { ($0.url, $0) },
            uniquingKeysWith: IssueTracker.mergePRRecords
        )
        #expect(byURL.count == 1)
        #expect(byURL[url]?.state == "MERGED")
    }

    // MARK: - CROW-508 timestamp propagation

    @Test func mergePRRecordsPrefersWinnerLastChangesRequestedAt() {
        // Winner is whichever has the higher-rank state (MERGED beats OPEN).
        // Forward its lastChangesRequestedAt; fall back to loser's only when
        // winner's is nil so the stateless "needs refine" rule never loses
        // the anchor timestamp during merge.
        let url = "https://github.com/corveil/crow/pull/201"
        let openTs = Date(timeIntervalSince1970: 1_700_000_000)
        let mergedTs = Date(timeIntervalSince1970: 1_700_001_000)
        let open = makeViewerPR(url: url, state: "OPEN", lastChangesRequestedAt: openTs)
        let merged = makeViewerPR(url: url, state: "MERGED", lastChangesRequestedAt: mergedTs)
        #expect(IssueTracker.mergePRRecords(open, merged).lastChangesRequestedAt == mergedTs)
        #expect(IssueTracker.mergePRRecords(merged, open).lastChangesRequestedAt == mergedTs)
    }

    @Test func mergePRRecordsBackfillsLastChangesRequestedAtWhenWinnerLacks() {
        let url = "https://github.com/corveil/crow/pull/201"
        let openTs = Date(timeIntervalSince1970: 1_700_000_000)
        let open = makeViewerPR(url: url, state: "OPEN", lastChangesRequestedAt: openTs)
        let mergedNoTs = makeViewerPR(url: url, state: "MERGED")
        #expect(IssueTracker.mergePRRecords(open, mergedNoTs).lastChangesRequestedAt == openTs)
    }

    @Test func mergePRRecordsBackfillsLastSubstantiveCommitAtWhenWinnerLacks() {
        let url = "https://github.com/corveil/crow/pull/201"
        let openTs = Date(timeIntervalSince1970: 1_700_000_000)
        let open = makeViewerPR(url: url, state: "OPEN", lastSubstantiveCommitAt: openTs)
        let mergedNoTs = makeViewerPR(url: url, state: "MERGED")
        #expect(IssueTracker.mergePRRecords(open, mergedNoTs).lastSubstantiveCommitAt == openTs)
    }

    // MARK: - #838 label union: a merge must never drop a label GitHub reports

    private static let crowMerge = LabelInfo(name: "crow:merge", color: "0E8A16")
    private static let docs = LabelInfo(name: "documentation", color: "ffffff")
    private static let ciFull = LabelInfo(name: "ci:full", color: "0E8A16")

    private func hasCrowMerge(_ pr: IssueTracker.ViewerPR) -> Bool {
        pr.labels.contains { $0.name.caseInsensitiveCompare("crow:merge") == .orderedSame }
    }

    @Test func mergePRRecordsUnionsLabelsSoWinnerCannotShadowFreshLabel() {
        // The regression the old `winner.labels.isEmpty ? loser : winner`
        // caused: the higher-rank winner carries a stale, NON-empty label set
        // (just `documentation`) while the loser carries the freshly added
        // `crow:merge`. One-side-wins dropped it; the union must keep it.
        let url = "https://github.com/corveil/crow/pull/836"
        let staleWinner = makeViewerPR(url: url, state: "MERGED", labels: [Self.docs])
        let freshLoser = makeViewerPR(url: url, state: "OPEN", labels: [Self.crowMerge])
        #expect(hasCrowMerge(IssueTracker.mergePRRecords(staleWinner, freshLoser)))
        // Order-independent: same result whichever side is passed first.
        #expect(hasCrowMerge(IssueTracker.mergePRRecords(freshLoser, staleWinner)))
    }

    @Test func mergePRRecordsBackfillsLabelsFromEitherSide() {
        // Symmetric empty cases the union must still satisfy: a stale record
        // with no labels (the pre-#838 stale-PR query) must not erase the
        // fresh label on the other record, regardless of merge order.
        let url = "https://github.com/corveil/crow/pull/836"
        let labeled = makeViewerPR(url: url, state: "OPEN", labels: [Self.crowMerge])
        let empty = makeViewerPR(url: url, state: "MERGED", labels: [])
        #expect(hasCrowMerge(IssueTracker.mergePRRecords(labeled, empty)))
        #expect(hasCrowMerge(IssueTracker.mergePRRecords(empty, labeled)))
    }

    @Test func mergePRRecordsDeduplicatesLabelsAcrossRecords() {
        // Both records carry the label (case-differing): the union collapses
        // to a single entry, matching the case-insensitive `crow:merge` rule.
        let url = "https://github.com/corveil/crow/pull/836"
        let a = makeViewerPR(url: url, state: "OPEN", labels: [Self.crowMerge, Self.docs])
        let b = makeViewerPR(url: url, state: "MERGED", labels: [LabelInfo(name: "Crow:Merge", color: nil)])
        let merged = IssueTracker.mergePRRecords(a, b)
        let crowMergeCount = merged.labels.filter {
            $0.name.caseInsensitiveCompare("crow:merge") == .orderedSame
        }.count
        #expect(crowMergeCount == 1)
        #expect(merged.labels.count == 2) // crow:merge + documentation, no dup
    }

    @Test func dedupedByURLUnionsLabelsAndReviewerFields() {
        // End-to-end assembly guard: the same PR arriving once from the
        // open-viewer query (fields present) and once from the stale path
        // (fields empty — that query selects neither labels nor reviewer
        // identity) must dedupe to a single record that still reports all of
        // them.
        //
        // Reachable whenever the session's stored `.pr` link URL isn't
        // byte-identical to GitHub's canonical form — `collectStalePRURLs`
        // excludes open PRs by exact string compare while `prStates` returns
        // the canonical URL — so it repeats on every poll for that session
        // rather than being a one-poll blip.
        //
        // Each field here is one shipped bug: `labels` blinded the auto-merge
        // watcher (#838), and the three reviewer fields blinded the
        // auto-re-request watcher on their first cut (review of #930). Extend
        // this when `PRRecord` grows — the initializer defaults mean an
        // omission in `mergePRRecords` compiles silently.
        let url = "https://github.com/corveil/crow/pull/836"
        let stamp = Date(timeIntervalSince1970: 1780740000)
        let viewer = makeViewerPR(
            url: url, state: "OPEN", labels: [Self.crowMerge],
            changesRequestedReviewerLogins: ["dgershman"],
            pendingReviewerLogins: ["someoneelse"],
            hasPendingReviewRequest: true,
            updatedAt: stamp,
            ciGatePresent: true,
            anyCheckPending: true,
            hasNonGateTerminalNonSuccess: true)
        let stale = makeViewerPR(
            url: url, state: "MERGED", labels: [],
            viewerLastReviewedAt: stamp)
        let deduped = IssueTracker.dedupedByURL([viewer, stale])
        #expect(deduped.count == 1)
        #expect(hasCrowMerge(deduped[0]))
        // Without these, the watcher skips with `.noReviewers` and the PR is
        // never re-requested — the CROW-921 dead-end, reintroduced.
        #expect(deduped[0].changesRequestedReviewerLogins == ["dgershman"])
        #expect(deduped[0].pendingReviewerLogins == ["someoneelse"])
        #expect(deduped[0].hasPendingReviewRequest)
        // CROW-3716 (review of #1300): the three CI-Gate flags arrive only from
        // the viewer record (the loser on state rank here). Dropping them makes
        // the merged record read as outside the convention and as a settled
        // real failure (anyCheckPending false ⇒ an in-flight sibling red
        // chased). They must survive the merge.
        #expect(deduped[0].ciGatePresent)
        #expect(deduped[0].anyCheckPending)
        #expect(deduped[0].hasNonGateTerminalNonSuccess)
        // CROW-945. `viewerLastReviewedAt` arrives ONLY from the stale record
        // (the viewer-PR query never selects it) and the stale record wins the
        // state rank here, so both merge directions have to carry it — dropping
        // it stops review rounds closing, which is the whole bug.
        #expect(deduped[0].viewerLastReviewedAt == stamp)
        // `updatedAt` arrives only from the viewer record, i.e. the loser.
        // It was silently dropped before CROW-945.
        #expect(deduped[0].updatedAt == stamp)
    }

    @Test func mergedInFlightSiblingFailureStaysPendingThroughBuildPRStatus() {
        // CROW-3716 (review of #1300), end to end: the in-flight sibling-failure
        // record the poll actually stores is the *merged* one. Reproduce the
        // review's probe — a convention PR whose viewer record has all three
        // flags set and a failed sibling, deduped against a stale record — and
        // confirm the projection off the merged record still suppresses it.
        let url = "https://github.com/corveil/crow/pull/836"
        let viewer = makeViewerPR(
            url: url, state: "OPEN", labels: [Self.crowMerge, Self.ciFull],
            checksState: "FAILURE", failedCheckNames: ["Lint", "CI Gate"],
            ciGatePresent: true, anyCheckPending: true, hasNonGateTerminalNonSuccess: true)
        let stale = makeViewerPR(url: url, state: "OPEN")
        for pair in [[viewer, stale], [stale, viewer]] {
            let deduped = IssueTracker.dedupedByURL(pair)
            #expect(deduped.count == 1)
            let status = IssueTracker.buildPRStatus(from: deduped[0])
            // Not `.failing`, and the convention is still recognised.
            #expect(status.checksPass == .pending)
            #expect(status.failedCheckNames.isEmpty)
            #expect(status.usesCIGate)
        }
    }

    @Test func mergePRRecordsCarriesReviewerFieldsFromEitherSide() {
        // The stale record wins the state rank here (MERGED > OPEN), so the
        // fields have to be backfilled *from the loser* — the direction the
        // omission actually broke.
        let url = "https://github.com/corveil/crow/pull/836"
        let viewer = makeViewerPR(
            url: url, state: "OPEN",
            changesRequestedReviewerLogins: ["a"],
            pendingReviewerLogins: ["b"],
            hasPendingReviewRequest: true)
        let stale = makeViewerPR(url: url, state: "MERGED")

        for merged in [
            IssueTracker.mergePRRecords(viewer, stale),
            IssueTracker.mergePRRecords(stale, viewer),
        ] {
            #expect(merged.changesRequestedReviewerLogins == ["a"])
            #expect(merged.pendingReviewerLogins == ["b"])
            #expect(merged.hasPendingReviewRequest)
        }
    }

    @Test func theApproversSurviveEveryRecordCopy() {
        // Dropped, a stale approval reads as having nobody to ask (crow#1973).
        let url = "https://github.com/corveil/crow/pull/836"
        let viewer = IssueTracker.ViewerPR(number: 836, url: url, state: "OPEN", approvedReviewerLogins: ["a", "b"])
        let stale = makeViewerPR(url: url, state: "MERGED")
        #expect(IssueTracker.mergePRRecords(viewer, stale).approvedReviewerLogins == ["a", "b"])
        #expect(IssueTracker.mergePRRecords(stale, viewer).approvedReviewerLogins == ["a", "b"])
        #expect(IssueTracker.withLabels(viewer, labels: []).approvedReviewerLogins == ["a", "b"])
        #expect(BoardPoller.withURL(viewer, url: "https://example.com/1").approvedReviewerLogins == ["a", "b"])
    }

    @Test func aPopulatedWinnerIsNotOverwrittenByAnEmptyLoser() {
        // The reverse guard: backfill must not clobber real data with the
        // stale query's blanks.
        let url = "https://github.com/corveil/crow/pull/836"
        let winner = makeViewerPR(
            url: url, state: "MERGED",
            changesRequestedReviewerLogins: ["a"],
            pendingReviewerLogins: ["b"],
            hasPendingReviewRequest: true)
        let loser = makeViewerPR(url: url, state: "OPEN")
        let merged = IssueTracker.mergePRRecords(winner, loser)
        #expect(merged.changesRequestedReviewerLogins == ["a"])
        #expect(merged.pendingReviewerLogins == ["b"])
        #expect(merged.hasPendingReviewRequest)
    }

    @Test func mergePRRecordsKeepsReviewingByOnlyWhileTheLabelSurvives() {
        let url = "https://github.com/corveil/crow/pull/1310"
        let label = LabelInfo(name: "crow:reviewing", color: "FBCA04")
        let labeled = makeViewerPR(url: url, state: "OPEN", labels: [label], reviewingBy: "ada")
        let stale = makeViewerPR(url: url, state: "MERGED")
        for merged in [
            IssueTracker.mergePRRecords(labeled, stale),
            IssueTracker.mergePRRecords(stale, labeled),
        ] {
            #expect(merged.reviewingBy == "ada")
        }
        let leftover = makeViewerPR(url: url, state: "OPEN", reviewingBy: "ada")
        #expect(IssueTracker.mergePRRecords(leftover, stale).reviewingBy == nil)
        #expect(IssueTracker.withLabels(labeled, labels: []).reviewingBy == nil)

        // The status that replaced the label needs none (crow#1975).
        let running = ReviewingLabel.Running(reviewer: "ada", prURL: url, machine: "m1")
        let status = makeViewerPR(url: url, state: "OPEN", reviewingStatus: running)
        #expect(IssueTracker.mergePRRecords(status, stale).reviewingStatus == running)
        #expect(IssueTracker.mergePRRecords(stale, status).reviewingStatus == running)
        #expect(IssueTracker.withLabels(status, labels: []).reviewingStatus == running)
    }
}
