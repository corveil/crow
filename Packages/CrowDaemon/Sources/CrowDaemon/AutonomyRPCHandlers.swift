import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

// The merge setting: Ship, Ask me or Hold (crow#1817, crow#1977).
//
// - `merge-gate`   read: the one merge gate's answer for a PR, `{pass, reasons}`.
// - `set-autonomy` write: a session's setting, or back to its default.
// - `mark-wip`     write: the pushback mechanics, the PR becomes a draft
//                  titled `WIP: …`, once.
//
// `set-autonomy` with an `mcp_origin` is MCP's `set_merge_setting`
// (`sessions:merge`), behind `EngineMCPGuard.setMergeSetting`. The other two
// aren't exported.

/// Parse the `autonomy` param: `ship`, `ask` or `hold`, or crow#1817's `send`
/// and `stop` (``SessionAutonomy/init(argument:)``). `clear`, `none`, an empty
/// string or JSON null clear it (nil). Throws on anything else.
func parseAutonomyParam(_ value: JSONValue?) throws -> SessionAutonomy? {
    switch value {
    case nil, .null?: return nil
    case let value?:
        guard let raw = value.stringValue else {
            throw DaemonRPCError.invalidParams("autonomy must be ship, ask, hold or clear")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "clear" || trimmed == "none" { return nil }
        guard let mode = SessionAutonomy(argument: trimmed) else {
            throw DaemonRPCError.invalidParams("autonomy must be ship, ask, hold or clear, not \(raw.prefix(40))")
        }
        return mode
    }
}

/// What became of a session's seed, for `set-autonomy`'s `seed_delivery`:
/// `sent` (typed or queued for the agent), `held` (until the agent can take
/// it), `given` (its agent already has this setting's contract,
/// or needs none), or `pending`
/// (no agent to take it yet; crowd sends it on a later poll).
func autonomySeedDeliveryWord(_ result: QuickActionDispatchResult?) -> String {
    guard let result else { return "given" }
    if result.isSent { return "sent" }
    return result.isHeld ? "held" : "pending"
}

func makeAutonomyHandlers(
    appState: AppState,
    tracker: IssueTracker?,
    devRoot: String
) -> [String: CommandRouter.Handler] {
    // `set-autonomy`'s body, for the CLI and web UI and for MCP alike.
    @Sendable func setAutonomy(
        _ id: UUID, to mode: SessionAutonomy?, caller: UUID?
    ) async throws -> [String: JSONValue] {
        guard let tracker else {
            throw DaemonRPCError.applicationError("The merge setting requires a provider-configured daemon")
        }
        let before = await MainActor.run {
            appState.sessions.first { $0.id == id }.flatMap { tracker.autonomy(for: $0)?.mode }
        }
        let warnings = try await mapRPCError {
            try await tracker.setMergeSetting(sessionID: id, to: mode, caller: caller)
        }
        let config = ConfigStore.loadConfig(devRoot: devRoot)
        return await MainActor.run {
            var body: [String: JSONValue] = ["ok": .bool(true), "session_id": .string(id.uuidString)]
            body["previous_autonomy"] = before.map { .string($0.rawValue) } ?? .null
            guard let session = appState.sessions.first(where: { $0.id == id }) else { return body }
            body.merge(SessionAutonomyJSON.fields(for: session, appState: appState, config: config)) { _, new in new }
            // The setting's contract (its seed). crowd gives it to the
            // session's agent itself, now if the setting changed, so
            // nobody passes it on.
            if let mode = tracker.autonomy(for: session)?.mode {
                body["seed"] = .string(mode.seed)
                if tracker.onAutonomySeed != nil {
                    body["seed_delivery"] = .string(
                        autonomySeedDeliveryWord(tracker.deliverAutonomySeed(sessionID: id)))
                }
            }
            if !warnings.isEmpty { body["warning"] = .string(warnings.joined(separator: " ")) }
            return body
        }
    }

    return [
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

        // Set a session's merge setting, or go back to the one it started
        // with (`autonomy: null` or `"clear"`). Its PR is brought into line at
        // once: `crow:merge` goes on for Ship and off otherwise, and Hold also
        // takes `ci:full` off.
        "set-autonomy": { params in
            let origin = try daemonMCPOrigin(params)
            if let origin {
                return try await mapRPCError {
                    try await EngineMCPGuard.setMergeSetting(
                        origin: origin, params: params, appState: appState,
                        apply: { try await setAutonomy($0, to: $1, caller: $2) })
                }
            }
            let id: UUID
            do { id = try SessionLifecycleRPC.sessionID(from: params) } catch {
                throw DaemonRPCError.invalidParams("session_id required (UUID)")
            }
            guard params["autonomy"] != nil else {
                throw DaemonRPCError.invalidParams("autonomy is required: ship, ask, hold or clear")
            }
            // A session loosening its own setting is refused (crow#1817
            // review): the CLI sends `$CROW_SESSION_ID` as `from_session`.
            return try await setAutonomy(
                id, to: try parseAutonomyParam(params["autonomy"]),
                caller: SessionLineage.callerID(params["from_session"]?.stringValue))
        },

        // The pushback mechanics: the session's PR becomes a draft and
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
