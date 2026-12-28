import Foundation

/// Which session spawned which (crow#1820). Every new session records its
/// parent (crow#1986).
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
    /// it names a session in `sessions`; nil otherwise. A caller that names no
    /// session (a variable left over from a session since deleted, a crowd
    /// started from another machine's shell) records none.
    public static func parent(of caller: UUID?, sessions: [Session]) -> UUID? {
        guard let caller, sessions.contains(where: { $0.id == caller }) else { return nil }
        return caller
    }

    /// Take a deleted session out of `sessions` without splitting its family in
    /// the sidebar (crow#2032). Each session nested below it goes on from the
    /// next one up that still exists (``Session/familyParentID``), so a chain
    /// holds however many of its sessions are deleted, in any order. Their
    /// ``Session/parentSessionID`` stays as it was.
    ///
    /// crowd holds the sessions twice, in `AppState` and in the store: call it
    /// on both.
    public static func remove(_ id: UUID, from sessions: inout [Session]) {
        let above = sessions.first(where: { $0.id == id })?.nestingParentID
        sessions.removeAll { $0.id == id }
        let next = above.flatMap { above in sessions.contains { $0.id == above } ? above : nil }
        for index in sessions.indices where sessions[index].nestingParentID == id {
            // Parents that loop could name the session itself.
            sessions[index].familyParentID = next == sessions[index].id ? nil : next
        }
    }

    /// Whether `caller` is a work, review or job session: an agent acting on
    /// its own task, not the operator (crow#1916). A Manager session acts for
    /// the operator. No caller, or one that names no session in `sessions`,
    /// reads as the operator's own terminal.
    public static func isAgentSession(_ caller: UUID?, sessions: [Session]) -> Bool {
        guard let caller, let session = sessions.first(where: { $0.id == caller }) else { return false }
        return !session.isManager
    }
}
