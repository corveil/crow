import Foundation

/// The experimental CI queue controller's switch (crow#1787).
///
/// While `enabled`, `crowd`'s `CIQueueController` keeps at most one queued
/// session PR per CI Gate repo carrying `ci:full`, and advances the queue on
/// each merge with no agent turn. Off by default: turning it on changes which
/// PRs run the full suite. Turning it off stops every queue write at once and
/// leaves each PR as it is. Per-repo controls (hold, order, stop) live in the
/// queue files under `{devRoot}/.claude/ci-queues/`, not here.
public struct CIQueueSettings: Codable, Sendable, Equatable {
    public var enabled: Bool

    public init(enabled: Bool = false) {
        self.enabled = enabled
    }

    /// Tolerant like `ChatViewSettings`: a partial block must not fail the
    /// whole config decode.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
    }

    enum CodingKeys: String, CodingKey { case enabled }
}
