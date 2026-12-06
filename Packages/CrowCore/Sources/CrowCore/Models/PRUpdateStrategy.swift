import Foundation

/// How Crow brings a PR branch up to date with its base when it falls BEHIND
/// or starts CONFLICTING (CROW-1544): the strategy auto-rebase uses for its own
/// push, and the strategy the `fixConflicts` prompt tells the agent to use.
///
/// Set globally in ``AutoRespondSettings/prUpdateStrategy`` and optionally
/// per workspace in ``WorkspaceInfo/prUpdateStrategy``; the workspace value
/// wins (``AppConfig/prUpdateStrategy(forWorkspaceNamed:)``).
public enum PRUpdateStrategy: String, Codable, Sendable, Equatable, CaseIterable {
    /// Rebase onto the base and push with `--force-with-lease`. The default,
    /// and Crow's behaviour before CROW-1544.
    case rebase
    /// Never rewrite the branch's history. A PR that is only BEHIND is updated
    /// with the host's "Update branch" (`gh pr update-branch`, which adds a
    /// merge commit). Anything else merges `origin/<base>` into the branch and
    /// pushes without force. Conflicts go to the agent with the same
    /// instruction: merge, resolve, push normally.
    case merge

    public static let `default`: PRUpdateStrategy = .rebase

    /// Lenient parse for config decoding: unknown or missing values fall back to
    /// `nil`, so a hand-edited typo can't make `config.json` undecodable (a
    /// throwing decode makes `ConfigStore.loadConfig` return nil, and every
    /// writer's `?? AppConfig()` fallback would then reset the whole file).
    public init?(lenient raw: String?) {
        guard let raw else { return nil }
        self.init(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// Whether this strategy may rewrite a pushed branch's history.
    public var rewritesHistory: Bool { self == .rebase }
}
