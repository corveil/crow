import Foundation

/// Auto kick-off for the backlog brief (#1608).
///
/// With ``enabled`` on, a `/crow-backlog-brief` round labels `crow:auto` on up
/// to ``dailyLimit`` tickets in any 24 hours that pass the brief's written
/// litmus (a diagnosed, `triaged`, single-ticket shape at `high` confidence,
/// with **Verify after release** checks; see the skill). The `crow:auto`
/// watcher (``AppConfig/autoCreateWatcherEnabled``) then starts each one's work
/// session, so the brief applies no label while that watcher is off.
///
/// Off by default. Turning it off leaves the rest of the brief alone: every
/// ticket goes to the operator as a card, as before. Crow itself never reads
/// this beyond `crow automation get`; the brief's helper does.
public struct AutoKickoffSettings: Codable, Sendable, Equatable {
    /// Let the brief label passing tickets `crow:auto`. Off by default.
    public var enabled: Bool
    /// At most this many tickets in any 24 hours, across every brief.
    public var dailyLimit: Int

    public static let defaultDailyLimit = 3
    /// Accepted range, enforced by `crow automation set` and clamped when read
    /// (a hand-edited or web-saved config can hold anything).
    public static let dailyLimitRange = 1...25

    public init(enabled: Bool = false, dailyLimit: Int = AutoKickoffSettings.defaultDailyLimit) {
        self.enabled = enabled
        self.dailyLimit = dailyLimit
    }

    /// Tolerant like ``ContextCompactionSettings``: a present-but-partial block
    /// must not fail the whole config decode.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        dailyLimit = (try? c.decodeIfPresent(Int.self, forKey: .dailyLimit)) ?? Self.defaultDailyLimit
    }

    enum CodingKeys: String, CodingKey { case enabled, dailyLimit }

    /// ``dailyLimit`` clamped to ``dailyLimitRange``.
    public var effectiveDailyLimit: Int {
        min(max(dailyLimit, Self.dailyLimitRange.lowerBound), Self.dailyLimitRange.upperBound)
    }
}
