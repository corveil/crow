import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Spawns a child for each second PR without asking (crow#1833), while the
/// `threads.children` trial and `threads.children.autoAdopt` are both on.
/// The tracker hands over each offer once per run of crowd; this runs
/// `spawn-child --pr` for them one at a time, across polls too, as the
/// Inbox's **Spawn a child** would, and tells the parent's agent when its
/// child took over one of its worktrees.
///
/// Before each spawn it reads the config again and checks the offer still
/// stands: still offered (not dismissed, not taken by a child), and its
/// session holds a PR of its own, so a session's first PR is never adopted
/// unattended. A PR whose branch is checked out in the parent's primary
/// worktree waits: a child can't take the worktree its parent works in, so
/// it is handed over again on a later poll, once the parent has switched
/// back. A spawn that is refused leaves its offer in the Inbox. An offer
/// skipped or deferred without a spawn isn't counted as tried, and neither
/// is a refusal that can pass (a failed `gh` read or `git` step, a path
/// another spawn holds), up to ``temporaryRetries`` times per run of crowd.
@MainActor
final class SecondPRAutoAdopter {
    /// What became of one offer.
    enum Outcome: Equatable, Sendable {
        /// Not spawned: why (a setting off, the offer gone, no PR of its
        /// session's own yet). It is handed over again once that changes.
        case skipped(String)
        /// Not spawned yet: why (its branch in the parent's primary
        /// worktree, or a refusal that can pass). It is handed over again on
        /// a later poll.
        case deferred(String)
        /// Spawned. `agentStarted` false means the child exists with no agent
        /// (its `warning` says how to start it); `parentNotice` is nil with
        /// no takeover.
        case adopted(childID: String, agentStarted: Bool, parentNotice: AgentNoticeDelivery?)
        /// `spawn-child` refused, with its message; the offer stays.
        case refused(String)
    }

    typealias Spawn = @Sendable (ChildSpawnRequest, AppConfig) async throws -> [String: JSONValue]

    private let appState: AppState
    private let loadConfig: @Sendable () -> AppConfig?
    private let spawn: Spawn
    private let notifyAgent: AgentNotifier?
    private let git: WorktreeSessionSettings.Git
    private let retryLater: @MainActor (SessionPROffer) -> Void
    /// The batches still to run, chained so spawns never overlap.
    private var tail: Task<Void, Never>?
    /// Offers already logged as waiting on the parent's primary worktree.
    private var loggedWaiting: Set<String> = []
    /// How many temporary refusals each offer has had this run of crowd.
    private var temporaryFailures: [String: Int] = [:]

    /// How often an offer is tried again after a refusal that can pass.
    static let temporaryRetries = 3

    /// `spawn-child`'s refusal codes for what can pass on its own: a failed
    /// `gh` read of the PR, a failed `git` step, a path another spawn holds.
    static let temporaryRefusalCodes: Set<String> = ["pr_fetch", "git", "busy"]

    init(
        appState: AppState, loadConfig: @escaping @Sendable () -> AppConfig?, spawn: @escaping Spawn,
        notifyAgent: AgentNotifier?, git: @escaping WorktreeSessionSettings.Git,
        retryLater: @escaping @MainActor (SessionPROffer) -> Void
    ) {
        self.appState = appState
        self.loadConfig = loadConfig
        self.spawn = spawn
        self.notifyAgent = notifyAgent
        self.git = git
        self.retryLater = retryLater
    }

    /// Queue a poll's offers behind any batch still running.
    func enqueue(_ offers: [SessionPROffer]) {
        let previous = tail
        tail = Task { @MainActor [weak self] in
            await previous?.value
            await self?.adopt(offers)
        }
    }

    /// Wait for every queued batch.
    func drain() async {
        while let running = tail {
            await running.value
            if tail == running { tail = nil }
        }
    }

    /// The offers in order, one spawn at a time.
    @discardableResult
    func adopt(_ offers: [SessionPROffer]) async -> [Outcome] {
        var outcomes: [Outcome] = []
        for offer in offers { outcomes.append(await adopt(offer)) }
        return outcomes
    }

    /// One offer: `spawn-child` with the parent and the PR, logged either way.
    /// Only a spawn that adopts it, or is refused for good, uses up the
    /// offer's one try in this run of crowd: an offer skipped or deferred
    /// (a refusal that can pass included) is handed back through
    /// `retryLater`, so the next poll hands it over again if it still
    /// qualifies (a setting turned back on, the session's own PR linked
    /// again, the parent's primary worktree switched back).
    func adopt(_ offer: SessionPROffer) async -> Outcome {
        let outcome = await attempt(offer)
        switch outcome {
        case .skipped, .deferred: retryLater(offer)
        case .adopted, .refused: break
        }
        return outcome
    }

    private func attempt(_ offer: SessionPROffer) async -> Outcome {
        let parent = offer.sessionID.uuidString
        guard let config = loadConfig(), ExperimentFlags.isOn(.threadsChildren, in: config) else {
            return .skipped("the threads.children trial is off")
        }
        guard config.threads.children.autoAdopt else { return .skipped("threads.children.autoAdopt is off") }
        guard SecondPROffers.isStillOffered(offer, appState: appState) else {
            CrowLog.automation("pr-offer: \(offer.url) is no longer offered to session=\(parent); not auto-adopted")
            return .skipped("no longer offered")
        }
        guard SecondPROffers.sessionHoldsAnotherPR(offer, appState: appState) else {
            return .skipped("the session has no PR of its own yet")
        }
        if let primary = appState.worktrees(for: offer.sessionID).first(where: \.isPrimary),
           await SecondPROffers.isCheckedOutInPrimary(offer, primary: primary, git: git) {
            let reason = "its branch \(offer.branch) is checked out in the parent's primary worktree "
                + "\(primary.worktreePath)"
            if loggedWaiting.insert("\(parent)#\(offer.url)").inserted {
                CrowLog.automation(
                    "pr-offer: auto-adopt of \(offer.url) from session=\(parent) waits: \(reason); "
                    + "a child can't take the worktree its parent works in")
            }
            return .deferred(reason)
        }
        var result: [String: JSONValue]
        do {
            result = try await spawn(
                ChildSpawnRequest(parentSessionID: offer.sessionID, work: .pr(url: offer.url)), config)
        } catch {
            let message = String(error.localizedDescription.prefix(300))
            let key = "\(parent)#\(offer.url)"
            if let refusal = error as? ChildSpawnRefusal, Self.temporaryRefusalCodes.contains(refusal.code),
               temporaryFailures[key, default: 0] < Self.temporaryRetries {
                temporaryFailures[key, default: 0] += 1
                CrowLog.automation(
                    "pr-offer: auto-adopt of \(offer.url) from session=\(parent) failed for now "
                    + "(\(refusal.code), try \(temporaryFailures[key] ?? 0) of \(Self.temporaryRetries + 1)); "
                    + "tried again on a later poll: \(message)")
                return .deferred(message)
            }
            CrowLog.automation(
                "pr-offer: auto-adopt of \(offer.url) from session=\(parent) refused; still offered: \(message)")
            return .refused(message)
        }
        tellParentOfTakeover(&result, notify: notifyAgent)
        let child = result["session_id"]?.stringValue ?? "?"
        let agentStarted = result["agent_started"]?.boolValue == true
        let parentNotice = result["parent_notice"]?.stringValue.flatMap(AgentNoticeDelivery.init(rawValue:))
        if agentStarted {
            CrowLog.automation("pr-offer: auto-adopted \(offer.url) from session=\(parent) into \(child)")
        } else {
            CrowLog.automation(
                "pr-offer: auto-adopted \(offer.url) from session=\(parent) into \(child), but its agent didn't "
                + "start: \((result["warning"]?.stringValue ?? "").prefix(300))")
        }
        if parentNotice == .notSent {
            CrowLog.automation(
                "pr-offer: \(child) took over a worktree of session=\(parent), whose agent couldn't be told: "
                + "\((result["warning"]?.stringValue ?? "").prefix(300))")
        }
        return .adopted(childID: child, agentStarted: agentStarted, parentNotice: parentNotice)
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
            notifyAgent: agentNotifier(autoRespond),
            git: ChildSpawnIO.live().git,
            retryLater: { [weak tracker] offer in tracker?.retryAutoAdopt(offer) })
        tracker.onAutoAdoptSecondPRs = { offers in adopter.enqueue(offers) }
    }
}
