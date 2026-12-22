import Foundation
import Testing
@testable import CrowCore

@Suite("A PR's review and fix round history (crow#1911)")
struct PRRoundHistoryTests {
    private let at = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aVerdictCountsOnce() {
        var history = PRRoundHistory()
        #expect(history.fixRounds == nil)
        let changed1 = history.noteFix(.changesRequested(at: at))
        #expect(changed1)
        let changed2 = history.noteFix(.changesRequested(at: at))
        #expect(!changed2)
        let changed3 = history.noteFix(.changesRequested(at: at.addingTimeInterval(60)))
        #expect(changed3)
        let changed4 = history.noteFix(.selfReviewFailed(headSha: "aaa"))
        #expect(changed4)
        let changed5 = history.noteFix(.selfReviewFailed(headSha: "aaa"))
        #expect(!changed5)
        #expect(history.fixRounds == 3)
    }

    @Test func turnsAreReplacedPerSessionAndNeverGoDown() {
        var history = PRRoundHistory()
        let a = UUID(), b = UUID()
        let changed6 = history.noteTurns(4, sessionID: a, side: .work)
        #expect(changed6)
        let changed7 = history.noteTurns(4, sessionID: a, side: .work)
        #expect(!changed7)
        let changed8 = history.noteTurns(2, sessionID: a, side: .work)
        #expect(!changed8)
        let changed9 = history.noteTurns(6, sessionID: a, side: .work)
        #expect(changed9)
        let changed10 = history.noteTurns(3, sessionID: b, side: .work)
        #expect(changed10)
        let changed11 = history.noteTurns(0, sessionID: b, side: .review)
        #expect(!changed11)
        let summary = PRRoundSummary(history: history, ledger: nil)
        #expect(summary?.workTurns == 9)
        #expect(summary?.reviewTurns == nil)
    }

    /// The ledger starts over after its 90 days; the history goes on.
    @Test func reviewRoundsKeepCountingWhenTheLedgerStartsOver() {
        var history = PRRoundHistory()
        history.noteReviewRounds(before: 2, after: 3)
        #expect(history.reviewRounds == 3)
        history.noteReviewRounds(before: 0, after: 1)
        #expect(history.reviewRounds == 4)
        history.noteReviewRounds(before: 1, after: 1)
        #expect(history.reviewRounds == 4)
    }

    @Test func aSummaryLeavesUnknownCountsNil() {
        #expect(PRRoundSummary(history: nil, ledger: nil) == nil)
        #expect(PRRoundSummary(history: PRRoundHistory(), ledger: ReviewRoundLedger(started: 0)) == nil)
        let old = PRRoundSummary(history: nil, ledger: ReviewRoundLedger(started: 4))
        #expect(old?.reviewRounds == 4)
        #expect(old?.fixRounds == nil)
        #expect(old?.reviewTurns == nil)
        #expect(old?.workTurns == nil)
    }

    @Test func theVerdictAPRShowsNow() {
        let both = PRStatus(
            reviewStatus: .changesRequested, headSha: "abc", lastChangesRequestedAt: at, selfReviewState: .failing)
        #expect(PRFixVerdict(status: both) == .changesRequested(at: at))
        #expect(PRFixVerdict(status: PRStatus(headSha: "abc", selfReviewState: .failing))
            == .selfReviewFailed(headSha: "abc"))
        #expect(PRFixVerdict(status: PRStatus(reviewStatus: .approved, headSha: "abc")) == nil)
    }
}
