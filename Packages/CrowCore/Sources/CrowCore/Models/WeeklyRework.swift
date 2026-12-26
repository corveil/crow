import Foundation

/// What became of one scorecard week's PRs: merged, closed without merging,
/// reverted, or named by a later change as the cause of a regression. Rolled up
/// from the persisted PR attributions (#693/#694) for the whole machine, not
/// per session (CrowPersistence's `SessionReworkMetrics` is the per-session
/// counterpart).
///
/// Displayed, never graded, and never multiplied into anything. These counts
/// used to feed a combined score (#699). crow#1981 removed it, because no rule
/// tells a fix from ordinary follow-on work well enough to multiply by (ADR
/// 0008, crow#1981 addendum).
public struct WeeklyRework: Equatable, Sendable {
    /// PRs whose current state is MERGED with `mergedAt` in the week.
    public let mergedCount: Int
    /// PRs whose current state is CLOSED with `closedAt` in the week. A
    /// reopened-then-merged PR counts as merged, never closed.
    public let closedWithoutMergeCount: Int
    /// Reverts detected (`detectedAt`) in the week.
    public let revertCount: Int
    /// PRs that at least one landed commit named as a regression's cause,
    /// detected in the week. Counts the PRs that needed a fix, not the
    /// commits that fixed them, so a fix landed in five commits counts once.
    public let postMergeFixCount: Int

    /// merged / (merged + closed-without-merge); nil when the week resolved
    /// nothing, never a fake 0 or 1.
    public var mergeRate: Double? {
        let resolved = mergedCount + closedWithoutMergeCount
        guard resolved > 0 else { return nil }
        return Double(mergedCount) / Double(resolved)
    }

    public static let empty = WeeklyRework(
        mergedCount: 0,
        closedWithoutMergeCount: 0,
        revertCount: 0,
        postMergeFixCount: 0
    )

    public init(mergedCount: Int, closedWithoutMergeCount: Int, revertCount: Int, postMergeFixCount: Int) {
        self.mergedCount = mergedCount
        self.closedWithoutMergeCount = closedWithoutMergeCount
        self.revertCount = revertCount
        self.postMergeFixCount = postMergeFixCount
    }

    /// Membership is half-open (`>= start && < end`) to match
    /// `ScorecardModel`'s week bucketing. `DateInterval.contains` is
    /// end-inclusive and would count a Monday-00:00 event in two weeks.
    public init(attributions: [PRSessionAttribution], week: DateInterval) {
        func inWeek(_ date: Date?) -> Bool {
            guard let date else { return false }
            return date >= week.start && date < week.end
        }
        self.init(
            mergedCount: attributions.count { $0.state == "MERGED" && inWeek($0.mergedAt) },
            closedWithoutMergeCount: attributions.count { $0.state == "CLOSED" && inWeek($0.closedAt) },
            revertCount: attributions.reduce(0) { total, attribution in
                total + (attribution.reverts ?? []).count { inWeek($0.detectedAt) }
            },
            postMergeFixCount: attributions.count { attribution in
                (attribution.regressionFixes ?? []).contains { inWeek($0.detectedAt) }
            }
        )
    }
}
