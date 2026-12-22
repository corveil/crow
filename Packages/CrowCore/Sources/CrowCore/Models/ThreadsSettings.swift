import Foundation

/// Settings for the `threads.*` trial flags' behaviors that need a value of
/// their own beside the flag (crow#1833). The flags themselves live in
/// `AppConfig.experiments`; this holds what a flag's verdict may later make
/// the default.
public struct ThreadsSettings: Codable, Sendable, Equatable {
    public var children: ThreadsChildrenSettings

    public init(children: ThreadsChildrenSettings = ThreadsChildrenSettings()) {
        self.children = children
    }

    /// Tolerant like ``DeterministicDispatchSettings``: a partial or
    /// wrong-typed block reads as the defaults and never fails the whole
    /// config decode.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        children = (try? c.decodeIfPresent(ThreadsChildrenSettings.self, forKey: .children)) ?? nil
            ?? ThreadsChildrenSettings()
    }

    enum CodingKeys: String, CodingKey { case children }
}

/// `threads.children` (crow#1823, crow#1833): child sessions that own a PR.
public struct ThreadsChildrenSettings: Codable, Sendable, Equatable {
    /// Spawn a child for a second PR as soon as crowd finds it, instead of
    /// offering it in the Inbox first (crow#1833). Off by default: during the
    /// `threads.children` trial each second PR is offered, and the trial's
    /// verdict decides whether this becomes the default. Read only while the
    /// trial flag is on. Written by `crow automation set
    /// --children-auto-adopt`.
    public var autoAdopt: Bool

    public init(autoAdopt: Bool = false) {
        self.autoAdopt = autoAdopt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autoAdopt = (try? c.decodeIfPresent(Bool.self, forKey: .autoAdopt)) ?? nil ?? false
    }

    enum CodingKeys: String, CodingKey { case autoAdopt }
}
