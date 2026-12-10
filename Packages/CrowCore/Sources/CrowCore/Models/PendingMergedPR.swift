import Foundation

/// A PR Crow merged directly (**Merge PR**, CROW-1598) that no board poll has
/// confirmed yet (CROW-1602).
///
/// The merge marks the session's `PRStatus` merged at once, so every client
/// drops **Merge PR** without waiting for the 60s poll. A poll that started
/// before the merge still carries the PR as open and ready, and would put the
/// button back. While this mark stands, `applyPRStatuses` keeps the status
/// merged over a fetched record that says the PR is open. It drops the mark
/// when a record confirms the merge, when the session's PR link points at
/// another PR, when the PR comes back closed, or once ``holdWindow`` has
/// passed: an open record that late comes from a poll that started after the
/// merge, so it wins.
public struct PendingMergedPR: Sendable, Equatable {
    /// The PR that was merged. A session relinked to another PR drops the mark.
    public let prURL: String
    /// When the host accepted the merge.
    public let mergedAt: Date

    /// How long an open record is read as stale. A board fetch takes 5–10s on
    /// a 60s cadence and GitHub's read-after-write lag is seconds, so any poll
    /// that started before the merge has landed well inside this. Short enough
    /// that a merge the host only accepted on paper doesn't read as merged for
    /// long.
    public static let holdWindow: TimeInterval = 5 * 60

    public init(prURL: String, mergedAt: Date) {
        self.prURL = prURL
        self.mergedAt = mergedAt
    }

    /// Whether ``holdWindow`` has passed at `now`.
    public func hasExpired(at now: Date) -> Bool {
        now.timeIntervalSince(mergedAt) >= Self.holdWindow
    }
}
