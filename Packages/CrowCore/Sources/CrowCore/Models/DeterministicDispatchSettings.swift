import Foundation

/// The experimental deterministic dispatch switch (crow#1802, #1804).
///
/// While `enabled`, every URL dispatch (board Start Working, single and
/// batch; Scratch Work; MCP `start_work`; the `crow:auto` / `crow:explore`
/// watcher) runs `crowd`'s deterministic `start-work` instead of typing
/// `/crow-workspace <url>` into the primary Manager. Off by default: turning it
/// on changes what sets up every new work session. Turning it off restores the
/// Manager path at once; sessions already created are untouched.
public struct DeterministicDispatchSettings: Codable, Sendable, Equatable {
    public var enabled: Bool

    public init(enabled: Bool = false) {
        self.enabled = enabled
    }

    /// Tolerant like ``CIQueueSettings``: a partial or wrong-typed block reads
    /// as off and never fails the whole config decode.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
    }

    enum CodingKeys: String, CodingKey { case enabled }
}
