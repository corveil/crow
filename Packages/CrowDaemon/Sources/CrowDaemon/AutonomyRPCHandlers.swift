import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

// crow#1817: session merge modes behind the `session.autonomy` trial flag.
//
// - `merge-gate`   read: the one merge gate's answer for a PR, `{pass, reasons}`.
// - `set-autonomy` write: a session's mode, `send` / `stop`, or clear it.
// - `mark-wip`     write: full-stop's pushback mechanics, the PR becomes a
//                  draft titled `WIP: …`, once.
//
// None is exported over MCP (no `mcp:` flag on the ledger rows).

/// Parse the `autonomy` param: `send` / `stop` (or `full-send` / `full-stop`).
/// `clear`, `none`, an empty string or JSON null clear it (nil). Throws on
/// anything else.
func parseAutonomyParam(_ value: JSONValue?) throws -> SessionAutonomy? {
    switch value {
    case nil, .null?: return nil
    case let value?:
        guard let raw = value.stringValue else {
            throw DaemonRPCError.invalidParams("autonomy must be send, stop or clear")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "clear" || trimmed == "none" { return nil }
        guard let mode = SessionAutonomy(argument: trimmed) else {
            throw DaemonRPCError.invalidParams("autonomy must be send, stop or clear, not \(raw.prefix(40))")
        }
        return mode
    }
}

/// What became of a session's seed, for `set-autonomy`'s `seed_delivery`:
/// `sent` (typed or queued for the agent), `held` (until the agent can take
/// it), `given` (its agent already has this mode's contract), or `pending`
/// (no agent to take it yet; crowd sends it on a later poll).
func autonomySeedDeliveryWord(_ result: QuickActionDispatchResult?) -> String {
    guard let result else { return "given" }
    if result.isSent { return "sent" }
    return result.isHeld ? "held" : "pending"
}

func makeAutonomyHandlers(
    appState: AppState,
    sessionService: SessionService?,
    tracker: IssueTracker?,
    devRoot: String
) -> [String: CommandRouter.Handler] {
    [
        // Whether Crow's automation may merge a PR now, and if not why. Reads
        // the PR fresh; writes nothing.
        "merge-gate": { params in
            guard let tracker else {
                throw DaemonRPCError.applicationError("The merge gate requires a provider-configured daemon")
            }
            guard let url = params["pr"]?.stringValue ?? params["pr_url"]?.stringValue,
                  !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DaemonRPCError.invalidParams("pr (the PR URL) is required")
            }
            return try await mapRPCError {
                try await tracker.mergeGate(prURL: url).json
            }
        },

        // Set a session's merge mode, or clear it (`autonomy: null` or
        // `"clear"`). Turning full-stop with the flag on also takes the PR off
        // every path to an automated merge: `crow:merge` comes off, and GitHub
        // auto-merge Crow armed is turned off.
        "set-autonomy": { params in
            let id: UUID
            do { id = try SessionLifecycleRPC.sessionID(from: params) } catch {
                throw DaemonRPCError.invalidParams("session_id required (UUID)")
            }
            guard params["autonomy"] != nil else {
                throw DaemonRPCError.invalidParams("autonomy is required: send, stop or clear")
            }
            let mode = try parseAutonomyParam(params["autonomy"])
            // A session loosening its own mode (crow#1817 review): the CLI
            // sends `$CROW_SESSION_ID` as `from_session`.
            if SessionAutonomy.refusesSelfChange(
                caller: SessionLineage.callerID(params["from_session"]?.stringValue), target: id, mode: mode) {
                throw DaemonRPCError.applicationError(
                    "set-autonomy refused: a session can't change its own merge mode, except to full-stop. "
                    + "The mode is the operator's choice; they change it from the session's menu.")
            }
            guard let sessionService else {
                throw DaemonRPCError.applicationError("Setting a session's merge mode requires the session service")
            }
            let config = ConfigStore.loadConfig(devRoot: devRoot)
            let (session, fields): (Session, [String: JSONValue]) = try await MainActor.run {
                guard let session = appState.sessions.first(where: { $0.id == id }) else {
                    throw DaemonRPCError.applicationError("Session not found")
                }
                guard !session.isManager, session.kind != .review else {
                    throw DaemonRPCError.applicationError(
                        "set-autonomy applies to work sessions: \(session.kind.rawValue) sessions never merge")
                }
                sessionService.setAutonomy(id: id, autonomy: mode)
                let updated = appState.sessions.first(where: { $0.id == id }) ?? session
                return (updated, SessionAutonomyJSON.fields(for: updated, appState: appState, config: config))
            }
            var warnings: [String] = []
            if fields["autonomy_enabled"]?.boolValue != true {
                warnings.append("session.autonomy is off for this session, so the mode is stored but does "
                    + "nothing yet: crow flag on session.autonomy (add --session \(id.uuidString) for this one)")
            } else if fields["autonomy"]?.stringValue == SessionAutonomy.stop.rawValue, let tracker {
                warnings += await tracker.disarmForFullStop(sessionID: id)
            }
            var body: [String: JSONValue] = ["ok": .bool(true), "session_id": .string(session.id.uuidString)]
            body.merge(fields) { _, new in new }
            // The mode's contract (its seed). crowd gives it to the session's
            // agent itself, now if the mode changed, so nobody passes it on.
            if let mode = fields["autonomy"]?.stringValue.flatMap(SessionAutonomy.init(rawValue:)) {
                body["seed"] = .string(mode.seed)
                if let tracker, await MainActor.run(body: { tracker.onAutonomySeed != nil }) {
                    let delivery = await MainActor.run { tracker.deliverAutonomySeed(sessionID: id) }
                    body["seed_delivery"] = .string(autonomySeedDeliveryWord(delivery))
                }
            }
            if !warnings.isEmpty { body["warning"] = .string(warnings.joined(separator: " ")) }
            return body
        },

        // Full-stop's pushback mechanics: the session's PR becomes a draft and
        // its title gets `WIP: ` in front, once. A second run changes nothing.
        "mark-wip": { params in
            guard let tracker else {
                throw DaemonRPCError.applicationError("mark-wip requires a provider-configured daemon")
            }
            return try await mapRPCError {
                let id = try SessionLifecycleRPC.sessionID(from: params)
                var body = try await tracker.markWIP(sessionID: id).json
                body["ok"] = .bool(true)
                body["session_id"] = .string(id.uuidString)
                return body
            }
        },
    ]
}
