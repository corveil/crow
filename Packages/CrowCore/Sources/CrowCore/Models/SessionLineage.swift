import Foundation

/// Which session spawned which (crow#1820), behind the `threads.lineage` trial
/// flag.
///
/// The parent is the session whose agent made the spawn call. The `crow` verbs
/// that spawn (`new-session`, `create-manager`, `start-review`, `start-work`,
/// `todo explore`, `todo ticket`) send `$CROW_SESSION_ID` as `from_session`, and
/// `crow mcp serve` carries it as its stdio caller. crowd turns that into a
/// parent here, once, when the session is created. The web UI and crowd's own
/// automations send no caller, so their sessions record none.
public enum SessionLineage {
    /// A caller id as a spawn request sends it, or nil. Anything that isn't a
    /// UUID reads as no caller: a stale or mangled `$CROW_SESSION_ID` is never
    /// an error.
    public static func callerID(_ raw: String?) -> UUID? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        return UUID(uuidString: raw)
    }

    /// The parent to record for a session `caller` is creating: `caller`, when
    /// the flag is on and it names a session in `sessions`; nil otherwise. A
    /// caller that names no session (a variable left over from a session since
    /// deleted, a crowd started from another machine's shell) records none.
    public static func parent(of caller: UUID?, sessions: [Session], config: AppConfig) -> UUID? {
        guard let caller, isOn(config), sessions.contains(where: { $0.id == caller }) else { return nil }
        return caller
    }

    /// Whether `caller` is a work, review or job session: an agent acting on
    /// its own task, not the operator (crow#1916). A Manager session acts for
    /// the operator. No caller, or one that names no session in `sessions`,
    /// reads as the operator's own terminal. Doesn't depend on the trial flag.
    public static func isAgentSession(_ caller: UUID?, sessions: [Session]) -> Bool {
        guard let caller, let session = sessions.first(where: { $0.id == caller }) else { return false }
        return !session.isManager
    }

    /// Whether the trial is on: whether crowd records parents and log sync
    /// sends the lineage hints.
    public static func isOn(_ config: AppConfig) -> Bool {
        ExperimentFlags.isOn(.threadsLineage, in: config)
    }
}
