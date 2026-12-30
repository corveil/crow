import CrowCore
import CrowIPC
import Foundation

/// The session JSON fields for its merge setting (crow#1817, crow#1977),
/// shared by `list-sessions` and `get-session`.
@MainActor
public enum SessionAutonomyJSON {
    /// - `autonomy`: `ship`, `ask` or `hold`; null for a review, and for a
    ///   Manager with no PR linked.
    /// - `autonomy_source`: who chose it: `set`, `label`, `workspace` or
    ///   `default`.
    /// - `merge_ask`: see ``mergeAsk(for:appState:setting:)``.
    public static func fields(for session: Session, appState: AppState, config: AppConfig?) -> [String: JSONValue] {
        let resolution = SessionAutonomy.resolve(
            session: session,
            links: appState.links(for: session.id),
            worktrees: appState.worktrees(for: session.id),
            config: config)
        return [
            "autonomy": resolution.map { .string($0.mode.rawValue) } ?? .null,
            "autonomy_source": resolution.map { .string($0.source.rawValue) } ?? .null,
            "merge_ask": mergeAsk(for: session, appState: appState, setting: resolution?.mode),
        ]
    }

    /// `{message, since, pr_url, pr_number}` while an Ask me session's approved
    /// PR waits for the operator to choose Ship or Hold, else null. The ask is
    /// as old as the last poll, so one whose setting changed since, whose PR
    /// merged, or whose session is finished is left out.
    static func mergeAsk(for session: Session, appState: AppState, setting: SessionAutonomy?) -> JSONValue {
        guard setting == .ask, let ask = appState.mergeAsks[session.id],
              session.status != .completed, session.status != .archived,
              appState.prStatus[session.id]?.mergeable != .merged,
              appState.links(for: session.id).contains(where: { $0.linkType == .pr && $0.url == ask.prURL })
        else { return .null }
        return .object([
            "message": .string(ask.message),
            "since": .string(SharedISO8601.plain.string(from: ask.since)),
            "pr_url": .string(ask.prURL),
            "pr_number": .int(ask.prNumber),
        ])
    }
}
