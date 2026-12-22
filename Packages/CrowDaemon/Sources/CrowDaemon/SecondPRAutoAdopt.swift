import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Spawns a child for each second PR without asking (crow#1833), while the
/// `threads.children` trial and `threads.children.autoAdopt` are both on.
/// The tracker hands over each offer once per run of crowd; this runs
/// `spawn-child --pr` for them one at a time, as the Inbox's **Spawn a
/// child** would, and tells the parent's agent when its child took over one
/// of its worktrees.
///
/// Before each spawn it reads the config again and checks the offer is still
/// open, so turning either setting off, or dismissing an offer while an
/// earlier spawn of the batch runs, stops it. A spawn that is refused leaves
/// its offer in the Inbox.
@MainActor
final class SecondPRAutoAdopter {
    /// What became of one offer.
    enum Outcome: Equatable, Sendable {
        /// Not spawned: why (a setting off, the offer gone).
        case skipped(String)
        /// Spawned. `agentStarted` false means the child exists with no agent
        /// (its `warning` says how to start it); `parentNotified` is nil with
        /// no takeover.
        case adopted(childID: String, agentStarted: Bool, parentNotified: Bool?)
        /// `spawn-child` refused, with its message; the offer stays.
        case refused(String)
    }

    typealias Spawn = @Sendable (ChildSpawnRequest, AppConfig) async throws -> [String: JSONValue]

    private let appState: AppState
    private let loadConfig: @Sendable () -> AppConfig?
    private let spawn: Spawn
    private let notifyAgent: AgentNotifier?

    init(
        appState: AppState, loadConfig: @escaping @Sendable () -> AppConfig?, spawn: @escaping Spawn,
        notifyAgent: AgentNotifier?
    ) {
        self.appState = appState
        self.loadConfig = loadConfig
        self.spawn = spawn
        self.notifyAgent = notifyAgent
    }

    /// The offers in order, one spawn at a time.
    @discardableResult
    func adopt(_ offers: [SessionPROffer]) async -> [Outcome] {
        var outcomes: [Outcome] = []
        for offer in offers { outcomes.append(await adopt(offer)) }
        return outcomes
    }

    /// One offer: `spawn-child` with the parent and the PR, logged either way.
    func adopt(_ offer: SessionPROffer) async -> Outcome {
        let parent = offer.sessionID.uuidString
        guard let config = loadConfig(), ExperimentFlags.isOn(.threadsChildren, in: config) else {
            return .skipped("the threads.children trial is off")
        }
        guard config.threads.children.autoAdopt else { return .skipped("threads.children.autoAdopt is off") }
        guard SecondPROffers.isStillOffered(offer, appState: appState) else {
            CrowLog.automation("pr-offer: \(offer.url) is no longer offered to session=\(parent); not auto-adopted")
            return .skipped("no longer offered")
        }
        var result: [String: JSONValue]
        do {
            result = try await spawn(
                ChildSpawnRequest(parentSessionID: offer.sessionID, work: .pr(url: offer.url)), config)
        } catch {
            let message = String(error.localizedDescription.prefix(300))
            CrowLog.automation(
                "pr-offer: auto-adopt of \(offer.url) from session=\(parent) refused; still offered: \(message)")
            return .refused(message)
        }
        tellParentOfTakeover(&result, notify: notifyAgent)
        let child = result["session_id"]?.stringValue ?? "?"
        let agentStarted = result["agent_started"]?.boolValue == true
        let parentNotified = result["parent_notified"]?.boolValue
        if agentStarted {
            CrowLog.automation("pr-offer: auto-adopted \(offer.url) from session=\(parent) into \(child)")
        } else {
            CrowLog.automation(
                "pr-offer: auto-adopted \(offer.url) from session=\(parent) into \(child), but its agent didn't "
                + "start: \((result["warning"]?.stringValue ?? "").prefix(300))")
        }
        if parentNotified == false {
            CrowLog.automation(
                "pr-offer: \(child) took over a worktree of session=\(parent), whose agent couldn't be told: "
                + "\((result["warning"]?.stringValue ?? "").prefix(300))")
        }
        return .adopted(childID: child, agentStarted: agentStarted, parentNotified: parentNotified)
    }
}

extension CrowDaemon {
    /// Wire ``SecondPRAutoAdopter`` to the tracker, spawning through
    /// ``runSpawnChild`` as the `spawn-child` RPC does.
    @MainActor
    static func wireSecondPRAutoAdopt(
        tracker: IssueTracker,
        appState: AppState,
        store: JSONStore,
        devRoot: String,
        agentRuntime: (any AgentRuntimeControl)?,
        sessionService: SessionService?,
        autoRespond: AutoRespondCoordinator?
    ) {
        let adopter = SecondPRAutoAdopter(
            appState: appState,
            loadConfig: { ConfigStore.loadConfig(devRoot: devRoot) },
            spawn: { request, config in
                try await runSpawnChild(
                    request, config: config, devRoot: devRoot, appState: appState, store: store,
                    agentRuntime: agentRuntime, sessionService: sessionService, io: nil, launches: .shared)
            },
            notifyAgent: agentNotifier(autoRespond))
        tracker.onAutoAdoptSecondPRs = { offers in
            Task { @MainActor in await adopter.adopt(offers) }
        }
    }
}
