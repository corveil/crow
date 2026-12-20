import CrowCore
import CrowIPC
import Foundation

/// The session JSON fields for its merge mode (crow#1817), shared by
/// `list-sessions` and `get-session`.
public enum SessionAutonomyJSON {
    /// `autonomy` (the mode in force, or null when the `crow:merge` label
    /// decides), `autonomy_source` (`set`, `workspace` or `no-ticket`),
    /// `autonomy_set` (the mode stored on the session) and `autonomy_enabled`
    /// (the `session.autonomy` flag is on for it, and it's a session that can
    /// merge at all).
    @MainActor
    public static func fields(for session: Session, appState: AppState, config: AppConfig?) -> [String: JSONValue] {
        let resolution = SessionAutonomy.resolve(
            session: session,
            links: appState.links(for: session.id),
            repoNames: appState.worktrees(for: session.id).map(\.repoName),
            config: config)
        let enabled = config.map { ExperimentFlags.isOn(.sessionAutonomy, session: session, in: $0) } ?? false
        return [
            "autonomy": resolution.map { .string($0.mode.rawValue) } ?? .null,
            "autonomy_source": resolution.map { .string($0.source.rawValue) } ?? .null,
            "autonomy_set": session.autonomy.map { .string($0.rawValue) } ?? .null,
            "autonomy_enabled": .bool(enabled && session.kind != .manager && session.kind != .review),
        ]
    }
}
