import CrowCore
import CrowEngine
import CrowPersistence
import Foundation

extension CrowDaemon {
    /// Spawn a child for each second PR without asking (crow#1833), while the
    /// `threads.children` trial and `threads.children.autoAdopt` are both on.
    /// The tracker hands over each offer once per run of crowd; this runs
    /// `spawn-child --pr` for them one at a time, as the Inbox's Spawn a
    /// child would. A spawn that is refused leaves its offer in the Inbox.
    @MainActor
    static func wireSecondPRAutoAdopt(
        tracker: IssueTracker,
        appState: AppState,
        store: JSONStore,
        devRoot: String,
        agentRuntime: (any AgentRuntimeControl)?,
        sessionService: SessionService?
    ) {
        tracker.onAutoAdoptSecondPRs = { offers in
            Task {
                for offer in offers {
                    await autoAdopt(
                        offer, appState: appState, store: store, devRoot: devRoot, agentRuntime: agentRuntime,
                        sessionService: sessionService)
                }
            }
        }
    }

    /// One offer: `spawn-child` with the parent and the PR, logged either way.
    static func autoAdopt(
        _ offer: SessionPROffer, appState: AppState, store: JSONStore, devRoot: String,
        agentRuntime: (any AgentRuntimeControl)?, sessionService: SessionService?
    ) async {
        guard let config = ConfigStore.loadConfig(devRoot: devRoot),
              ExperimentFlags.isOn(.threadsChildren, in: config), config.threads.children.autoAdopt else { return }
        let parent = offer.sessionID.uuidString
        do {
            let result = try await runSpawnChild(
                ChildSpawnRequest(parentSessionID: offer.sessionID, work: .pr(url: offer.url)),
                config: config, devRoot: devRoot, appState: appState, store: store, agentRuntime: agentRuntime,
                sessionService: sessionService, io: nil, launches: .shared)
            CrowLog.automation(
                "pr-offer: auto-adopted \(offer.url) from session=\(parent) into "
                + "\(result["session_id"]?.stringValue ?? "?")")
        } catch {
            CrowLog.automation(
                "pr-offer: auto-adopt of \(offer.url) from session=\(parent) refused; offered instead: "
                + "\(error.localizedDescription.prefix(300))")
        }
    }
}
