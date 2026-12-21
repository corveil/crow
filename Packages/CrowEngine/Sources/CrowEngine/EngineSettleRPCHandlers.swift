import CrowCore
import CrowIPC
import Foundation

// crow#1827: settle a session as done for now, behind the `threads.settle`
// trial flag.
//
// - `settle-session`    write: settle it (refused while the flag is off).
// - `unsettle-session`  write: bring it back. Works with the flag off, so a
//                       session settled during a trial can always come back.
// - `set-auto-settle`   write: let auto-settle act on it, or keep it off it.
//                       Stored either way, with a warning while the flag is off.
//
// None is exported over MCP (no `mcp:` flag on the ledger rows).

/// The flag's state, read afresh per call through the context's config
/// loader. No config reads as off.
private func threadsSettleOn(_ loadConfig: @Sendable () async -> (String, AppConfig)?) async -> Bool {
    guard let (_, config) = await loadConfig() else { return false }
    return ExperimentFlags.isOn(.threadsSettle, session: nil, in: config)
}

private func settleSessionID(_ params: [String: JSONValue]) throws -> UUID {
    guard let raw = params["session_id"]?.stringValue, let id = UUID(uuidString: raw) else {
        throw RPCError.invalidParams("session_id required (UUID)")
    }
    return id
}

/// `ok`, the session id and its settle fields (``SessionSettlement/fields(for:)``).
@MainActor
private func settleBody(_ appState: AppState, _ id: UUID) -> [String: JSONValue] {
    var body: [String: JSONValue] = ["ok": .bool(true), "session_id": .string(id.uuidString)]
    if let session = appState.sessions.first(where: { $0.id == id }) {
        body.merge(SessionSettlement.fields(for: session)) { _, new in new }
    }
    return body
}

func makeEngineSettleHandlers(
    appState: AppState,
    sessionService: SessionService,
    loadConfig: @escaping @Sendable () async -> (String, AppConfig)?
) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        // Settle the session: it moves to the sidebar's Settled section, and
        // its SDK runner is parked once nothing holds it. Settling one that is
        // settled already changes nothing (`already_settled`).
        "settle-session": { @Sendable params in
            let id = try settleSessionID(params)
            guard await threadsSettleOn(loadConfig) else {
                throw RPCError.applicationError(
                    "settle-session is part of the threads.settle trial, which is off. "
                    + "Turn it on with: crow flag on threads.settle")
            }
            return try await MainActor.run {
                guard let session = appState.sessions.first(where: { $0.id == id }) else {
                    throw RPCError.applicationError("Session not found")
                }
                let hook = appState.existingHookState(for: id)
                let requestOpen = hook?.pendingNotification != nil || hook?.runtimeStatus?.pendingRequest != nil
                if let refusal = SessionSettlement.settleRefusal(session, requestOpen: requestOpen) {
                    throw RPCError.applicationError(refusal)
                }
                let settled = sessionService.settleSession(id: id, why: "settle-session")
                var body = settleBody(appState, id)
                body["already_settled"] = .bool(!settled)
                return body
            }
        },

        // Bring the session back from settled: `settled_at` clears and
        // `unsettled_at` records when. One that isn't settled is left as it is
        // (`was_settled: false`).
        "unsettle-session": { @Sendable params in
            let id = try settleSessionID(params)
            return try await MainActor.run {
                guard appState.sessions.contains(where: { $0.id == id }) else {
                    throw RPCError.applicationError("Session not found")
                }
                let unsettled = sessionService.unsettleSession(id: id, why: "unsettle-session")
                var body = settleBody(appState, id)
                body["was_settled"] = .bool(unsettled)
                return body
            }
        },

        // Let auto-settle act on the session (`enabled: true`), or keep it
        // off it. Settling by hand works either way.
        "set-auto-settle": { @Sendable params in
            let id = try settleSessionID(params)
            guard let enabled = params["enabled"]?.boolValue else {
                throw RPCError.invalidParams("enabled required (true or false)")
            }
            let flagOn = await threadsSettleOn(loadConfig)
            return try await MainActor.run {
                guard let session = appState.sessions.first(where: { $0.id == id }) else {
                    throw RPCError.applicationError("Session not found")
                }
                if session.id == AppState.managerSessionID {
                    throw RPCError.applicationError("The primary Manager is never settled, by hand or automatically.")
                }
                sessionService.setAutoSettle(id: id, enabled: enabled)
                var body = settleBody(appState, id)
                if !flagOn {
                    body["warning"] = .string(
                        "threads.settle is off, so auto-settle doesn't run yet; the setting is stored for "
                        + "when it does: crow flag on threads.settle")
                }
                return body
            }
        },
    ]
    return handlers
}
