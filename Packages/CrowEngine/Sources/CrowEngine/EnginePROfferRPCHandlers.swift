import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// Second-PR offers (crow#1833, behind the `threads.children` trial flag):
/// open PRs a live work session opened that no session watches, which the
/// PR-link pass offers that session as a child (``SecondPROffers``).
///
/// - `pr-offer-list` (`session_id` optional): the open offers, oldest first,
///   each with its session; `flag_on` says whether the trial is on (off,
///   there are none).
/// - `pr-offer-dismiss` (`session_id`, `url`): "Not separate work". The PR
///   is never offered to that session again, and its offer goes at once.
///   Works with the trial off too, so a dismissal made then still holds.
///
/// Accepting an offer is `spawn-child` with `pr_url`. crowd answers both only
/// via `fallback: makeEngineRouter(ctx)`.
@MainActor
func makeEnginePROfferHandlers(
    appState: AppState,
    store: JSONStore,
    loadConfig: @escaping @Sendable () async -> (String, AppConfig)?
) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "pr-offer-list": { @Sendable params in
            var only: UUID?
            if let raw = params["session_id"], raw != .null {
                guard let text = raw.stringValue, let id = UUID(uuidString: text) else {
                    throw RPCError.invalidParams("session_id must be a session UUID")
                }
                only = id
            }
            let flagOn: Bool
            if let (_, config) = await loadConfig() {
                flagOn = ExperimentFlags.isOn(.threadsChildren, in: config)
            } else {
                flagOn = false
            }
            return try await MainActor.run {
                if let only, !appState.sessions.contains(where: { $0.id == only }) {
                    throw RPCError.applicationError("Session not found")
                }
                let names = Dictionary(appState.sessions.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
                // With the trial off there are no offers, even before the
                // next poll drops the ones left over (a hand-edited config).
                let offers = (flagOn ? appState.prOffers : [:])
                    .filter { only == nil || $0.key == only }
                    .values.flatMap { $0 }
                    .filter { names[$0.sessionID] != nil }
                    .sorted { ($0.since, $0.sessionID.uuidString, $0.url) < ($1.since, $1.sessionID.uuidString, $1.url) }
                return [
                    "flag_on": .bool(flagOn),
                    "offers": .array(offers.map { offer in
                        guard case .object(var object) = SecondPROffers.json(offer) else { return .null }
                        object["session_id"] = .string(offer.sessionID.uuidString)
                        object["session_name"] = .string(names[offer.sessionID] ?? "")
                        return .object(object)
                    }),
                ]
            }
        },

        "pr-offer-dismiss": { @Sendable params in
            guard let idStr = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: idStr) else {
                throw RPCError.invalidParams("session_id required (a session UUID)")
            }
            guard let url = params["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !url.isEmpty else {
                throw RPCError.invalidParams("url required: the pull request the offer is for")
            }
            guard let key = SecondPROffers.key(url) else {
                throw RPCError.invalidParams("url must be a GitHub pull request URL (https://github.com/owner/repo/pull/N)")
            }
            return try await MainActor.run {
                guard let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) else {
                    throw RPCError.applicationError("Session not found")
                }
                let added = appState.sessions[idx].dismissPROffer(key: key)
                if added {
                    let session = appState.sessions[idx]
                    store.mutate { data in
                        if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) { data.sessions[i] = session }
                    }
                    CrowLog.automation("pr-offer: session=\(sessionID.uuidString) dismissed \(url)")
                }
                let withdrawn = SecondPROffers.withdraw(key: key, sessionID: sessionID, appState: appState)
                return [
                    "session_id": .string(sessionID.uuidString),
                    "url": .string(url),
                    "dismissed": .bool(true),
                    "already_dismissed": .bool(!added),
                    "withdrawn": .int(withdrawn),
                ]
            }
        },
    ]
    return handlers
}
