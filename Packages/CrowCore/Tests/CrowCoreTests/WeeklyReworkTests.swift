import Foundation
import Testing
@testable import CrowCore

// crow#1981: the scorecard's weekly PR counts. They used to be raised to a
// power inside a combined score; now they are only counted.

/// Fixed UTC ISO-8601 calendar so windowing is deterministic on any machine
/// (including Linux CI). Duplicated from EfficiencyScorecardTests, where the
/// helpers are file-private.
private let utc: Calendar = {
    var calendar = Calendar(identifier: .iso8601)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
    utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

/// The ISO week Monday 2026-07-13 00:00 UTC ..< Monday 2026-07-20 00:00 UTC.
private let week = DateInterval(start: date(2026, 7, 13, 0), end: date(2026, 7, 20, 0))

private func attribution(
    _ number: Int,
    state: String = "MERGED",
    mergedAt: Date? = nil,
    closedAt: Date? = nil,
    reverts: [PRRevertRecord]? = nil,
    regressionFixes: [RegressionFixRecord]? = nil
) -> PRSessionAttribution {
    PRSessionAttribution(
        prURL: "https://github.com/acme/app/pull/\(number)",
        repoNameWithOwner: "acme/app",
        prNumber: number,
        sessionIDs: [UUID()],
        state: state,
        mergedAt: mergedAt,
        firstSeenAt: date(2026, 7, 1),
        updatedAt: date(2026, 7, 15),
        closedAt: closedAt,
        reverts: reverts,
        regressionFixes: regressionFixes
    )
}

@Test func weeklyReworkOfAWeekWithNoMergesIsNeutral() {
    #expect(WeeklyRework(attributions: [], week: week) == .empty)
    #expect(WeeklyRework.empty.mergeRate == nil)

    // Merges in other weeks don't leak in, and the rate stays nil, not 0 or 1.
    let elsewhere = [attribution(1, mergedAt: date(2026, 7, 10)), attribution(2, mergedAt: week.end)]
    #expect(WeeklyRework(attributions: elsewhere, week: week) == .empty)
}

@Test func weeklyReworkOfABusyWeekIsItsMergeCount() {
    let merged = (1...70).map { attribution($0, mergedAt: week.start.addingTimeInterval(Double($0) * 3600)) }
    let rework = WeeklyRework(attributions: merged, week: week)
    #expect(rework == WeeklyRework(
        mergedCount: 70, closedWithoutMergeCount: 0, revertCount: 0, postMergeFixCount: 0))
    #expect(rework.mergeRate == 1)
}

@Test func weeklyReworkCountsARevertAndAFix() {
    let inWeek = date(2026, 7, 15)
    let rework = WeeklyRework(attributions: [
        attribution(1, mergedAt: inWeek, reverts: [
            PRRevertRecord(revertedCommitSHA: "aaaaaaa", revertCommitSHA: "bbbbbbb", detectedAt: inWeek)
        ]),
        // One PR, repaired by two commits: one PR needed a fix.
        attribution(2, mergedAt: inWeek, regressionFixes: [
            RegressionFixRecord(fixCommitSHA: "ccccccc", detectedAt: inWeek),
            RegressionFixRecord(fixCommitSHA: "ddddddd", detectedAt: inWeek)
        ]),
        attribution(3, mergedAt: inWeek, regressionFixes: [
            RegressionFixRecord(fixCommitSHA: "eeeeeee", detectedAt: week.end)
        ])
    ], week: week)
    #expect(rework == WeeklyRework(
        mergedCount: 3, closedWithoutMergeCount: 0, revertCount: 1, postMergeFixCount: 1))
}

// Half-open week membership matching the scorecard's bucketing, and
// current-state gating for merged vs. closed.
@Test func weeklyReworkWindowing() {
    let rework = WeeklyRework(attributions: [
        attribution(1, mergedAt: week.start, reverts: [
            PRRevertRecord(revertedCommitSHA: "in", revertCommitSHA: "r1", detectedAt: week.start),
            PRRevertRecord(revertedCommitSHA: "out", revertCommitSHA: "r2", detectedAt: week.end)
        ]),
        // Reopened-then-merged: a stale closedAt counts as merged only.
        attribution(2, mergedAt: date(2026, 7, 16), closedAt: date(2026, 7, 14)),
        attribution(3, state: "CLOSED", closedAt: date(2026, 7, 15))
    ], week: week)
    #expect(rework == WeeklyRework(
        mergedCount: 2, closedWithoutMergeCount: 1, revertCount: 1, postMergeFixCount: 0))
    #expect(rework.mergeRate == 2.0 / 3.0)
}
