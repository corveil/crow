import Foundation
import Testing
@testable import CrowCore

@Suite("Review history (crow#1912)")
struct ReviewHistoryTests {
    private func url(_ number: Int, _ repo: String = "acme/api") -> String { "https://github.com/\(repo)/pull/\(number)" }

    private func attribution(_ number: Int, _ state: String, mergedAt: Date? = nil) -> PRSessionAttribution {
        PRSessionAttribution(
            prURL: url(number), repoNameWithOwner: "acme/api", prNumber: number, sessionIDs: [],
            state: state, mergedAt: mergedAt, firstSeenAt: .distantPast, updatedAt: .distantPast)
    }

    @Test func mostReviewRoundsFirstThenFixRoundsThenUnknownLast() {
        let list = ReviewHistory(
            history: [
                url(1): PRRoundHistory(reviewRounds: 2),
                url(2): PRRoundHistory(reviewRounds: 9),
                url(3): PRRoundHistory(reviewRounds: 2, fixVerdicts: ["a"]),
                url(4): PRRoundHistory(workTurns: ["s": 3]),
                url(5): PRRoundHistory(reviewRounds: 2),
                url(6, "acme/aaa"): PRRoundHistory(reviewRounds: 2),
            ],
            // Only in the round budget's record: counted before the history was.
            ledgers: [url(7): ReviewRoundLedger(started: 4), url(8): ReviewRoundLedger(started: 0)],
            attributions: [:])
        #expect(list.prs.map(\.number) == [2, 7, 3, 6, 5, 1, 4])
    }

    @Test func theSummaryIsOverPRsWithARecordedCount() {
        let list = ReviewHistory(
            history: [
                url(1): PRRoundHistory(reviewRounds: 1), url(2): PRRoundHistory(reviewRounds: 3),
                url(3): PRRoundHistory(reviewRounds: 4), url(4): PRRoundHistory(reviewRounds: 23),
                url(5): PRRoundHistory(workTurns: ["s": 3]),
            ], ledgers: [:], attributions: [:])
        #expect(list.prs.count == 5)
        #expect(list.summary == ReviewHistory.Summary(
            reviewedPRs: 4, medianReviewRounds: 3.5, longLoopPRs: 2, longLoopRounds: 4))

        let empty = ReviewHistory(history: [:], ledgers: [:], attributions: [:])
        #expect(empty.prs.isEmpty)
        #expect(empty.summary.medianReviewRounds == nil)
    }

    @Test func anUnknownIsAnExplicitNullNeverZero() throws {
        let list = ReviewHistory(history: [:], ledgers: [url(1): ReviewRoundLedger(started: 2)], attributions: [:])
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(list)) as? [String: Any])
        let row = try #require((json["prs"] as? [[String: Any]])?.first)
        #expect(row["review_rounds"] as? Int == 2)
        #expect(row["repo"] as? String == "acme/api")
        for key in ["fix_rounds", "review_turns", "work_turns", "state", "merged_at_millis"] {
            #expect(row[key] is NSNull, "\(key) should be null")
        }
    }

    @Test func stateIsWhatCrowLastSawAndAFinishedOneWins() {
        let merged = Date(timeIntervalSince1970: 1_797_000_000)
        let history = Dictionary(uniqueKeysWithValues: (1...6).map { (url($0), PRRoundHistory(reviewRounds: 10 - $0)) })
        let list = ReviewHistory(
            history: history, ledgers: [:],
            attributions: [
                url(1): attribution(1, "MERGED", mergedAt: merged), url(2): attribution(2, "CLOSED"),
                url(3): attribution(3, "OPEN"), url(4): attribution(4, "OPEN"),
            ],
            live: [url(4): PRStatus(isOpen: false), url(5): PRStatus(isOpen: true)])
        #expect(list.prs.map(\.state) == [.merged, .closed, .open, .closed, .open, nil])
        #expect(list.prs[0].mergedAtMillis == 1_797_000_000_000)
        #expect(list.prs[2].mergedAtMillis == nil)
        #expect(ReviewHistory.state(attribution: attribution(1, "OPEN"), live: PRStatus(mergeable: .merged)) == .merged)
    }

    @Test func theFlagIsRegisteredGlobalAndOff() {
        let spec = ExperimentSpec.reviewsHistory
        #expect(ExperimentRegistry.spec("reviews.history") == spec)
        #expect(spec.scope == .global)
        #expect(spec.issue == 1912)
        #expect(!ExperimentFlags.isOn(spec, in: AppConfig()))
    }
}
