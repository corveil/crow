import Foundation

// Putting an Inbox card away. Only the cards that are no session and have
// nothing to answer are dismissed this way: a merge alert, a failing job and a
// release record that can't be read. A session is set aside with a snooze.

/// What a dismissed card is about. Raw values are `inbox-dismiss`'s `kind`.
public enum InboxDismissKind: String, Codable, Sendable, CaseIterable {
    /// A repo whose merges cost more than usual (crow#1982), by `owner/name`.
    case mergeAlert = "merge_alert"
    /// A scheduled job that keeps failing (crow#1980), by its id.
    case failingJob = "failing_job"
    /// A release record that can't be read (crow#2017), by its id.
    case release

    /// The key the dismissal is stored under.
    public func key(_ id: String) -> String { rawValue + ":" + id.lowercased() }
}

/// One dismissed card. It hides what was there when it was dismissed, and
/// nothing that comes after.
public struct InboxDismissal: Codable, Sendable, Equatable {
    public var at: Date
    /// What the card said, for a kind whose card can come to say more: each
    /// alert's ``MergeNumbers/Alert/ids``, or why a record can't be read.
    /// Empty for a job, whose streak has a start.
    public var ids: [String]

    public init(at: Date, ids: [String] = []) {
        self.at = at
        self.ids = ids
    }

    /// Whether everything `ids` says was there when this was dismissed.
    public func covers(_ ids: [String]) -> Bool { !ids.isEmpty && Set(ids).isSubset(of: self.ids) }

    /// Whether `streak` is the one that was dismissed. A streak that fills the
    /// job's history loses its oldest failures, so its start moves past `at`
    /// with no success in between.
    public func covers(_ streak: JobFailureStreak) -> Bool { streak.since <= at || streak.fillsHistory }
}
